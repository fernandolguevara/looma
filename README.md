# a social media

*A place to be together without being owned.*

`a` is a native iOS social client built by
[Logic Omnipresence](https://logicomnipresence.com). It currently connects to
Nostr and is designed so additional decentralized protocols can be supported
without changing the product's core privacy and safety boundaries.

Available on the App Store for iPhone.

[![Download on the App Store](web/public/images/app-store/en.svg)](https://apps.apple.com/app/a-social-media/id6818392242)

<img src="web/public/images/a-profile.webp" alt="A profile in a social media" width="230"> <img src="docs/screenshots/global-feed.png" alt="The Global feed in a social media" width="230">

## Product model

- Your device connects directly to the independent network providers you
  choose. Logic does not proxy ordinary social traffic or operate a centralized
  social account for you.
- You can create an identity in the app, import a signing identity, or use a
  public-only identity where a feature supports read-only access.
- Signing credentials are managed locally with iOS Keychain controls. Logic
  does not receive or recover them.
- Public events can be copied and retained by providers, clients, archives, and
  recipients. Local removal and protocol-level deletion requests cannot
  guarantee deletion of every copy.
- SwiftData is a local cache and persistence sidecar. Network pages do not
  depend on cache materialization before they can render.

## Safety and privacy

`a` is intended for adults aged 18 or older.

`a` provides app-level controls for hiding content, blocking public identities,
and reporting content or identities. Private reports to Logic and interoperable
network reports are separate user choices. General content warnings are hidden
by default and can be managed in Settings. NSFW content and unrecognized
warnings remain unavailable and are not downloaded.

The public website is static by default and does not use advertising,
analytics, tracking pixels, or non-essential cookies. Independent network
providers, media hosts, verification domains, and linked websites have their
own data practices.

These pages are the canonical public documents:

- [Privacy Policy](https://a.logicomnipresence.com/privacy)
- [Terms of Use](https://a.logicomnipresence.com/terms)
- [Community Standards](https://a.logicomnipresence.com/community-standards)
- [Support](https://a.logicomnipresence.com/support)
- [Reporting](https://a.logicomnipresence.com/report)

Implementation and public claims must remain aligned. The internal baseline is
documented in
[`docs/product/security-privacy-and-ethical-principles.md`](docs/product/security-privacy-and-ethical-principles.md).

## Current capabilities

- Relay selection, direct WebSocket connections, reconnection, and paginated
  feeds.
- Global, Crew, Verse, profile, search, and threaded conversation views.
- NIP-10 replies for kind `1` targets and NIP-22 comments for other supported
  commentable targets.
- Profiles, NIP-05 verification, follows, reactions, reposts, reports, blocks,
  media controls, and link previews.
- Encrypted direct messages using NIP-17 delivery and NIP-44 v2 encryption.
- On-device identity creation, import, selection, and protected key operations.

## Repository

- `a/` contains the SwiftUI application.
- `aTests/` contains protocol, feed, safety, onboarding, search, and preview
  tests.
- `web/` contains the Astro 7 public website and legal pages.
- `docs/` contains implementation plans and internal product policies.

## Run on iOS or Mac

Requirements:

- A current stable version of Xcode.
- An iOS simulator, a configured iOS device, or a Mac running macOS 26 or later.

Clone and open the project:

```bash
git clone https://github.com/logicomnipresence/a.git
cd a
open a.xcodeproj
```

Select the `a` scheme in Xcode. For Mac, choose **My Mac (Mac Catalyst)** so the app can use UIKit. For iOS, choose an iPhone or iPad simulator or device. Press **⌘R** to run.

## Run the public website

The website uses Astro 7, TypeScript, Tailwind CSS, and a static-first
Cloudflare Pages architecture.

```bash
cd web
npm install
npm run dev
```

Validate a production build with:

```bash
npm run check
npm run build
```

## Contributing

Issues and pull requests are welcome. Keep changes scoped, preserve native
SwiftUI behavior, and include focused tests when changing protocol, security,
privacy, safety, persistence, or navigation behavior.

Never include a real private identity credential, decrypted private message,
or unnecessary personal data in an issue, test fixture, log, or report.

## License

The project's own source code is licensed under the
[Apache License, Version 2.0](LICENSE). Third-party components retain their
respective licenses and attribution requirements.

## Contact

- Website: [a.logicomnipresence.com](https://a.logicomnipresence.com)
- Support and security: [global@logicomnipresence.com](mailto:global@logicomnipresence.com)
- GitHub: [logicomnipresence/a](https://github.com/logicomnipresence/a)
