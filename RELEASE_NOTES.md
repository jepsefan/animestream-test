# v1.4.9-beta34.93+146

- SIMKL V2: securely store refresh tokens and expiry and automatically renew access tokens. Existing V2 users need to sign in again once.
- Extensions: honor explicit HLS quality hints for opaque playlist URLs and apply the existing HLS buffering profile, including AnimePahe. Preserve direct-file and DASH detection.
- Add safe format/header-presence diagnostics and HLS regression tests. Cloudflare verification remains unchanged.

Based on +145. Build and device validation pending. Complete history: [CHANGELOG.md](CHANGELOG.md).
