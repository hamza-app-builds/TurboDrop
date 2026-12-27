# TurboDrop Universal Bridge — iPhone / Android / Desktop

## Goal

Provide one bidirectional sharing experience across iPhone, iPad, Android, Windows, macOS, Linux, and browser clients. Do not claim AirDrop interoperability or imitate Apple's private on-the-wire protocol.

## Current transfer-engine work on this branch

The current hardening branch raises the actual transfer budgets to:
- Hyper-Turbo: up to 24 simultaneous HTTP chunk/range requests.
- Turbo Standard: up to 16 simultaneous requests.
- Eco: 2 simultaneous requests.
- The sender negotiates against the peer's advertised maximum and never exceeds 32 lanes.

These are concurrent requests, not a claim that the Wi-Fi radio creates 24 physical channels. More lanes are used only when both peers advertise support; real throughput still depends on Wi-Fi hardware, router, thermal state, storage speed, and the peer.

Reliability behavior being implemented:
- Outgoing uploads use stable transfer IDs and ask the receiver for durable chunk CRCs before sending. Matching chunks are skipped on retry.
- Incoming upload chunks are staged separately, retained for up to 24 hours, and committed only after total size, full-file CRC32, and ZIP/APK structural checks pass.
- Completion receipts make commit retries idempotent if the network drops after the receiver saved the file but before the sender received the success response.
- Pull downloads use parallel HTTP Range requests, per-chunk files, ETag checks, CRC32 verification, and a persistent manifest. A fresh manager instance can resume verified chunks without starting over.
- The iPhone Safari Web Drop upload path now sends up to 24 chunks concurrently, retries failed chunks, reuses its session upload ID, and checks the complete file checksum before commit.

Important limitations:
- CRC32 detects accidental corruption; it is not a cryptographic authenticity proof. A future authenticated encrypted transport and cryptographic file digest are still required for hostile-network threat models.
- The no-install iPhone Safari download link remains a browser-managed single-stream download. Durable multi-lane downloads to iPhone storage require the native iOS app path and its Files integration.
- No 24-lane throughput claim is considered device-certified until physical iPhone/Android/router tests measure it.

## iOS constraints and supported integration

- Use Apple's Network framework for browsing, listening, and connections. Advertise a narrow Bonjour service such as `_turbodrop._tcp`; include `NSLocalNetworkUsageDescription` and the exact `NSBonjourServices` entries.
- Do not build new functionality on Multipeer Connectivity: Apple marks it deprecated and directs developers to Network framework.
- Evaluate DeviceDiscoveryUI / Wi-Fi Aware as an optional Apple-to-Apple fast path only when the OS, hardware, entitlements, and app deployment target support it. It is not the cross-platform baseline.
- Add a native iOS Share Extension so users can send photos, videos, files, URLs, and text from the iOS share sheet into TurboDrop.
- Add a native document-provider / Files workflow for exporting received files to user-selected folders. Use Photos framework APIs for user-approved photo-library import/export; preserve original bytes and metadata unless the user requests conversion.
- Keep all transfers foreground-visible and user initiated where iOS background execution limits apply. Use background URLSession only for supported transfer cases; do not promise unrestricted background LAN service.

## Universal connection strategy

1. **Same Wi-Fi:** Bonjour discovery + Network.framework TCP/TLS transport. Support IPv4/IPv6 and reconnect after network changes.
2. **No shared Wi-Fi:** show a QR pairing flow and a guided hotspot fallback. The app must not silently toggle system Wi-Fi or create a hotspot where the OS disallows it.
3. **No app on the other device:** use the built-in Web Drop page, with a short-lived session and browser upload/download.
4. **iPhone share sheet:** Share Extension hands selected items to the app's transfer queue via an App Group container.
5. **Cross-network remote mode:** separate opt-in feature; clearly label cellular data and relay usage before transfer.

## Pairing and security protocol

### Implemented now
- The LAN `/info` discovery response no longer includes the active session token.
- Passive LAN discovery returns device metadata only.
- Sending and pulling require a session token supplied through an explicit QR pairing path.
- A peer discovered without a QR token is shown as requiring secure pairing, and send attempts are rejected with a clear instruction.

### Still required for the full target design
- Replace the reusable session-scoped QR token with a short-lived, one-time pairing challenge carrying an ephemeral public key, protocol version, endpoint hint, nonce, and expiry.
- Show matching authentication strings and require explicit receiver approval before accepting any file.
- Establish an authenticated encrypted channel (TLS 1.3 or an equivalent reviewed protocol); bind every transfer to the approved peer key.
- Add replay protection, rate limits, per-device trust records, and revocation.
- Do not expose the LAN listener on all interfaces unless the user has enabled Receive mode. Bind only while the receive session is active; stop on timeout or app shutdown.
- Never auto-open received files. Scan/validate type and size, write to unique staging paths, verify SHA-256, then atomically move to a collision-safe destination.
- Treat contacts, clipboard, photos, and vault content as separate explicit consent scopes. No silent address-book or clipboard harvesting.

## Transfer contract

- Negotiate capabilities before sending: file types, max size, chunk size, resume support, destination permissions, and optional metadata preservation.
- Stream bounded chunks to disk; do not buffer whole files in memory.
- Persist a resumable manifest with transfer ID, file hash, chunk hashes, committed byte ranges, and version. Authenticate the manifest and reject stale/replayed commits.
- Use adaptive concurrency based on measured throughput, device temperature, battery, and memory. Never advertise a fixed number of physical channels unless measured.
- Preserve originals by default. Any HEIC/JPEG/video transcoding must be an explicit copy operation with a preview and clear quality estimate.
- Report per-file success/failure and verify end-to-end hashes on both sides.

## Proposed delivery phases

### Phase A — security and reliability (required before release)
- Replace discovery token leakage with the pairing protocol above.
- Add approval UI, one-time sessions, timeout, revocation, TLS peer authentication, and rate limiting.
- Finish vault key migration design with backup/rollback and format versioning before changing existing ciphertext.
- Move platform secrets to OS secure storage (Android Keystore / iOS Keychain) and version the KDF/encryption envelope.
- Replace broad Android storage access with SAF/MediaStore and feature-specific permissions where possible.
- Add security tests for replay, token leakage, unapproved receive, path traversal, oversized files, interrupted transfer, duplicate names, and hash mismatch.

### Phase B — iPhone interoperability
- Implement a Swift platform module for Network.framework discovery and encrypted transfer.
- Implement Share Extension for outbound sharing from any app.
- Implement Files/document picker and Photos import/export for inbound sharing.
- Add browser Web Drop as the no-install fallback.
- Add native capability negotiation and iOS-specific permission/error guidance.
- Add real-device test matrix for current and previous supported iOS versions, iPhone/iPad, Android OEMs, and common router configurations.

### Phase C — differentiating features
- Transfer Passport: portable, user-controlled device identity and trust list with QR re-pairing; no cloud account required.
- Smart Privacy Preview: show EXIF, location, faces, document metadata, and hidden fields before sharing; redact only a copy.
- Time Capsule Send: encrypted package with recipient, expiry, open-count, and revocation where the receiver is online; clearly explain that a recipient can still copy content after opening.
- Multi-destination Relay: send once to several approved devices, with per-device progress and resumable independent streams.
- Transfer Health Score: measured throughput, integrity verification, and transparent explanation of bottlenecks; never fabricate channel counts or speed claims.
- Offline Handoff Queue: prepare a transfer offline and automatically offer it when the approved peer is seen again; require confirmation before sending.
- Smart Duplicate & Version Resolver: compare hashes and metadata, then let the user skip, keep both, or replace; never silently overwrite.
- Privacy-preserving device discovery: rotating pseudonymous identifiers and local-only presence, with hidden mode and one-tap pause.

## Release gates

- No release based solely on simulator success. Require physical iPhone and Android tests.
- Require CI success for analysis, unit/integration tests, Android signed APK verification, and desktop/web builds.
- Publish a feature matrix that distinguishes implemented, platform-limited, experimental, and planned functionality.
- Do not claim "full phone clone", unrestricted background transfer, AirDrop compatibility, secure erase on flash, or AI inference until each is implemented and independently tested.
