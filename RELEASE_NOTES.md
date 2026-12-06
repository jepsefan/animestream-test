# v1.4.9-beta34.91+144

- SIMKL V2: persist refresh tokens and expiry and automatically refresh access tokens before expiration. Existing V2 users need to sign in again once.
- Extensions: honor explicit HLS quality hints for opaque playlist URLs and apply the existing HLS buffering profile, including AnimePahe. Preserve direct-file and DASH detection.
- Add safe format/header-presence diagnostics and HLS detection regression tests. Cloudflare verification remains unchanged.

Build and device validation pending. Complete history: [CHANGELOG.md](CHANGELOG.md).
