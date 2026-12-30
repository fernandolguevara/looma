import { Hono, type Context } from "hono";
import { isPublicKey, ModerationError } from "./moderation-auth.ts";
import type { ModerationBindings } from "./moderation-api.ts";
import { officialEnvelopes } from "./moderation-inbox.ts";

type BugReport = {
  id: string;
  reporter_pubkey: string;
  description: string;
  app_version: string;
  app_build: string;
  post_id: string | null;
  created_at: number;
  resolved_at: number | null;
  resolution_note: string | null;
  resolved_build: string | null;
  notification_content: string | null;
  notified_at: number | null;
};

export const bugReportsAPI = new Hono<ModerationBindings>();

bugReportsAPI.post("/bug-reports", async context => {
  const input = context.get("input");
  const id = reportID(input.id);
  const description = requiredText(input.description, 1500, "description");
  const version = requiredText(input.appVersion, 32, "app version");
  const build = requiredText(input.appBuild, 32, "app build");
  const post = input.postId ?? null;
  if (post !== null && !isPublicKey(post)) throw new ModerationError(400, "Invalid post reference.");
  const reporter = context.get("publicKey");
  const db = context.get("db");
  await db.prepare(`INSERT INTO bug_reports (id, reporter_pubkey, description, app_version, app_build, post_id, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO NOTHING`)
    .bind(id, reporter, description, version, build, post, context.get("now")).run();
  const saved = await db.prepare("SELECT * FROM bug_reports WHERE id=? AND reporter_pubkey=?")
    .bind(id, reporter).first<BugReport>();
  if (!saved || saved.description !== description || saved.app_version !== version
    || saved.app_build !== build || saved.post_id !== post) {
    throw new ModerationError(409, "This report ID is already in use.");
  }
  return context.json({ id });
});

bugReportsAPI.use("/admin/bug-reports/*", async (context, next) => {
  if (context.get("role") !== "owner") {
    throw new ModerationError(403, "Only the principal account can manage bug reports.");
  }
  await next();
});

bugReportsAPI.get("/admin/bug-reports", async context => {
  const status = context.req.query("status") ?? "open";
  const before = Number(context.req.query("before") ?? Number.MAX_SAFE_INTEGER);
  if (!["open", "resolved"].includes(status) || !Number.isSafeInteger(before) || before < 1) {
    throw new ModerationError(400, "Invalid bug report filter.");
  }
  const predicate = status === "open" ? "resolved_at IS NULL" : "resolved_at IS NOT NULL";
  const { results } = await context.get("db").prepare(`SELECT rowid AS cursor, id, description, app_version,
    app_build, created_at FROM bug_reports WHERE rowid < ? AND ${predicate} ORDER BY rowid DESC LIMIT 51`)
    .bind(before).all<Pick<BugReport, "id" | "description" | "app_version" | "app_build" | "created_at"> & { cursor: number }>();
  return context.json({ reports: results.slice(0, 50), nextCursor: results.length > 50 ? results[49].cursor : null });
});

bugReportsAPI.get("/admin/bug-reports/:id", async context => {
  return context.json(await findReport(context, context.req.param("id")));
});

bugReportsAPI.post("/admin/bug-reports/:id/resolve", async context => {
  const report = await findReport(context, context.req.param("id"));
  const input = context.get("input");
  const note = optionalText(input.note, 1000, "resolution note");
  const build = optionalText(input.build, 32, "resolved build");
  const notification = optionalText(input.notification, 1500, "notification");
  if (notification !== null && report.reporter_pubkey === context.get("publicKey")) {
    throw new ModerationError(400, "You cannot notify yourself about this report.");
  }
  await context.get("db").prepare(`UPDATE bug_reports SET resolved_at=?, resolution_note=?, resolved_build=?, notification_content=?
    WHERE id=? AND resolved_at IS NULL`).bind(context.get("now"), note, build, notification, report.id).run();

  const saved = await findReport(context, report.id);
  if (saved.resolution_note !== note || saved.resolved_build !== build || saved.notification_content !== notification) {
    throw new ModerationError(409, "This report was already resolved. Reload to see the resolution.");
  }
  return context.json(saved);
});

bugReportsAPI.post("/admin/bug-reports/:id/notification", async context => {
  const report = await findReport(context, context.req.param("id"));
  if (report.notified_at !== null) return context.json({ status: "delivered" });
  if (report.resolved_at === null || report.notification_content === null
    || report.reporter_pubkey === context.get("publicKey")) {
    throw new ModerationError(409, "This report has no pending notification.");
  }
  const envelopes = officialEnvelopes(context.get("input").events, report.reporter_pubkey, context.get("publicKey"));
  const db = context.get("db");
  await db.batch([
    ...envelopes.map(({ event, recipient }) => db.prepare(`INSERT INTO moderation_inbox
      (bug_report_id, recipient_pubkey, event_id, event_json) SELECT ?, ?, ?, ?
      WHERE EXISTS (SELECT 1 FROM bug_reports WHERE id=? AND notification_content IS NOT NULL AND notified_at IS NULL)
      ON CONFLICT(bug_report_id, recipient_pubkey) DO NOTHING`)
      .bind(report.id, recipient, event.id, JSON.stringify(event), report.id)),
    db.prepare("UPDATE bug_reports SET notified_at=? WHERE id=? AND notified_at IS NULL AND notification_content IS NOT NULL")
      .bind(context.get("now"), report.id),
  ]);
  return context.json({ status: "delivered" });
});

async function findReport(context: Context<ModerationBindings>, id: string) {
  const report = await context.get("db").prepare("SELECT * FROM bug_reports WHERE id=?")
    .bind(reportID(id)).first<BugReport>();
  if (!report) throw new ModerationError(404, "Bug report not found.");
  return report;
}

function reportID(value: unknown): string {
  if (typeof value !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(value)) {
    throw new ModerationError(400, "Invalid bug report ID.");
  }
  return value;
}

function requiredText(value: unknown, limit: number, field: string): string {
  if (typeof value !== "string" || !value.trim() || value.trim().length > limit) {
    throw new ModerationError(400, `Enter a valid ${field} (up to ${limit} characters).`);
  }
  return value.trim();
}

function optionalText(value: unknown, limit: number, field: string): string | null {
  return value == null ? null : requiredText(value, limit, field);
}
