# Signing authorization

`KeyManager` owns both selected-key capability and authorization for user-facing
signing actions. Views must not implement their own biometric policy or read a
private key and sign before consulting this owner.

## Identity capability

- A selected `npub` is read-only. It can browse and share its profile, but UI
  that requires ownership, such as Edit Profile, is unavailable.
- A selected `nsec` is a full keypair. Its derived public key is the durable
  account identifier used for preferences.
- Private-key material remains in Keychain. Action policy stores only booleans
  under the public key in UserDefaults.
- A key is listed only after Keychain accepted both its item and the stored-key
  index. When Keychain refuses a write, `saveKey` and `deleteKey` return false
  and leave the list unchanged, so a key never exists only in memory.
  `deleteAllKeys` keeps listed every key Keychain refused to delete, and
  changes nothing if the index cannot follow. Relay configuration and saved
  Crew circles are removed only for accounts whose keys are gone. Every
  build, Mac Catalyst included, must carry the app's own
  `keychain-access-groups` entitlement (`a/a.entitlements`); without it the
  data protection keychain refuses every write.
- Copying or revealing a private key is always protected by device-owner
  authentication and is not configurable as a routine signing action.

## Action registry

`SigningAction` is the single registry displayed in Settings > Advanced and
consumed at signing call sites:

- Like
- Repost
- New Post
- Delete Post (including a repost)
- Reply
- Open Messages
- New Message
- Follow or Unfollow
- Edit Profile
- Poll Vote
- Public Report
- Block or Unblock
- Relay Changes
- Moderation

New user-facing signing behavior must add one typed action here or deliberately
reuse an existing action whose label and security meaning match.

## Per-account policy

- Each action has an explicit default. Existing behavior is preserved by
  defaulting routine action authentication to off.
- A full-keypair owner can enable authentication independently for each action.
- Preferences are keyed by the selected public key, so switching accounts
  switches policy without copying it to another identity.
- Read-only identities never expose these toggles.
- Settings > Advanced is itself protected by device-owner authentication. It is
  available to every selected account: a keypair sees the signing actions and
  relay read privacy, a read-only account sees relay read privacy only.

`Moderation` covers every request to the moderation service that the person
starts with this account: an appeal, and the staff tools that publish, review,
decide, recover signed evidence, return a review, send official notifications or change roles. A report
filed from the moderation form uses `Public Report`. Submitting a technical
report uses `Report a Bug`. Resolving one or sending its official reply uses
`Moderation`. Requests the app makes on
its own, such as reading the session, account status or a moderation queue,
are reads and never prompt.

## Authorization flow

1. If no private key is selected, the existing `requestSigningKey` flow handles
   read-only messaging or key setup.
2. Immediately before creating a signature, the caller awaits
   `KeyManager.authorizedPrivateKey(for:)`.
3. If policy is off, the selected private key is returned without prompting.
4. If policy is on, LocalAuthentication must succeed.
5. After the await, KeyManager verifies that both the public and private key are
   still the ones that began authorization. A key switch invalidates the result.
6. Cancellation or unavailable device authentication creates no event and no
   optimistic mutation.

Do not authenticate when merely rendering a button or opening a read-only
screen. Authenticate at the action boundary so every route to the signature is
covered.

`Relay Changes` deliberately protects the Relay Manager editor as well as its
publication boundary because changing the local relay configuration takes
effect immediately. A successful entry authentication creates only a transient
grant for the selected public key. Relay detail screens and the eventual list
publication reuse that grant instead of prompting twice. Changing accounts or
backgrounding the app invalidates it.
The relay health notice uses the same action when it replaces a write relay.

`Open Messages` protects the inbox, the recipient picker and chats entered
directly from profiles. Unlocking grants access only to that messaging visit
in the current navigation stack and for the selected account. Opening a chat
from the unlocked inbox shares the grant. Leaving the messaging routes,
changing accounts or backgrounding the app requires a new unlock. Opening
these screens uses device-owner authentication without creating a Nostr event.
`New Message` controls authentication when sending and is independent.

## External relay read privacy

`Ask Before Contacting External Relays` is stored per public key beside the signing policies,
but it is not a signing action and never reads the private key. A read-only
account configures it too, since reading also reveals the device's IP address. It protects a
network privacy boundary: a relay outside the selected account's configured
set can observe the device IP address and the referenced event being requested.

When enabled, exact event lookups may use the on-device cache and configured
relays normally. When another source is needed, the card or thread shows
`Authenticate and Load` before contacting any external source, including
Primal's public cache, relay hints and the author's NIP-65 write relays. One
successful device-owner authentication approves all of those sources for that
visible lookup. When disabled, all of those sources can be tried automatically.

Every lookup that can reach an external relay takes `allowsExternalRelayReads`
explicitly; none defaults to allowing it, so a new call site has to decide.
The protection covers event references (cards, quotes, polls and threads,
including a report's evidence) and profiles:

- Opening a profile reads its posts and details from the cache and configured
  relays. When the profile publishes write relays outside that set, the
  profile shows the same `External Relay` card; one authentication covers that
  profile screen for the selected account: its latest and older posts and its
  details from those relays. It never carries over to another profile or
  account.
- Missing names and pictures in feeds, threads and lists are asked on the
  shared profile relays (configured and indexer relays) only. A key they do not
  answer is asked on its own write relays only when the setting is off, or on
  a thread or profile screen that was approved. A key first asked without its
  own relays is due again as soon as a request may reach them.
- A stored account's own profile is always read from its own relays: they are
  the account's, not someone else's.

The indexer relays used to discover NIP-65 relay lists and profiles are shared
discovery infrastructure, as for event lookups, and are not gated.

Chats also use shared discovery to find the peer's published NIP-17 inbox
relays. With protection enabled, automatic chat recovery reads only on those
that are already configured for the selected key. With it disabled, it can
read on the rest of the peer's advertised inbox relays as well.

[Circle of Trust and Crew feed reads](feed-relays.md#circle-of-trust-and-relay-privacy)
run automatically with either setting. This includes relay discovery, fetching
follow lists for the ranking and fetching Crew posts. Event references inside
those posts still follow the active account’s authentication preference.

## Regression contract

- Policy for one action does not affect another action.
- Policy for one public key does not affect another keypair.
- A read-only account cannot reach Edit Profile or action-authentication
  settings, and can configure External Relay Reads.
- With External Relay Reads protection enabled, a profile page never routes to
  the author's write relays until approved; Crew routing is unaffected.
- With relay-read protection enabled, a public cache outside the configured
  relay list requires approval even for a reference with no relay hints.
  Explicitly configuring that exact cache URL lets it behave like any other
  configured relay. Canceling authentication keeps all outside sources gated.
- Canceling Relay Changes authentication in the welcome relay step leaves the
  relay configuration unchanged.
- An identity switch while authentication is pending cannot authorize the new
  identity.
