# Moderation Service and Native Backoffice

## Ownership and Trust

The active **signing keypair**, not a container account or an imported public
identity, authenticates each operation with NIP-98. The configured owner is the
root authority. No first-login bootstrap exists. Until the owner and policy
signer are configured, the API returns 503 and the native backoffice stays hidden.

Roles are verified from D1 on each request:

| Role | Review / propose | Approve / enforce / sign official DMs | Manage moderators | Manage admins |
| --- | --- | --- | --- | --- |
| Owner | Yes | Yes | Yes | Yes |
| Admin | Yes | No | Yes | No |
| Moderator | Yes | No | No | No |

Nobody can change the owner or their own role through the API. Owner replacement
requires an intentional configuration update. Mutations reject replayed NIP-98
events and recheck live role authority inside the SQL batch; importing an npub
does not grant access. Every role change and decision records its signed request.

The policy signer is a **separate server credential**, not the owner's Nostr
private key. The app pins its public key and verifies the entire signed policy
before caching or applying it. It rejects rollback to an older policy revision.
The owner's private key must never be uploaded to Cloudflare or placed in config.

## Configuration Before Deployment

1. Obtain the official owner npub from the product owner and decode it to a
   lowercase 64-character hex public key. Do not generate a substitute owner.
2. Generate a dedicated Nostr policy signing key in a secure environment. Keep
   the private value out of shell history, source control, chat, and build logs.
3. Set `MODERATION_OWNER_PUBLIC_KEY` and `MODERATION_POLICY_PUBLIC_KEY` in
   `web/wrangler.jsonc` / the deployment environment. Set the matching private
   `MODERATION_SIGNING_KEY` as an encrypted Pages secret, not a plain variable.
   Local development uses an ignored `web/.dev.vars` file.
4. Supply the same two **public** values as Xcode build settings
   `MODERATION_OWNER_PUBLIC_KEY` and `MODERATION_POLICY_PUBLIC_KEY`. The project
   maps them to Info.plist. Neither setting is a private key.
5. Back up D1 and review/apply `web/migrations/0002_native_moderation.sql` to the
   existing `REPORTS_DB`. Then apply `0003_grouped_reports.sql` before deploying
   the grouped-report API. This adds the resolution-case reference and grouping
   indexes without recreating reports.
   Apply `0004_review_approval_and_official_inbox.sql` before deploying the
   approval/inbox API. It adds case versions and review, commit, delivery and
   encrypted-inbox tables without rewriting existing reports or decisions.
6. Build/deploy the existing Pages app and Functions together. This API is Hono
   over HTTP within the existing Cloudflare Pages Worker; no owned WebSocket
   relay or extra hosting project is required.
7. Fetch `/api/moderation/policy`, verify its signer, then sign into the native
   app with the owner's private key and open Settings > Moderation. Grant roles
   to the public keys of other moderators as needed.

The production project is Cloudflare Pages `a`, connected to GitHub `dfralan/a`,
branch `main`, root directory `web`. Its build command is `npm run build`;
Pages bundles the HTTP Functions alongside the site. `web/wrangler.jsonc` is
the checked-in source of public configuration and D1 bindings. Pages secrets
are configured separately using `wrangler pages secret`; the Workers-only
`secrets.required` configuration is not supported by Pages.

On 2026-10-19 the product owner supplied the official owner identity:
`npub143z29wkju5cg5x8ns9c05hsdnfrqffddrcm3snqzsnjwdn50ph6sng5eyt`.
The matching owner hex and service policy public key are checked into Wrangler
and the iOS build settings. No owner private key is held by the service.

## Content Warnings

The composer uses typed presets for NIP-36's optional free-text warning reason.
These are app choices, not a standardized Nostr category vocabulary. No custom
tags or separate labeling events are emitted. Declared nudity/explicit sexual
content and graphic violence cannot be posted; validation precedes uploads.
This is self-label validation, not automatic text or media classification.

Settings hides general warnings by default. Disabling that preference permits
only recognized general warnings (spoilers, strong language, non-graphic
violence, distressing themes). NSFW hashtags, empty or unknown warnings, and
prohibited warnings remain unavailable. Rendering, mentioned-note previews,
media loading, and feed prefetch use the same policy. Cached summaries preserve
the most restrictive warning when an event has more than one warning tag.
The preference is device-wide, like the existing attachment-loading setting;
personal blocks remain scoped to the active keypair.

## Reports, Evidence and Review

The existing public report actions sign a NIP-56 event once and send that same
event to selected Nostr relays and, when configured, the owned safety API.
Operator delivery is acknowledged separately; a relay accepting a report is not
treated as proof that our safety team received it.

`Report to a` submits the signed event privately to the operator. It does not
publish to relays. When available, it includes the original signed event and up
to eight relay hints. The server verifies evidence signatures, target IDs and
authors. Hints are not claims that all relays confirmed the event; the service
does not fetch arbitrary reporter URLs. Missing historical evidence remains
missing rather than fabricating a signed event. Email safety support remains
available for read-only identities or outages. The older unsigned website API
remains compatible and feeds the same review queue.

Reports are allegations, not authorization to ban another identity. Personal
hide/block is immediate. A moderator records a reason and proposes a platform
restriction, lift, or dismissal; only the principal owner approves and applies
the decision. Event reports restrict that event;
profile reports restrict that public key. A restriction cannot be dismissed as
if it never existed: explicitly lift it. Restrictions affect this app's display,
not the availability of copies on independent Nostr relays. Account restrictions
also prevent that signer from posting, replying, reposting, reacting, updating
their profile/follows, or sending DMs through this app, including retries and
shared posts. Reports, mute lists, support and appeals remain available.

For an event case, recover and attach matching signed evidence before selecting
"Also restrict the author". The API verifies the event ID, signature and author;
a reporter's claimed author alone cannot trigger this combined sanction. Both
decisions are committed atomically. "Lift Case Restrictions" lifts only active
decisions belonging to that case, not a later sanction issued in another case.
"Recover Signed Evidence" first checks the original signed event in the local
event store, then checks configured relays. External lookups require the current
account's relay-read authorization. A decision on the reported post alone does
not require signed evidence. Attaching evidence changes the case version. A
proposal with an older version must be returned for review before approval.

Native review lists pending reports, older pages, attached evidence, relay
hints, related-report counts, appeals and decision history. Only the reported
author can appeal a currently active restriction. Repeated open appeals for the
same case are deduplicated. Moderator resolution marks open appeals upheld or
lifted. Account-level and event-level targets are explicit; no report-count-based
permanent autoban or unreviewed trust exemption is implemented.

The native pending queue groups equivalent reports by target type, target ID
and NIP-56 reason. It displays one oldest pending representative and a report
count; the first report's deadline is never reset by duplicates. The All tab
retains individual reports. Grouping is opt-in on the HTTP API (`grouped=1`),
so older clients retain individual pagination.

Deciding an open/reviewing representative closes all currently pending reports
for exactly that target and reason in the same transaction. Originals, context,
signed evidence and reporter identities remain stored; `resolved_by_report_id`
links the closed reports to the signed decision's case. Opening a closed sibling
shows the linked history and a native link to the group decision. Lifting that
case updates its closed siblings but never silently closes reports received
after its original resolution. Different reasons and targets remain separate,
and report volume does not itself impose a sanction.

For the selected signing identity, the app checks private restriction status on
launch/foreground and every five minutes while active. An in-app notice shows
the moderator's reason and distinguishes a restricted post from an account
restriction. Appeal opens the existing native form directly; an already-open
appeal links to its status instead. Dismissed notices stay acknowledged per
keypair, while new/revised decisions notify again. Dismissal does not lift the
restriction or remove the entry from Settings > Safety & Appeals. This is not
an email, Nostr DM, or OS push notification, and does not run in the background.
Late/cancelled responses cannot populate another selected identity's status.

## Principal Approval and Official Messages

Admins and moderators use Submit Review, not the enforcement endpoint. A review
stores its author, exact action/scope/reason, signed NIP-98 request and case
version. It does not impose restrictions or reset the original 24-hour deadline.
The Approval tab lists pending reviews. The principal can approve the exact
proposal or return it with a reason recorded in the case history. Evidence
changes invalidate an earlier proposal; revoked reviewers cannot be approved.
The transaction rechecks the version and reviewer access, not just the UI.
The principal can resolve a case it reviewed itself without an intermediate
proposal. Existing non-owner clients cannot bypass approval by calling the old
decision endpoint.

Approval atomically saves an idempotent decision receipt, sanctions, policy
revision, audit, grouped-case resolution and notification tasks. Reporter
notifications are deduplicated by public key across the resolved group. Authors
receive restriction/lift notices without the reporter's identity. Anonymous web
reporters have no public key and cannot receive a DM. The principal is not sent
a DM to itself. The native approval form previews the outgoing message text.

After approval, the owner's device signs and encrypts the notices using the
existing NIP-17/NIP-44/NIP-59 implementation. Only that keypair can author the
official channel; roles do not delegate its cryptographic identity. Both
recipient and sender copies are uploaded using NIP-98 to an owner-only endpoint
and committed together. The server validates outer signatures and recipients;
the receiving client also verifies the inner seal/rumor author is the configured
principal. No principal private key is uploaded or installed in Cloudflare.

Delivery failures do not undo the decision. Durable tasks remain in Moderation
> Official Messages, showing the recipient and exact text with Sign & Send.
Retries cannot apply the sanction again or add duplicate inbox copies. Signing
occurs only following the principal's approval/send action, not unattended by
the backend. Approval sends at most 500 pending notices per pass; any remainder
stays available in Official Messages.

The owned HTTP inbox is an **app-specific transport for encrypted Nostr
envelopes**, not a NIP-01 relay and not a `kind:10050` advertised inbox. It needs
no WebSockets or Durable Objects. Other Nostr clients do not discover it.
Authenticated clients receive only envelopes addressed to their own signing
keypair. The app polls on foreground/identity activation and every five minutes
while active, independently of user-selected WebSocket relays. Polling stops
when inactive. Insertion sequence, not randomized gift-wrap timestamps, drives
pagination. Existing chat rendering and rumor/wrap deduplication are reused.
The per-keypair, per-endpoint cursor and messages commit together in SwiftData;
failed local persistence never advances the cursor. A pass loads at most 200
envelopes; the next pass resumes from the durable cursor. No background polling,
OS push or email delivery is provided by this feature.

The service retains case-derived notification text and delivery records as
well as encrypted envelopes. This is not a claim that the operator cannot read
its own notices. The report retention target is not an implemented automatic
cleanup for the new delivery tables; define linked retention/deletion before
promising a fixed lifetime for official chat history.

## Technical Bug Reports

Signed-in accounts that can sign may submit a technical report from
**Settings > Support** or a post's overflow menu. The form sends the description,
app version and build, and an optional public event ID. It sends no diagnostics,
device identifier, relay hints, or copies of the post. The service attaches the
public key from the signed request. The application owner can read the report.

The existing Pages service handles `POST /api/moderation/bug-reports` and the
owner-only routes under `/api/moderation/admin/bug-reports`. The submission ID
makes a retry with the same payload safe. **Moderation > Bug Reports** has Open
and Resolved lists. Closing a report can record the fix build and a note. It
does not create enforcement records or change the moderation policy revision.

The principal can preview and edit an optional reply when resolving a report.
Resolution records the pending reply before the app attempts delivery. If either
the signing or upload fails, the case stays resolved and the reply can be retried
from its detail. As with other official notices, the principal's device signs
and seals the envelopes locally. Both inbox copies and the receipt commit
together. A reporter who is also the principal does not receive a self-notice.

Apply `web/migrations/0007_bug_reports.sql` to `REPORTS_DB` before deploying
this API, then release the app with the new UI. The migration preserves existing
official envelopes and their sequence. Both sources use the same recipient
cursor, so the app does not need another inbox or polling loop.

## Distribution and Caching

`GET /api/moderation/policy` returns signed NIP-78 application data (kind 30078,
`d=a-social-media-moderation`) with schema version, monotonically increasing
revision, blocked public keys and hidden event IDs. Ban/unban updates the policy
and audit atomically with the case decision. Decisions cannot be enforced until
the service has a matching configured policy signer.

The app restores a verified cached policy on launch and refreshes it at most
every five minutes while foregrounded. Network failure retains the last valid
policy. Changing keypairs does not change global restrictions. Local personal
blocks remain separately scoped and synchronizable through NIP-51; neither a
local unblock nor clearing local identity data removes platform restrictions.
The first release caps the policy at 10,000 entries and fails explicitly above
that size rather than silently truncating it. Pagination is needed before that
scale is reached.

## Operational Release Gate

This infrastructure does not itself satisfy the human response requirement.
For launch, the product owner selected **manual review twice every day**,
including weekends and holidays. Keep checks no more than 12 hours apart and
assign a backup when unavailable. Each check must cover reports, appeals and
the support mailbox; investigate and act **within 24 hours of receipt**. Handle
urgent safety issues immediately, rather than waiting for the next round.
The open queue is oldest-first, with pending/overdue counts and the earliest
deadline. No email alert, push notification, automated review or timed ban is
configured. A 24-hour deadline is not a grace period in which to ignore reports,
and an appeal does not replace investigation of the original report.

Before resubmitting to Apple, exercise on a staging deployment:

- Signed/public and private reports, guest web reports, failure and retry.
- Owner adds admin; admin adds/removes moderator; forbidden escalations fail.
- Moderator proposes; principal approves/returns, signs and applies event/account restrictions; another
  device receives the signed update; unaffected content remains visible.
- Restricted author sees the reason, appeals, and receives an upheld/lifted
  outcome; another identity cannot appeal on their behalf.
- Revoked moderator immediately loses API access, including existing screens.
- Switch keypairs while requests and sheets are open; private review state clears.
- Disconnect after approval, retry official delivery and verify one message per
  recipient plus the principal's sender copy. Reopen on both identities and
  verify cached messages, cursor isolation and no duplicate sanction.
- Confirm pending approvals still meet the original 24-hour deadline. A second
  review stage does not extend the human operating commitment.
- All forms support cancel, outside dismissal when idle, submission failures,
  navigation forward/back, Dynamic Type, light/dark and compact/regular layouts.

Resolved reports carry a 90-day retention target (`delete_after`). No scheduled
deletion job is deployed by this change: active decisions and appeals reference
their evidence and must not be orphaned by a naive delete query. Set up and test
a retention workflow before promising automatic deletion. Audit and active-case
retention, support ownership, evidence handling and the actual review rota must
be operational, not merely described in App Review notes.

## Validation

From `web`: `npm test`, `npm run functions:check`, `npm run functions:build`,
and `npm run build`. Backend tests exercise production migration SQL on SQLite,
signature validation, least privilege, role revocation, replay, evidence,
signed policy, appeals and unban. iOS `ContentSafetyTests` cover pinned policy
verification, global/personal scope separation and unique authentication nonces.
