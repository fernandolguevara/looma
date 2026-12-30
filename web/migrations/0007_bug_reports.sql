CREATE TABLE bug_reports (
  id TEXT PRIMARY KEY,
  reporter_pubkey TEXT NOT NULL CHECK (length(reporter_pubkey) = 64),
  description TEXT NOT NULL CHECK (length(description) BETWEEN 1 AND 1500),
  app_version TEXT NOT NULL CHECK (length(app_version) BETWEEN 1 AND 32),
  app_build TEXT NOT NULL CHECK (length(app_build) BETWEEN 1 AND 32),
  post_id TEXT CHECK (length(post_id) = 64),
  created_at INTEGER NOT NULL,
  resolved_at INTEGER,
  resolution_note TEXT CHECK (length(resolution_note) BETWEEN 1 AND 1000),
  resolved_build TEXT CHECK (length(resolved_build) BETWEEN 1 AND 32),
  notification_content TEXT CHECK (length(notification_content) BETWEEN 1 AND 1500),
  notified_at INTEGER
) STRICT;

-- Both kinds of official messages share the recipient cursor. Preserve the
-- existing envelope IDs, sequences and high-water mark during the migration.
ALTER TABLE moderation_inbox RENAME TO previous_moderation_inbox;

CREATE TABLE moderation_inbox (
  sequence INTEGER PRIMARY KEY AUTOINCREMENT,
  notification_id TEXT REFERENCES moderation_notifications(id),
  bug_report_id TEXT REFERENCES bug_reports(id) ON DELETE CASCADE,
  recipient_pubkey TEXT NOT NULL,
  event_id TEXT NOT NULL UNIQUE,
  event_json TEXT NOT NULL,
  CHECK ((notification_id IS NULL) <> (bug_report_id IS NULL)),
  UNIQUE(notification_id, recipient_pubkey),
  UNIQUE(bug_report_id, recipient_pubkey)
) STRICT;

INSERT INTO moderation_inbox (sequence, notification_id, recipient_pubkey, event_id, event_json)
SELECT sequence, notification_id, recipient_pubkey, event_id, event_json FROM previous_moderation_inbox;

UPDATE sqlite_sequence SET seq = max(seq, coalesce(
  (SELECT seq FROM sqlite_sequence WHERE name = 'previous_moderation_inbox'), 0
)) WHERE name = 'moderation_inbox';

INSERT INTO sqlite_sequence (name, seq)
SELECT 'moderation_inbox', seq FROM sqlite_sequence WHERE name = 'previous_moderation_inbox'
  AND NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'moderation_inbox');

DROP TABLE previous_moderation_inbox;
CREATE INDEX moderation_inbox_recipient ON moderation_inbox(recipient_pubkey, sequence);
