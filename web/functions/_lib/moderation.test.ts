import assert from "node:assert/strict";
import { test } from "node:test";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { generateSecretKey, getPublicKey, finalizeEvent, verifyEvent } from "nostr-tools/pure";
import { authenticate, canManageRole } from "./moderation-auth.ts";
import { moderationAPI } from "./moderation-api.ts";

// Execute the production SQL against SQLite, including transactional batches.
class TestDatabase {
  sql = new DatabaseSync(":memory:");
  constructor(includeBugReports = true) {
    this.sql.exec("PRAGMA foreign_keys = ON");
    for (const name of ["0001_reports.sql", "0002_native_moderation.sql", "0003_grouped_reports.sql", "0004_review_approval_and_official_inbox.sql", "0005_identity_events.sql"]) {
      this.sql.exec(readFileSync(new URL(`../../migrations/${name}`, import.meta.url), "utf8"));
    }
    if (includeBugReports) this.migrateBugReports();
  }
  migrateBugReports() {
    this.sql.exec(readFileSync(new URL("../../migrations/0007_bug_reports.sql", import.meta.url), "utf8"));
  }
  withSession() { return this; }
  prepare(query) {
    const sql = this.sql;
    let values = [];
    const statement = {
      bind(...args) { values = args; return statement; },
      async first() { return sql.prepare(query).get(...values) ?? null; },
      async all() { return { results: sql.prepare(query).all(...values) }; },
      async run() { return { meta: sql.prepare(query).run(...values) }; },
      execute() {
        const compiled = sql.prepare(query);
        if (compiled.columns().length) return { results: compiled.all(...values), meta: { changes: 0 } };
        return { results: [], meta: compiled.run(...values) };
      },
    };
    return statement;
  }
  async batch(statements) {
    this.sql.exec("BEGIN");
    try {
      const result = statements.map(statement => statement.execute());
      this.sql.exec("COMMIT");
      return result;
    } catch (error) { this.sql.exec("ROLLBACK"); throw error; }
  }
}

function authorization(key, url, method, body = "", age = 0) {
  const tags = [["u", url], ["method", method], ["request_id", crypto.randomUUID()]];
  if (body) tags.push(["payload", createHash("sha256").update(body).digest("hex")]);
  const event = finalizeEvent({ kind: 27235, content: "", created_at: Math.floor(Date.now() / 1000) - age, tags }, key);
  return `Nostr ${Buffer.from(JSON.stringify(event)).toString("base64")}`;
}

function fixture(database = new TestDatabase()) {
  const owner = generateSecretKey(), author = generateSecretKey(), reporter = generateSecretKey();
  const signer = generateSecretKey();
  const env = { REPORTS_DB: database, MODERATION_OWNER_PUBLIC_KEY: getPublicKey(owner),
    MODERATION_POLICY_PUBLIC_KEY: getPublicKey(signer), MODERATION_SIGNING_KEY: Buffer.from(signer).toString("hex") };
  async function request(path, key = owner, method = "GET", input = undefined, header = undefined) {
    const url = `https://example.com/api/moderation/${path}`;
    const body = input === undefined ? "" : JSON.stringify(input);
    return moderationAPI.fetch(new Request(url, { method, headers: {
      Authorization: header ?? authorization(key, url, method, body), "Content-Type": "application/json",
    }, ...(body ? { body } : {}) }), env);
  }
  const evidence = finalizeEvent({ kind: 1, content: "Evidence", tags: [], created_at: 1 }, author);
  const report = finalizeEvent({ kind: 1984, content: "Please review", created_at: 2,
    tags: [["p", getPublicKey(author)], ["e", evidence.id, "spam"]] }, reporter);
  return { owner, author, reporter, signer, database, env, request, evidence, report };
}

test("technical reports are private to the principal, can be retried and resolve outside moderation", async () => {
  const f = fixture();
  await f.request(`admin/roles/${getPublicKey(f.author)}`, f.owner, "PUT", { role: "admin" });
  const input = { id: crypto.randomUUID(), description: "The image jumps when I swipe.", appVersion: "1.3.7", appBuild: "98", postId: f.evidence.id };
  const path = `admin/bug-reports/${input.id}`;
  assert.equal((await f.request("bug-reports", f.reporter, "POST", input, "")).status, 401);
  assert.equal((await f.request("bug-reports", f.reporter, "POST", { ...input, postId: "bad" })).status, 400);
  assert.deepEqual(await (await f.request("bug-reports", f.reporter, "POST", input)).json(), { id: input.id });
  assert.equal((await f.request("bug-reports", f.reporter, "POST", input)).status, 200);
  assert.equal((await f.request("bug-reports", f.author, "POST", input)).status, 409);
  assert.equal((await f.request("admin/bug-reports", f.author)).status, 403);
  assert.equal((await f.request(path, f.reporter)).status, 403);
  assert.equal((await f.request(`${path}/resolve`, f.author, "POST", {})).status, 403);
  const open = await (await f.request("admin/bug-reports?status=open")).json();
  assert.equal(open.reports.length, 1);
  assert.equal((await (await f.request(path)).json()).post_id, f.evidence.id);
  const resolution = { note: "Kept the image frame stable.", build: "99" };
  assert.equal((await f.request(`${path}/resolve`, f.owner, "POST", resolution)).status, 200);
  assert.equal((await f.request(`${path}/resolve`, f.owner, "POST", resolution)).status, 200);
  assert.equal((await f.request(`${path}/resolve`, f.owner, "POST", { build: "100" })).status, 409);
  const closed = await (await f.request("admin/bug-reports?status=resolved")).json();
  assert.deepEqual(closed.reports.map(report => report.id), [input.id]);
  assert.equal(f.database.sql.prepare("SELECT COUNT(*) AS n FROM reports").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT revision FROM moderation_policy_state").get().revision, 0);
});

test("bug resolution stays saved independently of delivery and the official DM is sent only once", async () => {
  const f = fixture();
  const id = crypto.randomUUID();
  const path = `admin/bug-reports/${id}`;
  await f.request("bug-reports", f.reporter, "POST", { id, description: "A bug", appVersion: "1.3.7", appBuild: "98" });
  const message = "The fix is in build 99.";
  assert.equal((await f.request(`${path}/resolve`, f.owner, "POST", { notification: message })).status, 200);
  const rejected = await f.request(`${path}/notification`, f.owner, "POST", { events: [] });
  assert.equal(rejected.status, 400);
  const pending = await (await f.request(path)).json();
  assert.ok(pending.resolved_at);
  assert.equal(pending.notified_at, null);
  assert.equal(pending.notification_content, message);
  const wraps = [f.reporter, f.owner].map(key => finalizeEvent({
    kind: 1059, created_at: 100, content: "Encrypted by client", tags: [["p", getPublicKey(key)]],
  }, generateSecretKey()));
  assert.equal((await f.request(`${path}/notification`, f.reporter, "POST", { events: wraps })).status, 403);
  assert.equal((await f.request(`${path}/notification`, f.owner, "POST", { events: [wraps[0], wraps[0]] })).status, 400);
  assert.equal((await f.request(`${path}/notification`, f.owner, "POST", { events: wraps })).status, 200);
  assert.equal((await f.request(`${path}/notification`, f.owner, "POST", { events: wraps })).status, 200);
  const recipientInbox = await (await f.request("inbox", f.reporter)).json();
  const ownerInbox = await (await f.request("inbox", f.owner)).json();
  assert.deepEqual(recipientInbox.events.map(raw => JSON.parse(raw).id), [wraps[0].id]);
  assert.deepEqual(ownerInbox.events.map(raw => JSON.parse(raw).id), [wraps[1].id]);
  assert.deepEqual((await (await f.request("inbox", f.author)).json()).events, []);
});

test("migrating the official inbox preserves older notices and the issued sequence", async () => {
  const f = fixture(new TestDatabase(false));
  await f.request("reports", f.reporter, "POST", { report: f.report, evidence: f.evidence });
  const decision = { id: crypto.randomUUID(), action: "dismiss", scope: "target", reason: "Reviewed" };
  assert.equal((await f.request(`admin/reports/${f.report.id}/decision`, f.owner, "POST", decision)).status, 200);
  const jobs = await (await f.request(`admin/notifications?commit=${decision.id}`)).json();
  const wraps = [f.reporter, f.owner].map(key => finalizeEvent({
    kind: 1059, created_at: 100, content: "Encrypted", tags: [["p", getPublicKey(key)]],
  }, generateSecretKey()));
  await f.request(`admin/notifications/${jobs.notifications[0].id}`, f.owner, "POST", { events: wraps });
  const before = await (await f.request("inbox", f.reporter)).json();
  assert.equal(before.events.length, 1);
  f.database.sql.prepare("DELETE FROM moderation_inbox WHERE sequence=2").run();
  f.database.migrateBugReports();
  assert.deepEqual(await (await f.request("inbox", f.reporter)).json(), before);
  assert.equal(f.database.sql.prepare("SELECT seq FROM sqlite_sequence WHERE name='moderation_inbox'").get().seq, 2);
});

async function reviewedFixture() {
  const f = fixture(), moderator = generateSecretKey();
  await f.request(`admin/roles/${getPublicKey(moderator)}`, f.owner, "PUT", { role: "moderator" });
  await f.request("reports", f.reporter, "POST", { report: f.report, evidence: f.evidence });
  const proposal = { id: crypto.randomUUID(), action: "block", scope: "targetAndAuthor", reason: "Verified violation", reportVersion: 0 };
  return { ...f, moderator, proposal, path: `admin/reports/${f.report.id}` };
}

test("moderators propose without sanctions and only principal can approve the exact review", async () => {
  const f = await reviewedFixture();
  assert.equal((await f.request(`${f.path}/decision`, f.moderator, "POST", f.proposal)).status, 403);
  assert.equal((await f.request(`${f.path}/review`, f.author, "POST", f.proposal)).status, 403);
  assert.equal((await f.request(`${f.path}/review`, f.moderator, "POST", f.proposal)).status, 202);
  assert.equal((await f.request(`${f.path}/review`, f.moderator, "POST", f.proposal)).status, 202);
  assert.equal(f.database.sql.prepare("SELECT revision FROM moderation_policy_state").get().revision, 0);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_notifications").get().n, 0);
  const queue = await (await f.request("admin/reports?status=approval&order=oldest")).json();
  assert.equal(queue.reports.length, 1);
  assert.equal(queue.reports[0].created_at, f.database.sql.prepare("SELECT created_at FROM reports").get().created_at);
  const detail = await (await f.request(f.path)).json();
  assert.equal(detail.pendingReview.reviewer_pubkey, getPublicKey(f.moderator));
  const approval = { ...f.proposal, id: crypto.randomUUID(), reviewID: f.proposal.id };
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", { ...approval, reason: "Different" })).status, 409);
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", { ...approval, reviewID: undefined })).status, 409);
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", approval)).status, 200);
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", approval)).status, 200);
  assert.equal(f.database.sql.prepare("SELECT revision FROM moderation_policy_state").get().revision, 1);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_commits").get().n, 1);
  assert.equal(f.database.sql.prepare("SELECT status FROM moderation_reviews").get().status, "approved");
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_notifications").get().n, 2);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_inbox").get().n, 0);
});

test("returned reviews preserve history and accept a new proposal without resetting the deadline", async () => {
  const f = await reviewedFixture();
  await f.request(`${f.path}/review`, f.moderator, "POST", f.proposal);
  const createdAt = f.database.sql.prepare("SELECT created_at FROM reports").get().created_at;
  const response = { reviewID: f.proposal.id, reason: "Please check context" };
  assert.equal((await f.request(`${f.path}/return-review`, f.moderator, "POST", response)).status, 403);
  assert.equal((await f.request(`${f.path}/return-review`, f.owner, "POST", response)).status, 200);
  assert.equal(f.database.sql.prepare("SELECT response FROM moderation_reviews").get().response, response.reason);
  const proposal = { ...f.proposal, id: crypto.randomUUID(), action: "dismiss", scope: "target", reason: "Context verified" };
  assert.equal((await f.request(`${f.path}/review`, f.moderator, "POST", proposal)).status, 202);
  assert.equal(f.database.sql.prepare("SELECT created_at FROM reports").get().created_at, createdAt);
  const detail = await (await f.request(f.path)).json();
  assert.equal(detail.audit.some(row => row.action === "return-review"), true);
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", { ...proposal, id: crypto.randomUUID(), reviewID: proposal.id })).status, 200);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
});

test("changed evidence and revoked reviewers cannot be approved", async () => {
  const f = await reviewedFixture();
  // A proposal about a report without evidence becomes stale when evidence arrives.
  f.database.sql.prepare("UPDATE reports SET evidence_json=NULL").run();
  const proposal = { ...f.proposal, scope: "target" };
  await f.request(`${f.path}/review`, f.moderator, "POST", proposal);
  await f.request(`${f.path}/evidence`, f.owner, "POST", { evidence: f.evidence });
  const approval = { ...proposal, id: crypto.randomUUID(), reviewID: proposal.id };
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", approval)).status, 409);
  await f.request(`${f.path}/return-review`, f.owner, "POST", { reviewID: proposal.id, reason: "Recheck new evidence" });
  const updated = { ...f.proposal, id: crypto.randomUUID(), reportVersion: 1 };
  await f.request(`${f.path}/review`, f.moderator, "POST", updated);
  await f.request(`admin/roles/${getPublicKey(f.moderator)}`, f.owner, "PUT", { role: null });
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", { ...updated, id: crypto.randomUUID(), reviewID: updated.id })).status, 409);
  assert.equal(f.database.sql.prepare("SELECT revision FROM moderation_policy_state").get().revision, 0);
});

test("official envelopes are owner-only, recipient-private, idempotent and cursor-ordered", async () => {
  const f = await reviewedFixture();
  const decision = { ...f.proposal, id: crypto.randomUUID() };
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", decision)).status, 200);
  assert.equal((await f.request("admin/notifications", f.moderator)).status, 403);
  const queue = await (await f.request(`admin/notifications?commit=${decision.id}`)).json();
  assert.equal(queue.pendingCount, 2);
  const job = queue.notifications.find(row => row.recipient_pubkey === getPublicKey(f.reporter));
  assert.match(job.content, /Your report has been resolved/);
  assert.equal(job.content.includes(getPublicKey(f.author)), false);
  const wraps = [f.reporter, f.owner].map((key, index) => finalizeEvent({
    kind: 1059, created_at: 100 - index, content: "Encrypted by client",
    tags: [["p", getPublicKey(key)]],
  }, generateSecretKey()));
  const path = `admin/notifications/${job.id}`;
  assert.equal((await f.request(path, f.moderator, "POST", { events: wraps })).status, 403);
  assert.equal((await f.request(path, f.owner, "POST", { events: [wraps[0]] })).status, 400);
  assert.equal((await f.request(path, f.owner, "POST", { events: [wraps[0], wraps[0]] })).status, 400);
  assert.equal((await f.request(path, f.owner, "POST", { events: [{ ...wraps[0], content: "Tampered" }, wraps[1]] })).status, 401);
  assert.equal((await f.request(path, f.owner, "POST", { events: wraps })).status, 200);
  assert.equal((await f.request(path, f.owner, "POST", { events: wraps })).status, 200);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_inbox").get().n, 2);
  const inbox = await (await f.request("inbox", f.reporter)).json();
  assert.equal(inbox.events.length, 1);
  assert.equal(JSON.parse(inbox.events[0]).id, wraps[0].id);
  assert.equal((await (await f.request(`inbox?after=${inbox.cursor}`, f.reporter)).json()).events.length, 0);
  assert.equal((await (await f.request("inbox", f.author)).json()).events.length, 0);
  assert.equal((await (await f.request("inbox", f.owner)).json()).events.length, 1);
  assert.equal((await f.request("inbox?after=-1", f.reporter)).status, 400);
});

test("decision, audit and notification tasks roll back together", async () => {
  const f = await reviewedFixture();
  f.database.sql.exec(`CREATE TRIGGER reject_notification BEFORE INSERT ON moderation_notifications
    BEGIN SELECT RAISE(ABORT, 'Simulated storage failure'); END`);
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", { ...f.proposal, id: crypto.randomUUID() })).status, 503);
  assert.equal(f.database.sql.prepare("SELECT revision FROM moderation_policy_state").get().revision, 0);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_commits").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT status FROM reports").get().status, "open");
});

test("HTTP delivery persists both copies atomically and survives failed uploads", async () => {
  const f = await reviewedFixture();
  await f.request(`${f.path}/decision`, f.owner, "POST", { ...f.proposal, id: crypto.randomUUID() });
  const job = (await (await f.request("admin/notifications")).json()).notifications[0];
  const events = [job.recipient_pubkey, getPublicKey(f.owner)].map(recipient => finalizeEvent({
    kind: 1059, created_at: 1, tags: [["p", recipient]], content: "Encrypted",
  }, generateSecretKey()));
  f.database.sql.exec(`CREATE TRIGGER reject_owner_copy BEFORE INSERT ON moderation_inbox
    WHEN NEW.recipient_pubkey='${getPublicKey(f.owner)}' BEGIN SELECT RAISE(ABORT, 'Simulated failure'); END`);
  assert.equal((await f.request(`admin/notifications/${job.id}`, f.owner, "POST", { events })).status, 503);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_inbox").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT delivered_at FROM moderation_notifications WHERE id=?").get(job.id).delivered_at, null);
  assert.equal(f.database.sql.prepare("SELECT status FROM reports").get().status, "resolved");
});

test("revocation during approval transaction cannot apply a previously authorized review", async () => {
  const f = await reviewedFixture();
  await f.request(`${f.path}/review`, f.moderator, "POST", f.proposal);
  const batch = f.database.batch.bind(f.database);
  f.database.batch = async statements => {
    f.database.sql.prepare("DELETE FROM moderation_roles WHERE pubkey=?").run(getPublicKey(f.moderator));
    return batch(statements);
  };
  const result = await f.request(`${f.path}/decision`, f.owner, "POST", { ...f.proposal, id: crypto.randomUUID(), reviewID: f.proposal.id });
  assert.equal(result.status, 409);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_commits").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT status FROM moderation_reviews").get().status, "pending");
});

test("a case changed during approval cannot partially commit a sanction or notifications", async () => {
  const f = await reviewedFixture();
  const batch = f.database.batch.bind(f.database);
  f.database.batch = async statements => {
    f.database.sql.prepare("UPDATE reports SET moderation_version=moderation_version+1").run();
    return batch(statements);
  };
  assert.equal((await f.request(`${f.path}/decision`, f.owner, "POST", { ...f.proposal, id: crypto.randomUUID() })).status, 409);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_commits").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_notifications").get().n, 0);
  assert.equal(f.database.sql.prepare("SELECT revision FROM moderation_policy_state").get().revision, 0);
});

test("grouped resolution notifies each reporter once and does not message the principal itself", async () => {
  const f = await reviewedFixture();
  const insert = f.database.sql.prepare(`INSERT INTO reports
    (id,target_type,target_id,target_author_pubkey,reason,status,created_at,updated_at,reporter_pubkey)
    VALUES (?,'event',?,?,'spam','open',1,1,?)`);
  for (let i = 0; i < 200; i++) insert.run(`duplicate-${i}`, f.evidence.id, getPublicKey(f.author), i % 2 ? getPublicKey(f.reporter) : getPublicKey(f.owner));
  await f.request(`${f.path}/decision`, f.owner, "POST", { ...f.proposal, id: crypto.randomUUID() });
  const jobs = f.database.sql.prepare("SELECT recipient_pubkey FROM moderation_notifications").all();
  assert.equal(jobs.length, 2);
  assert.equal(jobs.some(job => job.recipient_pubkey === getPublicKey(f.owner)), false);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM reports WHERE status='resolved'").get().n, 201);
});

test("HTTP inbox pagination uses insertion cursor rather than randomized wrap timestamps", async () => {
  const f = await reviewedFixture(), commit = crypto.randomUUID();
  await f.request(`${f.path}/decision`, f.owner, "POST", { ...f.proposal, id: commit });
  const insertJob = f.database.sql.prepare("INSERT INTO moderation_notifications(id,commit_id,recipient_pubkey,content,created_at) VALUES (?,?,?,?,?)");
  const insertWrap = f.database.sql.prepare("INSERT INTO moderation_inbox(notification_id,recipient_pubkey,event_id,event_json) VALUES (?,?,?,?)");
  for (let i = 0; i < 51; i++) {
    const recipient = getPublicKey(f.reporter), id = `page-${i}`;
    insertJob.run(id, commit, `unused-recipient-${i}`, "pending", 1);
    const event = finalizeEvent({ kind: 1059, content: `Ciphertext ${i}`, created_at: 1000 - i, tags: [["p", recipient]] }, generateSecretKey());
    insertWrap.run(id, recipient, event.id, JSON.stringify(event));
  }
  const first = await (await f.request("inbox", f.reporter)).json();
  assert.equal(first.events.length, 50);
  assert.equal(first.hasMore, true);
  const second = await (await f.request(`inbox?after=${first.cursor}`, f.reporter)).json();
  assert.equal(second.events.length, 1);
  assert.equal(second.hasMore, false);
  assert.equal(JSON.parse(second.events[0]).content, "Ciphertext 50");
  assert.equal(second.cursor > first.cursor, true);
});

test("NIP-98 binds body, endpoint, method and freshness", async () => {
  const key = generateSecretKey(), url = "https://example.com/action", body = '{"action":"block"}';
  const header = authorization(key, url, "POST", body);
  const request = new Request(url, { method: "POST", headers: { Authorization: header } });
  assert.equal((await authenticate(request, body, Math.floor(Date.now() / 1000))).pubkey, getPublicKey(key));
  await assert.rejects(authenticate(request, "changed", Math.floor(Date.now() / 1000)));
  await assert.rejects(authenticate(new Request(`${url}/other`, { method: "POST", headers: request.headers }), body, Math.floor(Date.now() / 1000)));
  await assert.rejects(authenticate(request, body, Math.floor(Date.now() / 1000) + 120));
});

test("role hierarchy never lets administrators grant administrators", () => {
  assert.equal(canManageRole("owner", "admin", null), true);
  assert.equal(canManageRole("admin", null, "admin"), false);
  assert.equal(canManageRole("admin", "admin", null), false);
  assert.equal(canManageRole("admin", null, "moderator"), true);
  assert.equal(canManageRole("moderator", null, "moderator"), false);
});

test("unconfigured service fails closed and ordinary signing keys have no backoffice access", async () => {
  const f = fixture();
  assert.equal((await f.request("admin/reports", f.author)).status, 403);
  f.env.MODERATION_OWNER_PUBLIC_KEY = "";
  assert.equal((await f.request("session")).status, 503);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_roles").get().n, 0);
});

test("signed report, immutable evidence, policy, appeal, unban and audit roundtrip", async () => {
  const f = fixture();
  assert.equal((await f.request("reports", f.reporter, "POST", { report: f.report, evidence: f.evidence })).status, 202);
  const before = await (await f.request("policy")).json();
  assert.equal(verifyEvent(before), true);
  assert.equal(JSON.parse(before.content).revision, 0);
  const path = `admin/reports/${f.report.id}/decision`;
  assert.equal((await f.request(path, f.owner, "POST", { action: "block", reason: "Spam confirmed" })).status, 200);
  const policy = await (await f.request("policy")).json();
  assert.equal(verifyEvent(policy), true);
  assert.equal(policy.pubkey, getPublicKey(f.signer));
  assert.deepEqual(JSON.parse(policy.content).hiddenEventIDs, [f.evidence.id]);
  assert.equal((await f.request(path, f.owner, "POST", { action: "dismiss", reason: "Wrong action" })).status, 409);
  assert.equal((await f.request("appeals", f.reporter, "POST", { reportID: f.report.id, context: "Not my post" })).status, 403);
  assert.equal((await f.request("appeals", f.author, "POST", { reportID: f.report.id, context: "Please reconsider" })).status, 202);
  assert.equal((await f.request(path, f.owner, "POST", { action: "allow", reason: "Appeal accepted" })).status, 200);
  const after = JSON.parse((await (await f.request("policy")).json()).content);
  assert.equal(after.revision, 2);
  assert.deepEqual(after.hiddenEventIDs, []);
  assert.equal(f.database.sql.prepare("SELECT status FROM moderation_appeals").get().status, "lifted");
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_audit").get().n, 2);
  assert.equal(f.database.sql.prepare("SELECT evidence_json FROM reports").get().evidence_json, JSON.stringify(f.evidence));
  const pending = await (await f.request("admin/reports?status=open")).json();
  assert.equal(pending.reports.length, 0);
});

test("role revocation, protected owner, self escalation and request replay", async () => {
  const f = fixture(), moderator = generateSecretKey(), admin = generateSecretKey();
  const target = getPublicKey(moderator), adminKey = getPublicKey(admin);
  assert.equal((await f.request(`admin/roles/${adminKey}`, f.owner, "PUT", { role: "admin" })).status, 200);
  assert.equal((await f.request(`admin/roles/${target}`, admin, "PUT", { role: "admin" })).status, 403);
  assert.equal((await f.request(`admin/roles/${target}`, admin, "PUT", { role: "moderator" })).status, 200);
  assert.equal((await f.request("admin/reports", moderator)).status, 200);
  assert.equal((await f.request(`admin/roles/${getPublicKey(f.owner)}`, f.owner, "PUT", { role: null })).status, 403);
  assert.equal((await f.request(`admin/roles/${target}`, moderator, "PUT", { role: "admin" })).status, 403);
  const path = `admin/roles/${target}`, body = { role: null };
  const header = authorization(f.owner, `https://example.com/api/moderation/${path}`, "PUT", JSON.stringify(body));
  assert.equal((await f.request(path, f.owner, "PUT", body, header)).status, 200);
  assert.equal((await f.request(path, f.owner, "PUT", body, header)).status, 409);
  assert.equal((await f.request("admin/reports", moderator)).status, 403);
});

test("mismatched evidence and unavailable policy signer cannot produce sanctions", async () => {
  const f = fixture();
  assert.equal((await f.request("reports", f.reporter, "POST", { report: f.report, evidence: f.report })).status, 400);
  await f.request("reports", f.reporter, "POST", { report: f.report });
  f.env.MODERATION_SIGNING_KEY = "";
  assert.equal((await f.request(`admin/reports/${f.report.id}/decision`, f.owner, "POST", { action: "block", reason: "Spam" })).status, 503);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
});

test("the owner can resolve a post-only restriction without signed evidence", async () => {
  const f = fixture();
  await f.request("reports", f.reporter, "POST", { report: f.report });
  const path = `admin/reports/${f.report.id}`;
  const before = await (await f.request(path)).json();
  assert.equal(before.canRestrictAuthor, false);
  assert.equal((await f.request(`${path}/decision`, f.owner, "POST", {
    action: "block", scope: "target", reason: "Violation confirmed", reportVersion: before.report.moderation_version,
  })).status, 200);
  const after = await (await f.request(path)).json();
  assert.equal(after.report.status, "resolved");
  const policy = JSON.parse((await (await f.request("policy")).json()).content);
  assert.deepEqual(policy.hiddenEventIDs, [f.evidence.id]);
  assert.deepEqual(policy.blockedPublicKeys, []);
});

test("combined event and author sanctions require verified evidence and lift together", async () => {
  const f = fixture();
  await f.request("reports", f.reporter, "POST", { report: f.report });
  const path = `admin/reports/${f.report.id}/decision`;
  const decision = { action: "block", scope: "targetAndAuthor", reason: "Violation confirmed" };
  assert.equal((await f.request(path, f.owner, "POST", decision)).status, 409);
  assert.equal((await f.request(`admin/reports/${f.report.id}/evidence`, f.author, "POST", { evidence: f.evidence })).status, 403);
  assert.equal((await f.request(`admin/reports/${f.report.id}/evidence`, f.owner, "POST", { evidence: f.report })).status, 400);
  assert.equal((await f.request(`admin/reports/${f.report.id}/evidence`, f.owner, "POST", { evidence: f.evidence })).status, 200);
  const detail = await (await f.request(`admin/reports/${f.report.id}`)).json();
  assert.equal(detail.canRestrictAuthor, true);
  assert.equal((await f.request(path, f.owner, "POST", decision)).status, 200);
  const policy = JSON.parse((await (await f.request("policy")).json()).content);
  assert.deepEqual(policy.hiddenEventIDs, [f.evidence.id]);
  assert.deepEqual(policy.blockedPublicKeys, [getPublicKey(f.author)]);
  const status = await (await f.request("my-status", f.author)).json();
  assert.equal(status.restrictions.length, 2);
  assert.equal((await f.request("appeals", f.author, "POST", { reportID: f.report.id, context: "Please review both restrictions" })).status, 202);
  assert.equal((await f.request(path, f.owner, "POST", { action: "allow", reason: "Appeal accepted" })).status, 200);
  const after = JSON.parse((await (await f.request("policy")).json()).content);
  assert.deepEqual(after.blockedPublicKeys, []);
  assert.deepEqual(after.hiddenEventIDs, []);
  assert.equal(after.revision, 2);
});

test("lifting an older case cannot erase a later author's sanction", async () => {
  const f = fixture();
  await f.request("reports", f.reporter, "POST", { report: f.report, evidence: f.evidence });
  await f.request(`admin/reports/${f.report.id}/decision`, f.owner, "POST", {
    action: "block", scope: "targetAndAuthor", reason: "First violation"
  });
  const evidence = finalizeEvent({ kind: 1, content: "Second violation", created_at: 3, tags: [] }, f.author);
  const report = finalizeEvent({ kind: 1984, content: "Another event", created_at: 4,
    tags: [["p", getPublicKey(f.author)], ["e", evidence.id, "spam"]] }, f.reporter);
  await f.request("reports", f.reporter, "POST", { report, evidence });
  await f.request(`admin/reports/${report.id}/decision`, f.owner, "POST", {
    action: "block", scope: "targetAndAuthor", reason: "Second violation"
  });
  assert.equal((await f.request(`admin/reports/${f.report.id}/decision`, f.owner, "POST", {
    action: "allow", reason: "Lift first case only"
  })).status, 200);
  const policy = JSON.parse((await (await f.request("policy")).json()).content);
  assert.deepEqual(policy.hiddenEventIDs, [evidence.id]);
  assert.deepEqual(policy.blockedPublicKeys, [getPublicKey(f.author)]);
  assert.equal(f.database.sql.prepare("SELECT report_id FROM moderation_decisions WHERE target_type='pubkey'").get().report_id, report.id);
});

test("open queue prioritizes oldest reports with non-overlapping pagination and deadlines", async () => {
  const f = fixture();
  const now = Math.floor(Date.now() / 1000);
  const insert = f.database.sql.prepare(`INSERT INTO reports(id, target_type, target_id, reason, status, created_at, updated_at)
    VALUES (?, 'pubkey', ?, 'spam', 'open', ?, ?)`);
  for (let index = 0; index < 52; index++) {
    insert.run(`report-${index}`, getPublicKey(f.author), now - 90000 + index, now);
  }
  const first = await (await f.request("admin/reports?status=open&order=oldest")).json();
  assert.equal(first.reports[0].id, "report-0");
  assert.equal(first.reports.length, 50);
  assert.equal(first.summary.openCount, 52);
  assert.equal(first.summary.overdueCount, 52);
  assert.equal(first.summary.nextDeadline, now - 3600);
  const second = await (await f.request(`admin/reports?status=open&order=oldest&after=${first.nextCursor}`)).json();
  assert.deepEqual(second.reports.map(report => report.id), ["report-50", "report-51"]);
  assert.equal(second.nextCursor, null);
  const legacy = await (await f.request("admin/reports?status=open")).json();
  assert.equal(legacy.reports[0].id, "report-51");
  const legacyNext = await (await f.request(`admin/reports?status=open&before=${legacy.nextCursor}`)).json();
  assert.deepEqual(legacyNext.reports.map(report => report.id), ["report-1", "report-0"]);
  f.database.sql.prepare("UPDATE reports SET status='reviewing' WHERE id='report-0'").run();
  const unresolved = await (await f.request("admin/reports?status=open&order=oldest")).json();
  assert.equal(unresolved.reports[0].id, "report-0");
});

test("untrusted reporter author claims cannot be upgraded to author sanctions", async () => {
  const f = fixture(), innocent = generateSecretKey();
  const forgedAttribution = finalizeEvent({ kind: 1984, content: "False author attribution", created_at: 3,
    tags: [["p", getPublicKey(innocent)], ["e", f.evidence.id, "spam"]] }, f.reporter);
  await f.request("reports", f.reporter, "POST", { report: forgedAttribution });
  assert.equal((await f.request(`admin/reports/${forgedAttribution.id}/evidence`, f.owner, "POST", { evidence: f.evidence })).status, 400);
  assert.equal((await f.request(`admin/reports/${forgedAttribution.id}/decision`, f.owner, "POST", {
    action: "block", scope: "targetAndAuthor", reason: "Unverified author"
  })).status, 409);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
});

test("200 equivalent reports form one case and resolve together without losing originals", async () => {
  const f = fixture();
  await f.request("reports", f.reporter, "POST", { report: f.report, evidence: f.evidence });
  const now = Math.floor(Date.now() / 1000);
  const insert = f.database.sql.prepare(`INSERT INTO reports
    (id, target_type, target_id, target_author_pubkey, reason, user_context, status, created_at, updated_at)
    VALUES (?, 'event', ?, ?, ?, ?, 'open', ?, ?)`);
  for (let index = 1; index < 200; index++) {
    insert.run(`duplicate-${index}`, f.evidence.id, getPublicKey(f.author), "spam", `Context ${index}`, now, now);
  }
  insert.run("different-reason", f.evidence.id, getPublicKey(f.author), "malware", "Different allegation", now, now);
  const queue = await (await f.request("admin/reports?status=open&order=oldest&grouped=1")).json();
  assert.equal(queue.reports.length, 2);
  assert.equal(queue.reports[0].id, f.report.id);
  assert.equal(queue.reports[0].report_count, 200);
  assert.equal(queue.summary.openCount, 2);
  assert.equal(queue.summary.reportCount, 201);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
  const path = `admin/reports/${f.report.id}/decision`;
  assert.equal((await f.request(path, f.owner, "POST", {
    action: "block", scope: "targetAndAuthor", reason: "Verified spam"
  })).status, 200);
  const count = f.database.sql.prepare("SELECT count(*) AS n FROM reports WHERE resolved_by_report_id = ? AND status='resolved'").get(f.report.id);
  assert.equal(count.n, 200);
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM reports").get().n, 201);
  assert.equal(f.database.sql.prepare("SELECT user_context FROM reports WHERE id='duplicate-199'").get().user_context, "Context 199");
  assert.equal(f.database.sql.prepare("SELECT status FROM reports WHERE id='different-reason'").get().status, "open");
  const duplicate = await (await f.request("admin/reports/duplicate-199")).json();
  assert.equal(duplicate.report.resolved_by_report_id, f.report.id);
  assert.equal(duplicate.relatedReports, 200);
  assert.equal(duplicate.restrictions.length, 2);
  assert.equal((await f.request("admin/reports/duplicate-199/decision", f.owner, "POST", {
    action: "dismiss", reason: "Must use linked case"
  })).status, 409);
  insert.run("later-report", f.evidence.id, getPublicKey(f.author), "spam", "New evidence after decision", now, now);
  assert.equal((await f.request(path, f.owner, "POST", { action: "allow", reason: "Appeal accepted" })).status, 200);
  assert.equal(f.database.sql.prepare("SELECT status FROM reports WHERE id='later-report'").get().status, "open");
  assert.equal(f.database.sql.prepare("SELECT resolved_by_report_id FROM reports WHERE id='later-report'").get().resolved_by_report_id, null);
  assert.equal(f.database.sql.prepare("SELECT resolution_code FROM reports WHERE id='duplicate-199'").get().resolution_code, "no_violation");
});

test("grouped cases paginate without splitting duplicates or resetting the oldest deadline", async () => {
  const f = fixture();
  const now = Math.floor(Date.now() / 1000);
  const insert = f.database.sql.prepare(`INSERT INTO reports
    (id, target_type, target_id, reason, status, created_at, updated_at)
    VALUES (?, 'pubkey', ?, 'spam', 'open', ?, ?)`);
  for (let index = 0; index < 52; index++) {
    const target = index.toString(16).padStart(64, "0");
    insert.run(`old-${index}`, target, now - 90000, now);
    insert.run(`new-${index}`, target, now, now);
  }
  const first = await (await f.request("admin/reports?status=open&order=oldest&grouped=1")).json();
  assert.equal(first.reports.length, 50);
  assert.equal(first.summary.openCount, 52);
  assert.equal(first.summary.overdueCount, 52);
  assert.equal(first.summary.reportCount, 104);
  assert.equal(first.summary.nextDeadline, now - 3600);
  assert.ok(first.reports.every(report => report.report_count === 2));
  const second = await (await f.request(`admin/reports?status=open&order=oldest&grouped=1&after=${first.nextCursor}`)).json();
  assert.deepEqual(second.reports.map(report => report.id), ["old-50", "old-51"]);
  assert.equal(second.nextCursor, null);
});

test("dismissing equivalent reports closes only the same target and reason", async () => {
  const f = fixture();
  const now = Math.floor(Date.now() / 1000);
  const insert = f.database.sql.prepare(`INSERT INTO reports
    (id, target_type, target_id, reason, status, created_at, updated_at)
    VALUES (?, 'pubkey', ?, ?, 'open', ?, ?)`);
  insert.run("case", getPublicKey(f.author), "spam", now, now);
  insert.run("duplicate", getPublicKey(f.author), "spam", now, now);
  insert.run("other-reason", getPublicKey(f.author), "malware", now, now);
  insert.run("other-person", getPublicKey(f.reporter), "spam", now, now);
  assert.equal((await f.request("admin/reports/case/decision", f.owner, "POST", {
    action: "dismiss", reason: "No violation"
  })).status, 200);
  assert.equal(f.database.sql.prepare("SELECT status FROM reports WHERE id='duplicate'").get().status, "rejected");
  assert.equal(f.database.sql.prepare("SELECT status FROM reports WHERE id='other-reason'").get().status, "open");
  assert.equal(f.database.sql.prepare("SELECT status FROM reports WHERE id='other-person'").get().status, "open");
  assert.equal(f.database.sql.prepare("SELECT count(*) AS n FROM moderation_decisions").get().n, 0);
});
