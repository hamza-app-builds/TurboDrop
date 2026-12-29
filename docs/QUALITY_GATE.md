# TurboDrop 3.1.3 — Release Quality Gate
Branch: `codex/turbodrop-v3.1.3-comprehensive-hardening`
Baseline: `be203855c3125bd777d4b00a573bdeeca686459a`

## Non-negotiable release conditions
- [ ] No open Critical defects.
- [ ] No open High security/privacy defects.
- [ ] Every defect in `docs/DEFECT_REGISTER.md` has a stable ID and root-cause disposition.
- [ ] GitHub branch protection/ruleset enforces required CI checks and review before merge (currently observed disabled on the hardening branch).
- [ ] Every fixed defect has a regression test and linked fix commit.
- [ ] Flutter analyze and full automated test suite pass.
- [ ] Android Lite and Ultra universal + arm64 APKs build.
- [ ] APK signer certificate SHA-256 matches the pinned approved signing identity and prior approved build.
- [ ] APK checksums are recorded and install/upgrade tests pass.
- [ ] Android physical-device transfer tests pass: foreground/background, screen off, app swipe-away, Wi-Fi/cellular, disconnect/resume, large files, storage full and battery saver.
- [ ] Two-device integrity, duplicate names, retry, parallel chunk and receipt consistency tests pass.
- [ ] Security tests pass: E2E encryption, authentication, replay, token expiry, wrong peer, archive traversal and Vault lockout.
- [ ] QoS tests measure concurrent internet traffic impact and verify backoff.
- [ ] Face feature is either fully validated with a licensed local model or clearly disabled/not advertised.
- [ ] Reader, OCR, archive and migration capabilities are accurately labelled by platform/format.
- [ ] iOS/iPhone behavior is physically validated or explicitly marked unsupported/limited.
- [ ] No public release, merge, or publishing step occurs without owner approval.

## Android permission audit note (2026-12-28)
The TD-005 audit found active native call paths for the remaining high-impact manifest permissions: read-only contact export (`READ_CONTACTS`), full-device file browsing (`MANAGE_EXTERNAL_STORAGE`), and explicit APK installation (`REQUEST_INSTALL_PACKAGES`). Installed-app enumeration no longer declares `QUERY_ALL_PACKAGES`; it uses launcher-visibility `<queries>` instead. Every declared permission is bound to a named feature in `test/android_manifest_permission_test.dart`, and adding/removing one without updating that audit map fails CI. Do not remove these declarations without replacing the corresponding user-facing feature with a scoped platform API. This audit is not proof of least privilege or store-policy compliance; just-in-time consent, denial/revocation behavior, merged-manifest inspection, and Android device/API-level tests are still required.

## Latest transport and QR security audit (2026-12-28)
- TD-002: cleartext HTTP is used throughout the LAN transfer API and Safari bridge, not just on the QR landing page. Removing `usesCleartextTraffic` before replacing those flows would break connectivity; retaining the global flag leaves a broad cleartext allowance. A scoped exception has not been proven because the listener can fall back to `anyIPv4`.
- TD-003: the Safari QR embeds the active session token in `/ios?token=...`; the custom pairing QR also serializes `tok`. These credentials are reusable until session rotation; no one-time QR redemption/expiry exchange was found. API query tokens are rejected except for `/ios`, which is a useful mitigation but not a complete solution.
- TD-008: `OPTIONS` short-circuits with an empty 204 before protected handlers; discovery routes are unauthenticated and expose limited device metadata. Download tickets expire after 60 seconds and are consumed on GET; HEAD checks but does not consume. Concurrent redemption, HEAD-then-GET, expiry and failed-stream edge cases still need tests. CORS restrictions alone do not establish CSRF safety.
- No E2E/TLS replacement was implemented in this audit. Keep these defects open until a compatible end-to-end transport migration and adversarial tests are completed.

## APK signer integrity implementation (2026-12-28)
Android CI now derives the expected SHA-256 certificate fingerprint from the decoded official release keystore and alias, compares it against the signer reported for each generated APK, fails on missing/multiple/mismatched signer certificates, and uploads the signer fingerprint plus APK SHA-256 checksums. This proves consistency with the keystore configured in CI, not historical continuity with an independently approved prior release; that comparison remains a release gate. The new step still requires a passing run on the resulting commit.

## Foreground service lifecycle audit (2026-12-28)
`TransferForegroundService` is declared as `dataSync`, posts a persistent notification, handles Android 15+ timeout by stopping foreground state, and deliberately returns `START_NOT_STICKY` because the Dart-owned LAN listener cannot be recreated by a service-only restart. The Dart engine starts the service with the local server and stops it during engine disposal. `onTaskRemoved` currently delegates to `super` and does not persist or restore transfer state. Process death/reboot recovery and physical-device timeout/background tests remain mandatory; a foreground notification is not proof that transfers survive process death.

## Archive extraction adversarial test expansion (2026-12-28)
The archive test suite now includes absolute POSIX, drive-qualified Windows, and backslash parent-traversal paths in addition to existing parent traversal and symlink-directory cases. These tests must pass in CI. They do not replace zip-bomb, malformed/encrypted archive, duplicate entry, or low-storage failure testing; TD-021 remains partial.

## Machine-checkable gate (TD-030, 2026-12-29, pending CI)
The gate is machine-checkable in CI, not prose only:
- `test/quality_gate_contract_test.dart` (run by the workflow `verify` job) parses `docs/DEFECT_REGISTER.md` and fails if a TD ID is dropped/duplicated/invented, a defect lacks a parseable status, or an item is marked CLOSED without a closure-record row; it also fails if this document loses a non-negotiable condition, a workflow step loses its descriptive name, a platform SHA-256 checksum step disappears, publishing stops being manual-approval-only, or the PR template loses its evidence checklist.
- `test/android_manifest_permission_test.dart` binds every Android permission to a justified feature (TD-005).
- `tool/ci/verify_apk_signer.py`, covered by `test/apk_signer_verifier_test.dart`, fails the Android job on a wrong/missing/multiple APK signer and on a mismatch with the optional pinned approved fingerprint variable `TURBODROP_EXPECTED_SIGNER_SHA256` (TD-027). The pin is not set yet; setting it to the approved release fingerprint is an owner/repository-configuration action.
- Every workflow step is named and every platform artifact (Android, Windows, Linux, Web) emits SHA-256 checksums; the publish job re-verifies all seven checksummed files and uploads the checksum/signer records with the release (TD-029).
- This does not replace repository branch protection/required checks, which remain disabled and require repository administration; TD-030 therefore stays PARTIAL. A passing contract test is process evidence, not device acceptance for any defect.

## Evidence rules
1. A green CI badge proves only the jobs that actually ran.
2. A successful compile is not feature acceptance.
3. `apksigner verify` proves signature structure, not continuity with a previously trusted certificate.
4. Unit tests do not replace physical-device and network tests.
5. A documented feature contract is not proof of implementation.
6. Never close an issue based on visual presence of a button or a mocked result.
7. Repeated discoveries reuse the original defect ID; do not create duplicate issues.
8. Every final report must show OPEN / PARTIAL / CLOSED counts and list every remaining limitation.

## Latest verified CI snapshot (2026-12-28)
- Run: https://github.com/hamza-app-builds/TurboDrop/actions/runs/52201234152
- Commit: `a6a0c1e130c86e43fb5b163cd671ed27c022342c`.
- Result: completed / success. Analyze & Test, Web, Windows, Linux, and Android Lite/Ultra APK build/signature-structure verification jobs passed; publishing was skipped.
- GitHub Actions artifacts for this run were present and unexpired when inspected; artifact expiry is 2027-03-28. These are temporary run artifacts, not permanent release links.
- Branch API inspection: `protected=false`; protection enabled=false; required checks enforcement=off. TD-030 remains PARTIAL.

## Baseline CI snapshot (2026-12-28)
- Run: https://github.com/hamza-app-builds/TurboDrop/actions/runs/52188561115
- Result: completed / success.
- Jobs passed: Analyze & Test; Android APKs Lite & Ultra; Windows; Linux; Web.
- Publish Direct APK & PC Download Links: skipped (no tag release).
- Artifacts: Lite APK, Ultra All-in-One APK, Windows, Linux, Web, resolved pubspec lock.
- Artifact expiry reported by GitHub: 2027-03-27.
- This run is not proof of iOS/macOS build, device acceptance, E2E encryption, or signing-certificate continuity.

## Baseline build identity
- Version: 3.1.3+13
- Branch: `codex/turbodrop-v3.1.3-comprehensive-hardening`
- Commit: `be203855c3125bd777d4b00a573bdeeca686459a`
- APK artifacts were built and apksigner verification step passed; approved signer fingerprint comparison remains open.

## QoS telemetry honesty guard (2026-12-28)
The transfer policy now reports whether live RTT, packet-loss, thermal, and internet-contention signals were actually supplied. When absent, it explicitly says no telemetry-based backoff was applied. This prevents a policy explanation from overstating measurements; it does not close TD-010 or replace wiring real telemetry and controlled congestion benchmarks.

## Archive decompression runtime bounds (2026-12-28)
Extraction now enforces the 512 MB per-entry ceiling using bytes actually emitted by the decompressor, in addition to checking declared entry sizes and the 2 GB aggregate output cap. This closes a metadata-underreporting gap in the runtime guard, and a unit test checks the guard boundary. Keep TD-021 partial until adversarial archive fixtures and CI pass; zip-bomb, encrypted/corrupt and low-storage coverage remains required.

## Release authorization and cross-platform artifact checksums (2026-12-28)
A tag push can build artifacts but cannot publish a release. The publish job now requires a manual workflow dispatch on a tag and the explicit `publish_release=true` input. Windows, Linux, and Web artifacts also emit SHA-256 checksum files. Verify the workflow on CI before treating TD-028 or TD-029 as accepted.

## Receive authorization regression coverage (2026-12-28)
The P2P integration test now verifies that both incoming session-manifest creation and incoming chunk writes reject requests without the session bearer token. Discovery remains unauthenticated but cannot write transfer data. This does not replace persistent peer identity, per-session consent/revocation, or E2E authentication; TD-024 and TD-008 remain open/partial.

## Feature-claim corrections (2026-12-28)
The settings screen no longer claims LAN transfers are end-to-end encrypted: it states that AES-256-GCM applies to Vault data at rest and that LAN transfer E2E encryption is not yet implemented. HEIC/MOV conversion and perceptual video-shrink switches are disabled until real pipelines and tests exist. The AI engine documentation now describes deterministic heuristics rather than implying a general AI model. TD-001 and TD-018 remain open.


## Mandatory functional integration and model-evidence contract (2026-12-28)

See docs/FEATURE_ACCEPTANCE_CONTRACT.md and docs/LOCAL_MODEL_INVENTORY.md. Every user-visible feature must be connected from its actual UI entry point through production engine/native/network/persistence paths and tested end-to-end. Isolated protocol primitives, placeholders, mocks, dependency declarations, and static checks remain PARTIAL. A model may be called bundled/active only when its bytes, provenance, license, checksum, runtime inference path, labelled accuracy benchmark, and physical-device latency are evidenced. The inventory currently verifies only the Arabic Tesseract asset bytes; it does not yet certify OCR accuracy or performance. ML Kit, MobileFaceNet, EfficientNet-Lite, mini CLIP, Whisper, and Arabic embeddings are explicitly not claimed as bundled/active.