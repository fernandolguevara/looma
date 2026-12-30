import { Hono } from "hono";
import { finalizeEvent, getPublicKey } from "nostr-tools/pure";
import { reportReasons } from "./report.ts";
import { authenticate, canManageRole, isPublicKey, ModerationError, parseSignedEvent, type ModerationRole } from "./moderation-auth.ts";
import { bugReportsAPI } from "./bug-reports.ts";
import { officialEnvelopes } from "./moderation-inbox.ts";

export type ModerationBindings = {
  Bindings: Env;
  Variables: {
    db: D1DatabaseSession;
    publicKey: string;
    role: ModerationRole | null;
    input: Record<string, unknown>;
    authJSON: string;
    now: number;
  };
};

type ReportRow = {
  id: string; target_type: "event" | "pubkey"; target_id: string;
  target_author_pubkey: string | null; reason: string; user_context: string | null;
  status: string; resolution_code: string | null; created_at: number;
  reporter_pubkey: string | null; evidence_json: string | null; relay_hints_json: string;
  assigned_pubkey: string | null;
  resolved_by_report_id: string | null;
  moderation_version: number;
};

type ReviewRow = {
  id: string; report_id: string; reviewer_pubkey: string; action: string; scope: string;
  reason: string; report_version: number; status: string; created_at: number;
};

export const moderationAPI = new Hono<ModerationBindings>().basePath("/api/moderation");

moderationAPI.onError((error, context) => {
  if (error instanceof ModerationError) return context.json({ error: error.message }, error.status);
  return context.json({ error: "Moderation is temporarily unavailable." }, 503);
});

moderationAPI.use("*", async (context, next) => {
  context.header("Cache-Control", "no-store");
  context.header("X-Content-Type-Options", "nosniff");
  if (!isPublicKey(context.env.MODERATION_OWNER_PUBLIC_KEY)) {
    throw new ModerationError(503, "Moderation has not been configured.");
  }
  context.set("db", context.env.REPORTS_DB.withSession("first-primary"));
  context.set("now", Math.floor(Date.now() / 1000));
  if (context.req.path === "/api/moderation/policy" && context.req.method === "GET") {
    await next();
    return;
  }
  const rawBody = await boundedBody(context.req.raw);
  const auth = await authenticate(context.req.raw, rawBody, context.get("now"));
  let input: unknown = {};
  if (rawBody) {
    try { input = JSON.parse(rawBody); } catch { throw new ModerationError(400, "Invalid JSON body."); }
  }
  if (!input || typeof input !== "object" || Array.isArray(input)) {
    throw new ModerationError(400, "A JSON object is required.");
  }
  context.set("input", input as Record<string, unknown>);
  context.set("publicKey", auth.pubkey);
  context.set("authJSON", JSON.stringify(auth));
  const database = context.get("db");
  if (!["GET", "HEAD"].includes(context.req.method)) {
    const used = await database.prepare(
      "INSERT OR IGNORE INTO moderation_auth_uses(event_id, expires_at) VALUES (?, ?)",
    ).bind(auth.id, context.get("now") + 120).run();
    if (used.meta.changes !== 1) throw new ModerationError(409, "This signed request has already been used.");
    await database.prepare("DELETE FROM moderation_auth_uses WHERE expires_at < ?")
      .bind(context.get("now")).run();
  }
  const storedRole = await database.prepare("SELECT role FROM moderation_roles WHERE pubkey = ?")
    .bind(auth.pubkey).first<{ role: "admin" | "moderator" }>();
  context.set("role", auth.pubkey === context.env.MODERATION_OWNER_PUBLIC_KEY ? "owner" : storedRole?.role ?? null);
  await next();
});

moderationAPI.get("/session", context => context.json({
  publicKey: context.get("publicKey"), role: context.get("role"),
}));

moderationAPI.get("/policy", async context => {
  const signingKey = context.env.MODERATION_SIGNING_KEY;
  if (!isPublicKey(signingKey) || !isPublicKey(context.env.MODERATION_POLICY_PUBLIC_KEY)) {
    throw new ModerationError(503, "The moderation policy signer is not configured.");
  }
  const secret = Uint8Array.from(signingKey.match(/../g)!, value => parseInt(value, 16));
  if (getPublicKey(secret) !== context.env.MODERATION_POLICY_PUBLIC_KEY) {
    throw new ModerationError(503, "The moderation policy signer is not configured.");
  }
  const database = context.get("db");
  const results = await database.batch<Record<string, string | number>>([
    database.prepare("SELECT revision, updated_at FROM moderation_policy_state WHERE id = 1"),
    database.prepare("SELECT target_type, target_id FROM moderation_decisions WHERE action = 'block' ORDER BY target_type, target_id LIMIT 10001"),
  ]);
  const state = results[0].results[0];
  const targets = results[1].results;
  if (targets.length > 10000) throw new ModerationError(503, "The policy requires pagination.");
  const content = {
    schemaVersion: 1, revision: Number(state.revision),
    blockedPublicKeys: targets.filter(row => row.target_type === "pubkey").map(row => row.target_id),
    hiddenEventIDs: targets.filter(row => row.target_type === "event").map(row => row.target_id),
  };
  const policy = finalizeEvent({
    kind: 30078, created_at: Number(state.updated_at),
    tags: [["d", "a-social-media-moderation"]], content: JSON.stringify(content),
  }, secret);
  const etag = `"${policy.id}"`;
  context.header("ETag", etag);
  context.header("Cache-Control", "public, max-age=60, must-revalidate");
  if (context.req.header("If-None-Match") === etag) return context.body(null, 304);
  return context.json(policy);
});

moderationAPI.post("/reports", async context => {
  const input = context.get("input");
  const report = parseSignedEvent(input.report);
  if (report.kind !== 1984 || report.pubkey !== context.get("publicKey")
    || report.created_at > context.get("now") + 60) {
    throw new ModerationError(400, "Invalid NIP-56 report.");
  }
  const authors = report.tags.filter(tag => tag[0] === "p");
  const events = report.tags.filter(tag => tag[0] === "e");
  if (authors.length !== 1 || !isPublicKey(authors[0][1]) || events.length > 1) {
    throw new ModerationError(400, "Report one event or account at a time.");
  }
  const targetType = events.length ? "event" : "pubkey";
  const target = events[0] ?? authors[0];
  const reason = target[2];
  if (!isPublicKey(target[1]) || !reportReasons.some(value => value === reason) || report.content.length > 500) {
    throw new ModerationError(400, "Invalid report target or reason.");
  }
  const relayHints = validateRelays(input.relayHints);
  let evidenceJSON: string | null = null;
  if (input.evidence != null) {
    const evidence = parseSignedEvent(input.evidence);
    if (targetType !== "event" || evidence.id !== target[1] || evidence.pubkey !== authors[0][1]) {
      throw new ModerationError(400, "Evidence does not match the reported event.");
    }
    evidenceJSON = JSON.stringify(evidence);
  }
  const database = context.get("db");
  const existing = await database.prepare("SELECT id FROM reports WHERE id = ?").bind(report.id).first();
  if (existing) return context.json({ receipt: report.id, status: "received" });
  const count = await database.prepare("SELECT count(*) AS count FROM reports WHERE reporter_pubkey = ? AND created_at > ?")
    .bind(report.pubkey, context.get("now") - 3600).first<{ count: number }>();
  if ((count?.count ?? 0) >= 20) throw new ModerationError(429, "Too many reports. Please try again later.");
  await database.prepare(`INSERT OR IGNORE INTO reports
    (id, target_type, target_id, target_author_pubkey, reason, user_context, status,
      created_at, updated_at, reporter_pubkey, signed_report_json, relay_hints_json, evidence_json)
    VALUES (?, ?, ?, ?, ?, ?, 'open', ?, ?, ?, ?, ?, ?)`).bind(
    report.id, targetType, target[1], targetType === "event" ? authors[0][1] : null,
    reason, report.content || null, context.get("now"), context.get("now"), report.pubkey,
    JSON.stringify(report), JSON.stringify(relayHints), evidenceJSON,
  ).run();
  return context.json({ receipt: report.id, status: "received" }, 202);
});

moderationAPI.get("/my-status", async context => {
  const rows = await context.get("db").prepare(`SELECT d.*, r.reason AS report_reason
    FROM moderation_decisions d JOIN reports r ON r.id = d.report_id
    WHERE d.action = 'block' AND (r.target_author_pubkey = ? OR (d.target_type = 'pubkey' AND d.target_id = ?))
    ORDER BY d.updated_at DESC LIMIT 100`).bind(context.get("publicKey"), context.get("publicKey")).all();
  const appeals = await context.get("db").prepare(`SELECT id, report_id, context, status, created_at
    FROM moderation_appeals WHERE appellant_pubkey = ? ORDER BY created_at DESC LIMIT 100`)
    .bind(context.get("publicKey")).all();
  return context.json({ restrictions: rows.results, appeals: appeals.results });
});

moderationAPI.post("/appeals", async context => {
  const input = context.get("input");
  const reportID = text(input.reportID, 100);
  const statement = text(input.context, 500);
  const report = await context.get("db").prepare("SELECT * FROM reports WHERE id = ?")
    .bind(reportID).first<ReportRow>();
  const author = report?.target_type === "pubkey" ? report.target_id : report?.target_author_pubkey;
  if (!report || author !== context.get("publicKey")) throw new ModerationError(403, "Only the reported author can appeal.");
  const decision = await context.get("db").prepare("SELECT action FROM moderation_decisions WHERE report_id = ? AND action = 'block'")
    .bind(reportID).first();
  if (!decision) throw new ModerationError(409, "This report has no active restriction.");
  const id = crypto.randomUUID();
  await context.get("db").prepare(`INSERT OR IGNORE INTO moderation_appeals
    (id, report_id, appellant_pubkey, context, created_at) VALUES (?, ?, ?, ?, ?)`)
    .bind(id, reportID, author, statement, context.get("now")).run();
  return context.json({ status: "received" }, 202);
});

// HTTP delivery is private to this app, not an advertised NIP-01 relay.
moderationAPI.get("/inbox", async context => {
  const after = Number(context.req.query("after") ?? 0);
  if (!Number.isSafeInteger(after) || after < 0) throw new ModerationError(400, "Invalid cursor.");
  const rows = await context.get("db").prepare(`SELECT sequence, event_json FROM moderation_inbox
    WHERE recipient_pubkey=? AND sequence>? ORDER BY sequence LIMIT 51`)
    .bind(context.get("publicKey"), after).all<{ sequence: number; event_json: string }>();
  const page = rows.results.slice(0, 50);
  return context.json({ events: page.map(row => row.event_json),
    cursor: page.at(-1)?.sequence ?? after, hasMore: rows.results.length > 50 });
});

moderationAPI.use("/admin/*", async (context, next) => {
  if (!context.get("role")) throw new ModerationError(403, "This identity is not a moderator.");
  await next();
});

moderationAPI.route("/", bugReportsAPI);

moderationAPI.get("/admin/notifications", async context => {
  if (context.get("role") !== "owner") throw new ModerationError(403, "Only the principal account can sign official messages.");
  const commit = context.req.query("commit") ?? null;
  const rows = await context.get("db").prepare(`SELECT id, recipient_pubkey, content, created_at
    FROM moderation_notifications WHERE delivered_at IS NULL AND (? IS NULL OR commit_id=?) ORDER BY created_at, id LIMIT 25`)
    .bind(commit, commit).all();
  const count = await context.get("db").prepare("SELECT count(*) AS count FROM moderation_notifications WHERE delivered_at IS NULL AND (? IS NULL OR commit_id=?)")
    .bind(commit, commit).first<{ count: number }>();
  return context.json({ notifications: rows.results, pendingCount: count?.count ?? 0 });
});

moderationAPI.post("/admin/notifications/:id", async context => {
  if (context.get("role") !== "owner") throw new ModerationError(403, "Only the principal account can send official messages.");
  const database = context.get("db");
  const job = await database.prepare("SELECT * FROM moderation_notifications WHERE id=?")
    .bind(context.req.param("id")).first<{ id: string; recipient_pubkey: string; delivered_at: number | null }>();
  if (!job) throw new ModerationError(404, "Notification not found.");
  if (job.delivered_at !== null) return context.json({ status: "delivered" });
  const envelopes = officialEnvelopes(context.get("input").events, job.recipient_pubkey, context.env.MODERATION_OWNER_PUBLIC_KEY);
  // Both copies and the delivery receipt commit together; retries cannot duplicate a message.
  await database.batch([
    ...envelopes.map(({ event, recipient }) => database.prepare(`INSERT INTO moderation_inbox
      (notification_id, recipient_pubkey, event_id, event_json) SELECT ?, ?, ?, ?
      WHERE EXISTS (SELECT 1 FROM moderation_notifications WHERE id=? AND delivered_at IS NULL)
      ON CONFLICT(notification_id, recipient_pubkey) DO NOTHING`)
      .bind(job.id, recipient, event.id, JSON.stringify(event), job.id)),
    database.prepare("UPDATE moderation_notifications SET delivered_at=? WHERE id=? AND delivered_at IS NULL")
      .bind(context.get("now"), job.id),
  ]);
  return context.json({ status: "delivered" });
});

moderationAPI.post("/admin/reports/:id/review", async context => {
  if (context.get("role") === "owner") throw new ModerationError(409, "The principal account can resolve this case directly.");
  const input = context.get("input");
  const { action, scope, reason } = decisionInput(input);
  const database = context.get("db");
  const report = await database.prepare("SELECT * FROM reports WHERE id=?").bind(context.req.param("id")).first<ReportRow>();
  if (!report) throw new ModerationError(404, "Report not found.");
  validateCaseTarget(report, action, scope);
  if (input.reportVersion != null && input.reportVersion !== report.moderation_version) throw new ModerationError(409, "The case changed. Reload before submitting.");
  const id = text(input.id, 100);
  const pending = await database.prepare("SELECT * FROM moderation_reviews WHERE report_id=? AND status='pending'").bind(report.id).first<ReviewRow>();
  if (pending) {
    if (pending.id === id && pending.reviewer_pubkey === context.get("publicKey") && pending.action === action && pending.scope === scope && pending.reason === reason) {
      return context.json({ status: "pending" }, 202);
    }
    throw new ModerationError(409, "This case already awaits principal approval.");
  }
  const guard = "EXISTS (SELECT 1 FROM moderation_roles WHERE pubkey=?) AND EXISTS (SELECT 1 FROM reports WHERE id=? AND moderation_version=?)";
  const authority = [context.get("publicKey"), report.id, report.moderation_version];
  const results = await database.batch([
    database.prepare(`INSERT INTO moderation_reviews
      (id, report_id, reviewer_pubkey, action, scope, reason, report_version, status, created_at, auth_event_json)
      SELECT ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ? WHERE ${guard}`)
      .bind(id, report.id, context.get("publicKey"), action, scope, reason, report.moderation_version, context.get("now"), context.get("authJSON"), ...authority),
    database.prepare(`INSERT INTO moderation_audit(id, actor_pubkey, action, target_id, reason, auth_event_json, created_at)
      SELECT ?, ?, 'review', ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM moderation_reviews WHERE id=?)`)
      .bind(crypto.randomUUID(), context.get("publicKey"), report.id, reason, context.get("authJSON"), context.get("now"), id),
  ]);
  if (results[0].meta.changes !== 1) throw new ModerationError(409, "The case or your access changed. Reload the case.");
  return context.json({ status: "pending" }, 202);
});

moderationAPI.post("/admin/reports/:id/return-review", async context => {
  if (context.get("role") !== "owner") throw new ModerationError(403, "Principal approval is required.");
  const input = context.get("input"), database = context.get("db");
  const reason = text(input.reason, 500), id = text(input.reviewID, 100);
  const results = await database.batch([
    database.prepare(`UPDATE moderation_reviews SET status='returned', resolved_at=?, approver_pubkey=?, response=?
      WHERE id=? AND report_id=? AND status='pending'`)
      .bind(context.get("now"), context.get("publicKey"), reason, id, context.req.param("id")),
    database.prepare(`INSERT INTO moderation_audit(id, actor_pubkey, action, target_id, reason, auth_event_json, created_at)
      SELECT ?, ?, 'return-review', ?, ?, ?, ? WHERE changes()=1`)
      .bind(crypto.randomUUID(), context.get("publicKey"), context.req.param("id"), reason, context.get("authJSON"), context.get("now")),
  ]);
  if (results[0].meta.changes !== 1) throw new ModerationError(409, "This review is no longer pending.");
  return context.json({ status: "returned" });
});

moderationAPI.get("/admin/reports", async context => {
  const before = Number(context.req.query("before") ?? Number.MAX_SAFE_INTEGER);
  const after = Number(context.req.query("after") ?? 0);
  const status = context.req.query("status") ?? "all";
  const order = context.req.query("order") ?? "newest";
  const grouped = context.req.query("grouped") === "1" && status === "open" && order === "oldest";
  if (order !== "oldest" && order !== "newest") throw new ModerationError(400, "Invalid queue order.");
  if (!Number.isSafeInteger(before) || before < 0 || !Number.isSafeInteger(after) || after < 0) throw new ModerationError(400, "Invalid cursor.");
  if (!["all", "open", "approval", "reviewing", "resolved", "rejected"].includes(status)) throw new ModerationError(400, "Invalid report status.");
  const database = context.get("db");
  const data = status === "approval"
    ? await database.prepare(`SELECT r.rowid AS cursor, r.* FROM reports r JOIN moderation_reviews v ON v.report_id=r.id
      WHERE v.status='pending' AND r.rowid>? ORDER BY r.rowid LIMIT 51`).bind(after).all<ReportRow & { cursor: number }>()
    : grouped
    ? await database.prepare(`WITH groups AS (
        SELECT min(rowid) AS cursor, count(*) AS report_count FROM reports
        WHERE status IN ('open', 'reviewing') GROUP BY target_type, target_id, reason
      ) SELECT r.rowid AS cursor, r.*, g.report_count FROM reports r JOIN groups g ON r.rowid = g.cursor
      WHERE g.cursor > ? ORDER BY g.cursor ASC LIMIT 51`).bind(after).all<ReportRow & { cursor: number }>()
    : status === "open" && order === "oldest"
    ? await database.prepare(`SELECT rowid AS cursor, * FROM reports WHERE rowid > ? AND status IN ('open', 'reviewing')
      ORDER BY rowid ASC LIMIT 51`).bind(after).all<ReportRow & { cursor: number }>()
    : await database.prepare(`SELECT rowid AS cursor, * FROM reports WHERE rowid < ? AND (? = 'all' OR status = ?)
      ORDER BY rowid DESC LIMIT 51`).bind(before, status, status).all<ReportRow & { cursor: number }>();
  const summary = grouped
    ? await database.prepare(`SELECT count(*) AS openCount,
        coalesce(sum(CASE WHEN oldest <= ? THEN 1 ELSE 0 END), 0) AS overdueCount,
        min(oldest) + 86400 AS nextDeadline, coalesce(sum(report_count), 0) AS reportCount
        FROM (SELECT min(created_at) AS oldest, count(*) AS report_count FROM reports
          WHERE status IN ('open', 'reviewing') GROUP BY target_type, target_id, reason)`)
        .bind(context.get("now") - 86400).first()
    : await database.prepare(`SELECT count(*) AS openCount,
    coalesce(sum(CASE WHEN created_at <= ? THEN 1 ELSE 0 END), 0) AS overdueCount,
    min(created_at) + 86400 AS nextDeadline FROM reports WHERE status IN ('open', 'reviewing')`)
    .bind(context.get("now") - 86400).first();
  return context.json({ reports: data.results.slice(0, 50), nextCursor: data.results.length > 50 ? data.results[49].cursor : null, summary });
});

moderationAPI.get("/admin/reports/:id", async context => {
  const database = context.get("db");
  const id = context.req.param("id");
  const report = await database.prepare("SELECT * FROM reports WHERE id = ?").bind(id).first<ReportRow>();
  if (!report) throw new ModerationError(404, "Report not found.");
  const caseID = report.resolved_by_report_id ?? id;
  const appeals = await database.prepare("SELECT * FROM moderation_appeals WHERE report_id = ? ORDER BY created_at DESC").bind(caseID).all();
  const audit = await database.prepare("SELECT id, actor_pubkey, action, reason, created_at FROM moderation_audit WHERE target_id = ? ORDER BY created_at DESC LIMIT 100").bind(caseID).all();
  const related = await database.prepare("SELECT count(*) AS count FROM reports WHERE target_type = ? AND target_id = ? AND reason = ?")
    .bind(report.target_type, report.target_id, report.reason).first<{ count: number }>();
  const restrictions = await database.prepare("SELECT * FROM moderation_decisions WHERE report_id = ? AND action = 'block'")
    .bind(caseID).all();
  const review = await database.prepare("SELECT id, report_id, reviewer_pubkey, action, scope, reason, report_version, status, created_at FROM moderation_reviews WHERE report_id=? AND status='pending'")
    .bind(caseID).first();
  return context.json({ report, appeals: appeals.results, audit: audit.results, relatedReports: related?.count ?? 1,
    restrictions: restrictions.results, pendingReview: review, canRestrictAuthor: report.target_type === "event" && report.evidence_json !== null });
});

moderationAPI.post("/admin/reports/:id/evidence", async context => {
  const database = context.get("db");
  const report = await database.prepare("SELECT * FROM reports WHERE id = ?").bind(context.req.param("id")).first<ReportRow>();
  if (!report) throw new ModerationError(404, "Report not found.");
  const evidence = parseSignedEvent(context.get("input").evidence);
  if (report.target_type !== "event" || evidence.id !== report.target_id || evidence.pubkey !== report.target_author_pubkey) {
    throw new ModerationError(400, "Evidence does not match the reported event and author.");
  }
  const guard = "(? = ? OR EXISTS (SELECT 1 FROM moderation_roles WHERE pubkey = ?))";
  const authority = [context.get("publicKey"), context.env.MODERATION_OWNER_PUBLIC_KEY, context.get("publicKey")];
  const results = await database.batch([
    database.prepare(`UPDATE reports SET moderation_version=moderation_version + CASE WHEN evidence_json IS NULL THEN 1 ELSE 0 END,
      evidence_json = coalesce(evidence_json, ?) WHERE id = ? AND ${guard}`)
      .bind(JSON.stringify(evidence), report.id, ...authority),
    database.prepare(`INSERT INTO moderation_audit(id, actor_pubkey, action, target_id, reason, auth_event_json, created_at)
      SELECT ?, ?, 'evidence', ?, 'Verified signed event evidence', ?, ? WHERE ${guard}`)
      .bind(crypto.randomUUID(), context.get("publicKey"), report.id, context.get("authJSON"), context.get("now"), ...authority),
  ]);
  if (results[0].meta.changes === 0) throw new ModerationError(403, "Moderator access was revoked.");
  return context.json({ status: "saved" });
});

moderationAPI.get("/admin/appeals", async context => {
  const rows = await context.get("db").prepare("SELECT * FROM moderation_appeals WHERE status = 'open' ORDER BY created_at LIMIT 100").all();
  return context.json({ appeals: rows.results });
});

moderationAPI.post("/admin/reports/:id/decision", async context => {
  if (context.get("role") !== "owner") throw new ModerationError(403, "Submit a review for principal approval instead.");
  const input = context.get("input");
  const { action, scope, reason } = decisionInput(input);
  const database = context.get("db");
  const reportID = context.req.param("id");
  const commitID = input.id == null ? crypto.randomUUID() : text(input.id, 100);
  const reviewID = input.reviewID == null ? null : text(input.reviewID, 100);
  const existing = await database.prepare("SELECT * FROM moderation_commits WHERE id=?").bind(commitID)
    .first<{ report_id: string; review_id: string | null; action: string; scope: string; reason: string }>();
  if (existing) {
    if (existing.report_id !== reportID || existing.review_id !== reviewID || existing.action !== action || existing.scope !== scope || existing.reason !== reason) {
      throw new ModerationError(409, "This decision identifier has already been used.");
    }
    return context.json({ status: "saved" });
  }
  const report = await database.prepare("SELECT * FROM reports WHERE id = ?").bind(reportID).first<ReportRow>();
  if (!report) throw new ModerationError(404, "Report not found.");
  validateCaseTarget(report, action, scope);
  if (input.reportVersion != null && input.reportVersion !== report.moderation_version) throw new ModerationError(409, "The case changed. Reload before approving.");
  const review = await database.prepare("SELECT * FROM moderation_reviews WHERE report_id=? AND status='pending'")
    .bind(reportID).first<ReviewRow>();
  if (reviewID || review) {
    if (!review || review.id !== reviewID || review.action !== action || review.scope !== scope || review.reason !== reason
      || review.report_version !== report.moderation_version) {
      throw new ModerationError(409, "The proposed decision changed or is stale. Reload or return the review.");
    }
    const reviewer = await database.prepare("SELECT 1 FROM moderation_roles WHERE pubkey=?").bind(review.reviewer_pubkey).first();
    if (!reviewer) throw new ModerationError(409, "The reviewer no longer has moderation access. Return this review.");
  }
  if (action === "allow") {
    const active = await database.prepare("SELECT 1 FROM moderation_decisions WHERE report_id = ? AND action = 'block'")
      .bind(reportID).first();
    if (!active) throw new ModerationError(409, "This case has no active restriction to lift.");
  }
  if (action === "dismiss") {
    const blocked = await database.prepare("SELECT 1 FROM moderation_decisions WHERE report_id = ? AND action = 'block'")
      .bind(reportID).first();
    if (blocked) throw new ModerationError(409, "Lift the active restriction instead of dismissing this report.");
  }
  if (action !== "dismiss") {
    const key = context.env.MODERATION_SIGNING_KEY;
    if (!isPublicKey(key) || !isPublicKey(context.env.MODERATION_POLICY_PUBLIC_KEY)
      || getPublicKey(Uint8Array.from(key.match(/../g)!, value => parseInt(value, 16))) !== context.env.MODERATION_POLICY_PUBLIC_KEY) {
      throw new ModerationError(503, "Policy distribution must be configured before enforcing decisions.");
    }
  }
  const guard = "EXISTS (SELECT 1 FROM moderation_commits WHERE id=?)";
  const authority = [commitID];
  // The version/approval guard is evaluated inside the same transaction as the sanction.
  const statements: D1PreparedStatement[] = [database.prepare(`INSERT INTO moderation_commits
    (id, report_id, review_id, actor_pubkey, action, scope, reason, created_at)
    SELECT ?, ?, ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM reports WHERE id=? AND moderation_version=?)
    AND ((? IS NULL AND NOT EXISTS (SELECT 1 FROM moderation_reviews WHERE report_id=? AND status='pending'))
      OR EXISTS (SELECT 1 FROM moderation_reviews v JOIN moderation_roles m ON m.pubkey=v.reviewer_pubkey
      WHERE v.id=? AND v.status='pending' AND v.report_version=?))`)
    .bind(commitID, reportID, reviewID, context.get("publicKey"), action, scope, reason, context.get("now"),
      reportID, report.moderation_version, reviewID, reportID, reviewID, report.moderation_version)];
  const closePendingGroup = action !== "allow" && ["open", "reviewing"].includes(report.status);
  statements.push(database.prepare(`UPDATE reports SET moderation_version=moderation_version+1, status = ?, resolution_code = ?, updated_at = ?, resolved_at = ?, delete_after = ?, resolved_by_report_id = ?
    WHERE (id = ? OR resolved_by_report_id = ?) AND ${guard}`).bind(
    action === "dismiss" ? "rejected" : "resolved",
    action === "block" ? (report.target_type === "event" ? "event_unavailable" : "pubkey_unavailable") : "no_violation",
    context.get("now"), context.get("now"), context.get("now") + 90 * 86400, reportID, reportID, reportID, ...authority,
  ));
  if (closePendingGroup) {
    statements.push(database.prepare(`UPDATE reports SET moderation_version=moderation_version+1, status=?, resolution_code=?, updated_at=?, resolved_at=?, delete_after=?, resolved_by_report_id=?
      WHERE target_type=? AND target_id=? AND reason=? AND status IN ('open', 'reviewing') AND ${guard}`)
      .bind(action === "dismiss" ? "rejected" : "resolved",
        action === "block" ? (report.target_type === "event" ? "event_unavailable" : "pubkey_unavailable") : "no_violation",
        context.get("now"), context.get("now"), context.get("now") + 90 * 86400, reportID,
        report.target_type, report.target_id, report.reason, ...authority));
  }
  if (action !== "dismiss") {
    if (action === "allow") {
      statements.push(database.prepare(`UPDATE moderation_decisions SET action='allow', reason=?, actor_pubkey=?, updated_at=?
        WHERE report_id=? AND action='block' AND ${guard}`)
        .bind(reason, context.get("publicKey"), context.get("now"), reportID, ...authority));
    } else {
      const targets = [{ type: report.target_type, id: report.target_id }];
      if (scope === "targetAndAuthor") targets.push({ type: "pubkey", id: report.target_author_pubkey! });
      for (const target of targets) statements.push(database.prepare(`INSERT INTO moderation_decisions
      (target_type, target_id, report_id, action, reason, actor_pubkey, updated_at)
      SELECT ?, ?, ?, ?, ?, ?, ? WHERE ${guard}
      ON CONFLICT(target_type, target_id) DO UPDATE SET report_id=excluded.report_id,
      action=excluded.action, reason=excluded.reason, actor_pubkey=excluded.actor_pubkey, updated_at=excluded.updated_at`)
        .bind(target.type, target.id, reportID, action, reason, context.get("publicKey"), context.get("now"), ...authority));
    }
    statements.push(database.prepare(`UPDATE moderation_policy_state SET revision=revision+1, updated_at=? WHERE id=1 AND ${guard}`)
      .bind(context.get("now"), ...authority));
    statements.push(database.prepare(`UPDATE moderation_appeals SET status=?, resolved_at=? WHERE report_id=? AND status='open' AND ${guard}`)
      .bind(action === "allow" ? "lifted" : "upheld", context.get("now"), reportID, ...authority));
  }
  statements.push(database.prepare(`INSERT INTO moderation_audit (id, actor_pubkey, action, target_id, reason, auth_event_json, created_at)
    SELECT ?, ?, ?, ?, ?, ?, ? WHERE ${guard}`)
    .bind(crypto.randomUUID(), context.get("publicKey"), action, reportID, reason, context.get("authJSON"), context.get("now"), ...authority));
  statements.push(database.prepare(`UPDATE moderation_reviews SET status=CASE WHEN id=? THEN 'approved' ELSE 'superseded' END,
    resolved_at=?, approver_pubkey=? WHERE status='pending' AND report_id IN
    (SELECT id FROM reports WHERE id=? OR resolved_by_report_id=?) AND ${guard}`)
    .bind(reviewID, context.get("now"), context.get("publicKey"), reportID, reportID, ...authority));
  const reporterMessage = officialMessage("reporter", reportID, commitID, action, scope, reason);
  statements.push(database.prepare(`INSERT INTO moderation_notifications(id, commit_id, recipient_pubkey, content, created_at)
    SELECT ? || ':' || reporter_pubkey, ?, reporter_pubkey, ?, ? FROM reports
    WHERE (id=? OR resolved_by_report_id=?) AND reporter_pubkey IS NOT NULL AND reporter_pubkey<>? AND ${guard}
    GROUP BY reporter_pubkey ON CONFLICT(commit_id, recipient_pubkey) DO NOTHING`)
    .bind(commitID, commitID, reporterMessage, context.get("now"), reportID, reportID, context.env.MODERATION_OWNER_PUBLIC_KEY, ...authority));
  const author = report.target_type === "pubkey" ? report.target_id : report.target_author_pubkey;
  if (author && author !== context.env.MODERATION_OWNER_PUBLIC_KEY && action !== "dismiss") {
    statements.push(database.prepare(`INSERT INTO moderation_notifications(id, commit_id, recipient_pubkey, content, created_at)
      SELECT ?, ?, ?, ?, ? WHERE ${guard} ON CONFLICT(commit_id, recipient_pubkey) DO UPDATE SET content=excluded.content`)
      .bind(`${commitID}:${author}`, commitID, author, officialMessage("author", reportID, commitID, action, scope, reason), context.get("now"), ...authority));
  }
  const results = await database.batch(statements);
  if (results[0].meta.changes === 0) throw new ModerationError(409, "The case or review changed. Reload before approving.");
  return context.json({ status: "saved" });
});

function decisionInput(input: Record<string, unknown>) {
  const action = input.action, scope = input.scope ?? "target";
  if (action !== "block" && action !== "allow" && action !== "dismiss") throw new ModerationError(400, "Invalid decision.");
  if (scope !== "target" && scope !== "targetAndAuthor") throw new ModerationError(400, "Invalid decision scope.");
  if (action !== "block" && scope !== "target") throw new ModerationError(400, "Only a restriction can include the author scope.");
  return { action, scope, reason: text(input.reason, 500) };
}

function validateCaseTarget(report: ReportRow, action: string, scope: string) {
  if (report.resolved_by_report_id && report.resolved_by_report_id !== report.id) {
    throw new ModerationError(409, `Open the group decision in case ${report.resolved_by_report_id}.`);
  }
  if (action === "block" && scope === "targetAndAuthor") {
    if (report.target_type !== "event" || !report.evidence_json) throw new ModerationError(409, "Recover signed evidence before restricting the author.");
    const evidence = parseSignedEvent(JSON.parse(report.evidence_json));
    if (evidence.id !== report.target_id || evidence.pubkey !== report.target_author_pubkey) throw new ModerationError(409, "Evidence does not match the reported author.");
  }
}

function officialMessage(audience: "reporter" | "author", reportID: string, commitID: string, action: string, scope: string, reason: string) {
  const outcome = action === "allow" ? "The restrictions associated with this case have been lifted."
    : action === "dismiss" ? "The report was reviewed and dismissed."
    : scope === "targetAndAuthor" ? "The reported post and its author have been restricted in a social media."
    : "The reported content or account has been restricted in a social media.";
  return `a social media - Safety\n\n${audience === "reporter" ? "Your report has been resolved." : "A moderation decision concerns your account or content."}\n${outcome}\n\nReason: ${reason}\nCase: ${reportID}\nDecision: ${commitID}`
    + (audience === "author" && action === "block" ? "\n\nYou can appeal in Settings > Safety & Appeals, or contact global@logicomnipresence.com. Restrictions apply only within a social media, not across Nostr." : "");
}

moderationAPI.get("/admin/roles", async context => {
  if (context.get("role") === "moderator") throw new ModerationError(403, "Administrator access is required.");
  const roles = await context.get("db").prepare("SELECT pubkey, role, updated_at FROM moderation_roles ORDER BY pubkey").all();
  return context.json({ ownerPublicKey: context.env.MODERATION_OWNER_PUBLIC_KEY, roles: roles.results });
});

moderationAPI.put("/admin/roles/:pubkey", async context => {
  const target = context.req.param("pubkey");
  if (!isPublicKey(target) || target === context.env.MODERATION_OWNER_PUBLIC_KEY || target === context.get("publicKey")) {
    throw new ModerationError(403, "The owner and your own role cannot be changed here.");
  }
  const input = context.get("input");
  const nextRole = input.role === null ? null : text(input.role, 20);
  const database = context.get("db");
  const current = await database.prepare("SELECT role FROM moderation_roles WHERE pubkey = ?").bind(target).first<{ role: string }>();
  const role = context.get("role");
  if (!role || !canManageRole(role, current?.role ?? null, nextRole)) {
    throw new ModerationError(403, "You cannot grant or revoke this role.");
  }
  const guard = `(? = ? OR (EXISTS (SELECT 1 FROM moderation_roles WHERE pubkey = ? AND role = 'admin')
    AND NOT EXISTS (SELECT 1 FROM moderation_roles WHERE pubkey = ? AND role = 'admin') AND (? IS NULL OR ? = 'moderator')))`;
  const authority = [context.get("publicKey"), context.env.MODERATION_OWNER_PUBLIC_KEY, context.get("publicKey"), target, nextRole, nextRole];
  const mutation = nextRole === null
    ? database.prepare(`DELETE FROM moderation_roles WHERE pubkey=? AND ${guard}`).bind(target, ...authority)
    : database.prepare(`INSERT INTO moderation_roles(pubkey, role, granted_by, updated_at)
      SELECT ?, ?, ?, ? WHERE ${guard}
      ON CONFLICT(pubkey) DO UPDATE SET role=excluded.role, granted_by=excluded.granted_by, updated_at=excluded.updated_at`)
      .bind(target, nextRole, context.get("publicKey"), context.get("now"), ...authority);
  const audit = database.prepare(`INSERT INTO moderation_audit(id, actor_pubkey, action, target_id, reason, auth_event_json, created_at)
    SELECT ?, ?, 'role', ?, ?, ?, ? WHERE ${guard}`)
    .bind(crypto.randomUUID(), context.get("publicKey"), target, nextRole ?? "revoked", context.get("authJSON"), context.get("now"), ...authority);
  const results = await database.batch([audit, mutation]);
  if (results[0].meta.changes === 0) throw new ModerationError(403, "Administrator access changed.");
  return context.json({ status: "saved" });
});

function text(value: unknown, maximum: number): string {
  if (typeof value !== "string" || !value.trim() || value.trim().length > maximum) {
    throw new ModerationError(400, "A valid reason or identifier is required.");
  }
  return value.trim();
}

function validateRelays(value: unknown): string[] {
  if (value === undefined) return [];
  if (!Array.isArray(value) || value.length > 8) throw new ModerationError(400, "Too many relay hints.");
  return Array.from(new Set(value.map(item => {
    if (typeof item !== "string" || item.length > 512) throw new ModerationError(400, "Invalid relay hint.");
    let url: URL;
    try { url = new URL(item); } catch { throw new ModerationError(400, "Invalid relay hint."); }
    if (url.protocol !== "wss:" || url.username || url.password) throw new ModerationError(400, "Invalid relay hint.");
    return url.href;
  })));
}

async function boundedBody(request: Request): Promise<string> {
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    length += value.byteLength;
    if (length > 65536) {
      await reader.cancel();
      throw new ModerationError(413, "Request body is too large.");
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  try { return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes); }
  catch { throw new ModerationError(400, "Invalid request encoding."); }
}
