# TurboDrop 3.1.3 — Master Defect Register
Last reviewed: 2026-12-29
Branch: `codex/turbodrop-v3.1.3-comprehensive-hardening`
Baseline commit: `be203855c3125bd777d4b00a573bdeeca686459a`
Rule: No item is CLOSED because code was merely edited. CLOSED requires a linked fix commit, a regression test, passing CI evidence, and device validation where applicable.

## Device-trial fixes — 2026-12-29 (Ahmed real-device report; pending CI + two-device proof)
- QR pairing/transfer: Ahmed's trial failed at 0% with "QR ticket expired/used or device unreachable" on a 192.168.43.x hotspot. Root causes fixed: 60s ticket TTL vs 45s QR rotation and up to 45s hotspot-join consent; single-attempt redeem with no retry; ticket consumed before handshake completed (lost response killed it); QR advertising a guessed/non-listening IP (native invented 192.168.43.1); redeem outside the local-network data guard. Fix: two-phase claim/confirm redeem (claim locks ticket 120s, idempotent retry, confirm consumes, other claims rejected, legacy no-claim clients keep single-consume), 180s TTL / 90s rotation, ~35s retry with backoff and distinct error messages, QR advertises the actual server bind IP, local-network binding before redeem (fail-closed, ticket untouched if binding fails). Loopback integration test: valid QR scan → redeem → authenticated probe → confirm → 300KB file transferred byte-exact; transient failure then success on same ticket/claim; reuse after confirm rejected.
- File manager storage roots: Ahmed reported device memory and SD card not shown. Root causes fixed: no storage-volume discovery existed (single external-storage root, no named roots UI); media permission was conflated with folder-browsing access so listing silently returned empty on Android 11+ without all-files access. Fix: StorageManager volume discovery (internal "ذاكرة الجهاز" + removable "الميموري كارد" roots with free space, explicit no-card/unmounted states), separated media vs all-files permission states, permission request resolves on return from settings, cross-root selection retained. 11 new storage-volume tests pass locally; Kotlin compile proof comes from CI.
- Register count unchanged: 5 OPEN, 31 PARTIAL, 0 CLOSED. Nothing here is CLOSED until CI is green on the merged head and Ahmed repeats the two-device hotspot transfer and SD-card browsing on real hardware (TD-025/TD-026 remain OPEN).
- Install-warning/permissions slice: sensitive permissions reduced 26 to 23 (removed unused ACCESS_COARSE_LOCATION, BLUETOOTH_ADMIN, BLUETOOTH_SCAN); camera/Bluetooth/all-files/contacts/install-packages are on-demand only with in-app justification and explicit "do not disable Play Protect or phone protection" wording. Samsung Auto Blocker/Play Protect sideload warning analysis and release path in docs/INSTALL_WARNING_AND_RELEASE_PATH.md. TD-005 remains PARTIAL.
- Basic-path QR contract (Ahmed ff284c6 trial): receiver stuck authenticating to 127.0.0.1 and reverse-direction camera would not read the QR. Root causes: no-LAN fallback advertised loopback; verbose payload + 1-module quiet zone + arbitrary resampling made a dense screen QR; decorative fallback matrix could display an unscannable code; portrait-locked scanner without try-harder/focus tuning. Fix: one compact QR contract both directions (ranked RFC1918 candidates only, no QR shown without a real address, capped name/defaults omitted, <=190 chars with hotspot+ticket), 4-module quiet zone/EC-M/integer modules/larger display, no fake QR, scanner orientation unlocked + QR-only try-harder/inverted + continuous focus/metering, manual pairing-code paste fallback, per-candidate redeem timeout/next-candidate with distinct invalid/unreachable/ticket-rejected/rate-limit/auth-handshake errors, server source-filtered to RFC1918. Proof before APK: two-isolate E2E both directions (QR parse, dead candidate timeout without ticket consumption, authenticate, known-file transfer, SHA-256 match, measured speed) plus candidate/QR contract tests and Android ZXing encode/decode round-trip test. VM has no RFC1918 interface, so E2E socket uses loopback test interface while candidate selection rejects loopback; real hotspot/radio + camera proof remains Ahmed's two devices (TD-025/TD-026 OPEN, count unchanged).

## Latest Jaafar slices — 2026-12-29 (pending CI; no local Dart SDK, tests not run locally)
- TD-012: removed false lane claims (radar claimed 24 lanes; l10n/edition/ai-engine/clone claimed 16/8 "channels"); all UI/docs now say up to 20/16/2 concurrent application lanes, explicitly not independent Wi-Fi radio channels. Guard test scans lib/docs/README for forbidden claims.
- TD-014/TD-015: found and fixed two races — concurrent duplicate commit of one uploadId could race staged-chunk assembly, and concurrent same-named uploads could claim the same destination path and overwrite. Commit is now serialized per uploadId (duplicate returns durable receipt), destination claim+rename+receipt is serialized across uploads, and vault restore is serialized via the vault IO chain. New stress tests: 82 concurrent duplicate/reordered chunk sends, 3 concurrent commits (exactly one file), 3 concurrent same-named uploads (all survive), 3 concurrent vault restores (distinct files, traversal name contained).
- TD-013: new test proves staged chunks + checksums survive an engine restart on the same destination, corrupt-chunk commit fails 409 with staging retained, fixed retry commits byte-exact. Process-death on a real device, reboot, peer re-authentication and low-storage remain unproven.
- TD-018/TD-019/TD-023: published `docs/CAPABILITY_HONESTY_MATRIX.md` (deterministic heuristics vs the single bundled Tesseract model; document-format claim rule; migration categories and sandbox exclusions) and corrected blueprint claims (WhatsApp database copy, "all features 100%").

## Latest Jaafar slice A (security/transfer partials) — 2026-12-29 (pending CI)
- Branch `jaafar/partials26-a` from `0c01887`: TD-008 route/method/Origin matrix, bounded JSON bodies, UDP discovery bounds and log-redaction audit; TD-014 duplicate/reordered chunk stress, restart accounting rebuild, commit/destination locking; TD-015 duplicate-name concurrency, receipt rollback/retry, vault entry-ID traversal, truncation and restore-collision hardening; TD-020 explicit RAR-creation refusal plus ZIP fixtures; TD-021 archive preflight, actual-size verification and full partial-output cleanup.
- New tests: `test/partials26_a_route_transfer_test.dart`, `test/partials26_a_archive_vault_test.dart`. No Dart/Flutter toolchain was available locally, so this slice is static-review only until CI runs analyze/test on the merged head. No item below is CLOSED by this slice; statuses remain PARTIAL and physical-device/LAN adversarial evidence is still outstanding.
- Slice B (branch `jaafar/partials26-b`, pending CI): TD-035 session-ownership tombstones, TD-036 encrypted Arabic search-index store + correction undo/wipe, TD-037 journal copy/delete-to-trash + duplicate groups + storage map, TD-038 vault `.nomedia` media isolation, TD-039 measured compression benchmark corpus, TD-040 computed WCAG contrast tests. Detail is in each TD-035–TD-040 entry below; no status category changed.

## Merged register status — 2026-12-29
- This register merges the HEAD 2026-12-29 slices (TD-012/013/014/015/018/019/023 plus browser/Safari payload encryption under TD-001) with partials26 A/B slices (TD-008/014/015/020/021 and TD-035–TD-040) into one entry per item: TD-001–TD-030 and TD-035–TD-040, 36 items, one status each.
- Count computed from the status lines below: 5 OPEN, 31 PARTIAL, 0 CLOSED. Nothing is CLOSED: CI on the merged head has not run for these slices and device evidence is still required where noted. Remaining OPEN: TD-016, TD-017 (face model/workflow), TD-025, TD-026 (device validation), TD-028 (owner-approved release).

## Latest Jaafar slices — 2026-12-28 (pending CI on merged head)
- Merged the Jaafar 40-point integration (`0a15de3`) onto the latest vault-hardening head `3a5bc37` (TDV2-to-TDV3 migration); the remote Jaafar branch did not yet contain the integration.
- TD-002: platform cleartext denied app-wide. TD-003: legacy QR token acceptance removed. TD-006: recovery export/import added. TD-007: persistent secure-storage lockout. TD-008: unauthenticated discovery/redeem rate limits. TD-011: browser lanes follow speed profile.
- Register status after these slices: 10 OPEN, 26 PARTIAL, 0 CLOSED. Nothing is CLOSED until CI passes on the merged head and device evidence exists where required. Only Tesseract Arabic is a bundled local model.

## Latest verified state — 2026-12-28 (Run #531)

- Target head: `38a93148848e59205d0a171de83f89a97351d59b` on `codex/turbodrop-v3.1.3-comprehensive-hardening`.
- PR #2 run #531 (`52275879828`, pull_request) completed with `success` on this exact head. Analyze & Test passed, including 132 regression tests and the TDV3 vault tests; Web, Linux, Windows, Android Lite and Android Ultra builds passed; APK signatures matched the decoded release keystore; all platform artifacts and Android signing/checksum records were uploaded.
- Run #531 artifact set: `TurboDrop-Web`, `TurboDrop-Linux-x64`, `TurboDrop-Windows-x64`, `TurboDrop-Lite-Android-APK`, `TurboDrop-Ultra-AllInOne-Android-APK`, and `TurboDrop-Android-Signing-and-Checksums`.
- TD-006 implementation slice is now present: new vault index/files use TDV3 AES-256-GCM with a random 32-byte platform-protected master key plus the PIN; Android/iOS use `flutter_secure_storage` with Android Keystore-backed storage and iOS Keychain `first_unlock_this_device`; missing master key with TDV3 data fails closed. Existing TDV2 remains readable. Tests cover wrong PIN, wrong device key, missing-key fail-closed, TDV2 compatibility, stream, restore and shred.
- TD-006 remains PARTIAL: existing TDV2 blobs are not automatically re-encrypted, no recovery/backup-key workflow exists, and hardware-backed non-exportable-key, reinstall/reset and real-device behavior have not been verified on Android/iOS.
- PR #2 remains Draft (420 commits, mergeable). PR #1 remains separately open/Draft (210 commits) on `codex/turbodrop-v3.1-hardening`; its unique vault seek/burn test is present in PR #2. PR #1 itself was not merged. No public release or branch deletion occurred.
- Register status after the TD-006 partial update: 14 OPEN, 22 PARTIAL, 0 CLOSED across the 36 existing IDs. No defect is CLOSED on this evidence because physical-device acceptance and remaining security integration are still outstanding.


## Latest verified state — 2026-12-28 (Run #507)

- Target head: `828cfe307abd7fac9057757c7da4929917299221` on `codex/turbodrop-v3.1.3-comprehensive-hardening`.
- PR #2 run #507 (`52273270202`, pull_request) completed with `success` on this exact head. Analyze & Test passed, including 132 regression tests; Web, Linux, Windows, Android Lite and Android Ultra builds passed; APK signatures matched the decoded release keystore; all platform artifacts and APK SHA-256 records were uploaded.
- Push run #506 (`52273265313`) was also observed running on the same head; the completed PR run #507 is the acceptance evidence recorded here.
- TD-003 implementation slice is now present: generated QR payloads contain a 60-second one-use ticket rather than `sessionToken`; native clients redeem it once, Safari receives an HttpOnly same-origin cookie, and the app rotates the displayed ticket every 45 seconds. Replay, expiry, QR payload, Safari cookie, and real P2P ticket-redemption tests passed in Run #507.
- TD-003 remains PARTIAL, not CLOSED: ticket redemption still exchanges a bearer credential over HTTP, is not bound to a verified device identity, and is therefore vulnerable to an on-path attacker racing/intercepting the ticket. Legacy `tok` QR acceptance was removed 2026-12-28 (Jaafar); only one-use tickets pair.
- PR #2 remains Draft (407 commits, mergeable) and PR #1 remains separately open/Draft (210 commits). PR #1's unique vault seek/burn integration test was copied into PR #2; PR #1 itself was not merged. No public release or branch deletion occurred.
- Register status after the TD-003 partial update: 15 OPEN, 21 PARTIAL, 0 CLOSED across 36 existing IDs. No defect is CLOSED on this evidence because physical-device acceptance is still missing.


## Latest CI evidence — 2026-12-28
- Runs #313 (52245963065) and #314 (52245968585) both failed at `flutter analyze`; `flutter test` and all platform builds were skipped. The actionable diagnostics were a test type mismatch in `test/pairing_crypto_test.dart:106` and a flow-control lint in `lib/engine/turbo_engine_io.dart:938`.
- Fix commits: `1c1b626e0a09346eb56984d71fdb1ef2c956fece` corrects the test peer type; `7ecc7c67e37da5d2a7d06a1d08410f4318c6b242` adds the required flow-control block.
- Runs #315 (52247176510, push) and #316 (52247182971, pull_request) were observed in progress after those fixes. No passing result has yet been recorded; affected defects remain OPEN/PARTIAL and none are CLOSED on this evidence.
- Transport audit at the same head confirms ordinary native chunk upload and iPhone browser upload still send raw chunk bytes over HTTP. `/api/turbodrop/info` currently returns only app/version/device/platform/readiness/queue count/lane limit/bridge readiness; no session token is present in its response. This is source inspection, not a packet-capture acceptance test.

## Latest CI evidence — 2026-12-28 (verified on GitHub)
- Target branch head at review: `2ce6a094be90fd9989ac6800371b9f04f1f65e24` (`fix(security): align identity keypair constructor argument`).
- PR run #433 (`52266792202`, `pull_request`) completed with conclusion `success` on this exact head. All required jobs succeeded: Analyze & Test, Web Drop Companion Build, Android Lite + Ultra APK builds, APK signature verification against the decoded release keystore with SHA-256 recording, Linux PC Build, and Windows PC Build. Artifact upload steps succeeded. The optional direct-publication job was skipped; no public release or download-link publication was performed.
- Push run #432 (`52266785114`) also completed successfully on the same head, including both Android variants, signature verification, and artifact uploads.
- These runs prove CI/build/signature checks only. They do not prove real two-device transfer, packet-capture/zero-cellular-data acceptance, iOS device behavior, MITM resistance, durable peer trust/revocation, or thermal/battery QoS measurements. No defect is closed by these runs alone.
- PR #2 remains Draft and targets `main`. PR #1 is also open/Draft on the separate `multi-recipient-ui-engine-v2` branch; it changes overlapping pairing, QR, engine, vault, Android/iOS, OCR/face, and workflow files. Its changes are not presumed present in PR #2 and must be reviewed/compared before selective integration. No PR was merged.
- Current register status at this update: 19 OPEN, 17 PARTIAL, 0 CLOSED across the 36 existing IDs (TD-001..TD-030 and TD-035..TD-040). No status was changed by this CI evidence update.

## Latest CI and implementation evidence — 2026-12-28

- Current target head at this review: `b02998752dda65d11cc677657e1cddfa833530cb`.
- PR run #470 (`52270208469`) completed successfully on this exact head. Analyze & Test passed, including static analysis, five-theme acceptance tests, the complete regression suite, the UDP QoS loopback tests, persistent peer-trust/signature tests, the authenticated X25519 transcript tests, and the bundled Arabic OCR asset test.
- Platform jobs passed: Web companion, Linux, Windows, and Android Lite + Ultra (Universal + arm64). APK signature verification against the decoded release keystore passed and SHA-256 records were generated. All platform artifacts were uploaded.
- The optional direct-publication job was skipped. No public release, direct-download publication, PR merge, or branch deletion occurred.
- GitHub Actions use `actions/checkout@v7`, `actions/setup-java@v6`, and `actions/upload-artifact@v7`; the completed Analyze/Web/Linux logs checked for this run contained no Node 20, `punycode`, or `url.parse()` deprecation warnings.
- PR #2 remains Draft (386 commits at review). PR #1 remains open/Draft (210 commits) on `codex/turbodrop-v3.1-hardening`; its last run #191 passed. Comparing its head with the target found one unique commit/file delta in `test/vault_engine_test.dart`, now copied into PR #2 by commit `23ec464`. The PR itself was not merged; it remains separate for review.
- This CI proves builds and automated tests, not physical two-device acceptance, iOS device behavior, packet capture, or zero cellular-data usage.

## Status legend
- [ ] OPEN — confirmed gap or risk; fix/validation required.
- [~] IN PROGRESS / PARTIAL — some code exists, but end-to-end acceptance is not proven.
- [x] CLOSED — only after evidence is recorded below. No item is closed in this baseline register.

## Critical security and privacy

### TD-001 — No authenticated end-to-end encryption for transfer payloads
- Product-claim correction (2026-12-28): removed the settings-screen claim that all transfers are end-to-end encrypted. The UI now distinguishes AES-256-GCM Vault encryption at rest from ordinary LAN transfer, which is not E2E encrypted. The critical transport defect remains OPEN.
- Severity: CRITICAL
- Evidence: Current product contract/PR description explicitly lists authenticated E2E transport encryption as still required. AES-GCM in the private Vault does not encrypt ordinary file transfers.
- Required fix: authenticated key exchange with peer identity binding; derive session keys; AEAD per chunk with unique nonces and authenticated metadata; replay/session binding; fail closed; documented threat model.
- Implementation slice (CI #470): durable Ed25519 identity storage, persistent peer allow-list with revocation, identity-signed transcript binding both X25519 ephemeral keys/session/challenge, HKDF session-key derivation, and tests for tampering, wrong signer and revoked peers. Existing native upload/download chunk AEAD tests also pass.
- Implementation slice (Jaafar, 2026-12-29, browser/iPhone path): the Safari/Web Drop portal now encrypts payload end to end — ephemeral X25519 + HKDF-SHA256 session key, AES-256-GCM per chunk with transfer/chunk AAD, HMAC-authenticated handshake (`/api/turbodrop/web-secure-session`, portal-secret proof) and per-request proofs for upload-status/chunk/commit/close. `crypto.subtle` is unavailable on `http://` LAN origins in Safari (not a secure context), so the portal carries a pure-JS implementation of the same primitives (cross-checked against OpenSSL and RFC 7748 vectors) and uses subtle for AES-GCM only when a secure context provides it; self-signed HTTPS was rejected because runtime certificate generation plus Safari's untrusted-certificate interstitial is not reliably usable here. Fail closed: plaintext upload/download and the old download-ticket route are rejected/removed for every client (HTTP 426), tampered chunks and forged proofs are rejected, and X25519 small-order keys are refused. Dart regression coverage: `test/webcrypto_portal_test.dart`.
- Implementation slice (Jaafar, 2026-12-29, integrated merge): the T4 small-file batch protocol is merged with the browser encryption above. Batch bodies are AEAD-sealed per file for native peers and the Safari portal alike (portal establishes the same X25519/AES-256-GCM session keyed by batchId; AAD bound to each file's uploadId + session index; batch-status/batch-upload carry session proofs over the body/manifest SHA-256). `batch-status` and `batch-upload` are payload routes at the auth gate: cookie/token-only or unsealed-manifest requests are rejected fail-closed (HTTP 426), so no plaintext batch path remains. The 5,000-file simulation passes in 82 requests (1 session + 1 status + 79 uploads + 1 close) with resume resending nothing, and `test/small_file_batch_test.dart` pins sealed browser batch commit, per-file CRC isolation, body-less staged commit, and plaintext rejection. Local verification on the integrated tree: `flutter analyze` clean; full `flutter test` result recorded in the integration report (one UDP loopback echo test cannot pass in the sandbox VM, where UDP send returns EPERM — environment limit, not a pass). This does not close TD-001: see still-open items below.
- Still open: the portal page itself is delivered over local HTTP, so an active MITM on an untrusted network could substitute the page/JS (payload encryption protects against passive sniffing and key substitution after page load, not page replacement); file names/sizes and session metadata are not encrypted; browser download assembles the file in memory (Blob) and pure-JS AES-GCM is ~10 MiB/s on desktop Node, slower on iPhone. Identity/trust primitives are still not wired into the live native handshake; session/file/chunk AAD audit, downgrade handling beyond the portal, and real packet-capture/device proof remain outstanding.
- Acceptance: adversarial tests for tampering, replay, wrong peer, downgrade, nonce uniqueness, reconnect, and packet capture proving payload confidentiality.
- Status: [~] PARTIAL — encrypted native transfer paths and identity-bound handshake primitives are tested; end-to-end integration and adversarial device/packet-capture proof remain open.

### TD-002 — Android cleartext HTTP is globally enabled
- Severity: CRITICAL
- Evidence: `android/app/src/main/AndroidManifest.xml` sets `android:usesCleartextTraffic="true"`; QR iPhone bridge currently constructs an `http://` URL.
- Audit update (2026-12-28): cleartext is not confined to the QR page: the native LAN transfer engine constructs `http://` URLs for discovery, pairing/auth, session start, upload status/chunks, commit, file listing and download. The iPhone Safari bridge also uses HTTP. Removing the manifest flag without first migrating these clients/listeners would break existing LAN and iPhone flows; leaving it enabled permits cleartext beyond the intended local peer. No TLS or authenticated encrypted transport was established in this audit. Do not claim a narrow local-only exception: the listener can fall back to `InternetAddress.anyIPv4` when the selected interface address is unavailable.
- Required fix: remove global cleartext allowance; migrate transfer/bridge to authenticated TLS or a carefully designed authenticated encrypted transport; if a narrowly scoped local exception is unavoidable, document and isolate it with explicit network security config and security review.
- Acceptance: manifest/network-security tests and packet-capture verification.
- Implementation slice (Jaafar, 2026-12-28): `usesCleartextTraffic` is now `false` with an explicit `network_security_config.xml` denying cleartext for the Android platform stack (WebView/Java) app-wide, guarded by manifest regression tests. All `http://` URLs in Dart target LAN peer IPs over raw `dart:io` sockets, which Android's cleartext policy does not govern, so LAN transfer is unaffected. This does NOT encrypt LAN payloads; that remains TD-001. Packet-capture and physical-device proof remain outstanding.
- Status: [~] PARTIAL — global platform cleartext allowance removed and test-guarded; LAN payload encryption (TD-001) and device/packet-capture proof remain open.

### TD-003 — QR pairing embeds the session token in a URL query
- Severity: HIGH
- Original evidence: the previous QR serialized `tok` and the Safari URL carried the reusable session token in its query string.
- Implementation slice (head `828cfe3`, CI Run #507): `TurboQrPayload.encode()` emits a random 256-bit `ticket` and no `tok`; the ticket authority enforces one-use consumption and a 60-second expiry. The native client exchanges it at `/api/turbodrop/pairing/redeem`; Safari redeems it on `/ios?ticket=...`, receives an HttpOnly same-origin cookie, and the portal removes the query from browser history. New QR tickets rotate every 45 seconds. Regression tests cover ticket expiry/replay, native redemption, Safari cookie authorization, QR token absence, and a real P2P QR pull.
- Security limits: redemption returns the internal session token over ordinary HTTP and the ticket is a bearer secret, not a verified peer identity. A local-network MITM can intercept/race the exchange; there is no TLS/pinned transport or cryptographic identity binding on this endpoint. Legacy `tok`/`token` QR acceptance was removed 2026-12-28 (Jaafar) with a regression test; only one-use tickets pair.
- Required fix: move ticket redemption to an authenticated encrypted channel; bind the ticket to a verified peer/session; complete TLS/pinning and history/log/referrer review; remove legacy-token acceptance after a controlled migration.
- Acceptance achieved in CI #507: one-use redemption, replay rejection, 60-second expiry, native P2P ticket flow, Safari HttpOnly cookie flow, and generated-QR absence of `tok`. Physical-device and MITM packet-capture tests remain outstanding.
- Status: [~] PARTIAL — new QR generation and one-use redemption are implemented and CI-tested; HTTP bearer exposure and identity binding remain open.

### TD-004 — No proven persistent trusted-peer identity and secure key storage
- Severity: HIGH
- Evidence: PR explicitly lists persistent trusted-peer identity, Android Keystore/iOS Keychain storage, expiry, revocation and QR-free reconnect as remaining work.
- Mitigation: removed the UI action that marked a peer trusted using only an in-memory boolean.
- Implementation slice (CI #470): Ed25519 device identity seed is persisted through the platform secure-storage adapter; a persistent peer allow-list stores public keys/fingerprints, explicit trust timestamps and revocation timestamps. Reload, signature verification, tampered transcript and revoked-peer tests pass.
- Still open: the Ed25519 signing key is currently loaded into process memory for signing; hardware non-exportable key generation, first-use fingerprint confirmation UI, trust lifecycle integration into live transport, reinstall/reset semantics and real-device Keystore/Keychain validation remain outstanding.
- Required fix: complete cryptographic peer identity, explicit first-use verification, hardware-backed key storage, expiry/revocation, reset/reinstall behavior, QR-free reconnect only after verified trust.
- Acceptance: cross-restart/reinstall/expiry/revocation and impersonation tests on Android/iOS.
- Status: [~] PARTIAL — persistent identity and trust/revocation primitives pass CI; hardware-backed identity and live connection integration remain open.

### TD-005 — Android manifest requests broad/high-risk permissions
- Severity: HIGH
- Evidence: Manifest includes MANAGE_EXTERNAL_STORAGE, READ_CONTACTS, QUERY_ALL_PACKAGES, REQUEST_INSTALL_PACKAGES, legacy storage and broad media permissions. `WRITE_CONTACTS` was confirmed unused and removed; `READ_CONTACTS` remains required for read-only VCF export. The obsolete `requestLegacyExternalStorage` opt-in was also removed (target API is 36), with a manifest regression guard. Package visibility and APK install flows are used by the migration/invite features, so their declarations were retained pending a full feature-level audit.
- Required fix: least-privilege audit; remove unused permissions; use Storage Access Framework/Photo Picker/scoped APIs; request each permission just in time with a clear feature reason.
- Acceptance: merged-manifest audit and per-feature permission tests on supported Android versions.
- Audit update (2026-12-28, branch head `ba708620d12c1549bf9186f9253a3e13b69f3992`): inspected the Android manifest and native `MainActivity` permission paths. `READ_CONTACTS` is tied to explicit read-only VCF export; `MANAGE_EXTERNAL_STORAGE` gates the full-device file browser and opens Android's all-files-access settings; `QUERY_ALL_PACKAGES` supports installed-app enumeration for APK migration; `REQUEST_INSTALL_PACKAGES` supports the explicit APK install flow. These declarations are not demonstrably unused, so they were not removed blindly. The current regression test only proves `WRITE_CONTACTS` and `requestLegacyExternalStorage` are absent and `READ_CONTACTS` remains; it does not prove least-privilege behavior, runtime denial handling, or Play-policy eligibility. Remaining work: verify each feature is opt-in and just-in-time, test denial/revocation and Android API 29–36, inspect the merged manifest, and replace broad storage/package access with SAF/Photo Picker/package visibility where feasible.
- Audit update (2026-12-29, install-warning fix): Ahmed reported a danger/hacking install warning on the second test phone (Samsung Android 16 SM-X216B; primary is OPPO Reno8 T 5G). Root cause split in `docs/INSTALL_WARNING_AND_RELEASE_PATH.md`: sideloading outside Play/Galaxy Store triggers Samsung Auto Blocker + Play Protect by design, and `MANAGE_EXTERNAL_STORAGE`/`REQUEST_INSTALL_PACKAGES`/`READ_CONTACTS` raise scrutiny. Removed unused `ACCESS_COARSE_LOCATION`, `BLUETOOTH_ADMIN`, `BLUETOOTH_SCAN`; pairing now asks only Nearby Devices (fine location ≤Android 12), camera/Bluetooth/storage/contacts/install/notifications are on-demand at feature tap, and the media flow no longer escalates to all-files settings (explicit file-browser opt-in only). `QUERY_ALL_PACKAGES` is already absent (launcher `<queries>` only). Guard test extended (`sensitive permissions are requested on demand only`).
- Status: [~] PARTIAL — unused permissions removed and sensitive permissions made on-demand; merged-manifest review, Play policy declarations, runtime denial/revocation tests, and device proof on OPPO primary + Samsung SM-X216B second test phone remain open. No user is ever told to disable Play Protect/Auto Blocker.

### TD-006 — Vault key protection is not tied to Android Keystore/iOS Keychain
- Severity: HIGH
- Previous evidence: TDV2 files and index used PIN-derived PBKDF2/AES-GCM only.
- Implementation slice (head `38a9314`, CI Run #531): added `VaultMasterKeyStore`; production IO uses `flutter_secure_storage` with Android Keystore-backed encryption and iOS Keychain `first_unlock_this_device`. A random 32-byte master key is created once and combined with the PIN for TDV3 AES-256-GCM file/index keys. New imports and index writes use TDV3. Existing TDV2 containers remain readable with PIN-only derivation. If the secure key is missing while TDV3 data exists, initialization fails closed rather than generating a replacement key.
- Acceptance achieved in CI #531: wrong PIN rejection, wrong device-key rejection, missing-key fail-closed, TDV2 compatibility, TDV3 stream/range, restore and shred tests; all 132 regression tests passed.
- Still open: TDV2-to-TDV3 streaming migration with rollback landed on the Jaafar branch (bc44ba6..3a5bc37, pending CI on the merged head); user-held recovery export/import of the master key (PBKDF2 210k + AES-GCM wrap, main-vault-only export) added by Jaafar 2026-12-28 with unit tests; the master key is protected by platform secure storage but is loaded into process memory (not a non-exportable hardware signing key); PIN PBKDF2 iteration count remains 20,000 pending device calibration; Android Keystore/Keychain, reinstall/reset and recovery behavior have not been validated on physical devices.
- Required fix: add a safe streaming TDV2-to-TDV3 migration with crash recovery, define a user recovery/backup model, calibrate PIN KDF cost, and complete Android/iOS hardware and lifecycle validation. Never silently invalidate existing vault files.
- Acceptance remaining: rooted/backup extraction threat review, migration/recovery tests, wrong-PIN/tamper tests, Android/iOS device verification and reinstall/reset tests.
- Status: [~] PARTIAL — new writes are protected by a platform-stored master key and CI-tested; migration/recovery CI on the merged head and physical-device validation remain open.

### TD-007 — Vault failed-attempt lockout persistence is unproven
- Severity: HIGH
- Evidence (code audit, 2026-12-28): `AppController` stores `_failedVaultAttempts` and `_vaultLockoutUntil` only as in-memory fields. `unlockVaultWithPin` increments after failed verification and applies exponential delay from 30 seconds up to 900 seconds after five failures, but successful PIN entry resets both fields. There is no persistence or device-bound tamper-resistant counter, so process death/restart resets the protection. `pubspec.yaml` has no secure-storage dependency; plain SharedPreferences would not be an acceptable substitute for a security counter.
- Required fix: enforce throttling in the vault engine/native secure boundary, persist tamper-resistant lockout state, rate-limit across app restarts, test decoy/main PIN paths.
- Acceptance: repeated-attempt tests across process kill, reboot, clock changes and app-data restore.
- Implementation slice (Jaafar, 2026-12-28): `VaultLockoutStore` persists failed attempts and lockout deadline in platform secure storage (Keystore/Keychain), wired into both main and decoy PIN unlock; clock rollback extends the lockout, corrupt state fails closed, success clears the counter. Unit tests cover restart persistence, escalation cap, rollback, success reset and corruption. Limits: rooted device or full app-data wipe can still clear it; reboot/app-data-restore and physical-device proof remain outstanding.
- Status: [~] PARTIAL — persistent secure-storage lockout implemented and unit-tested; device/reboot/restore proof remains open.

### TD-008 — Session/QR credentials and local HTTP endpoints need a full threat review
- Severity: HIGH
- Evidence (route/CORS audit, 2026-12-28): QR bridge uses local HTTP and `/ios?token=...`; `/api/turbodrop/info` and `/api/localsend/v2/info` are intentionally unauthenticated discovery endpoints; `OPTIONS` returns 204 before authorization. CORS emits `Access-Control-Allow-Origin` only for the exact current LAN origin and loopback origins on the listener port; foreign origins receive no allow-origin header. Remaining routes pass through `_isAuthorized` (session token header, with query-token exception only for `/ios`, plus 60-second in-memory download tickets). Vault stream is loopback-only with a token path. This is an initial inventory, not a completed route-by-route threat review; CSRF beyond browser CORS, rate limiting, replay and log redaction remain unverified.
- Additional route semantics: the pre-authorization `OPTIONS` branch returns an empty 204 and does not execute protected route handlers; this is a CORS preflight response, not proof of an authenticated action. The discovery endpoints disclose device name/platform/readiness and queue count (and a derived device fingerprint on the LocalSend-compatible endpoint); verify whether each field is necessary and whether discovery should be rate-limited. Download tickets are in-memory and expire after 60 seconds; GET removes the ticket before serving, so repeated GET redemption is prevented by the map operation, while HEAD only checks the ticket and deliberately does not consume it. The integration test now covers HEAD-then-GET, sequential replay rejection, and concurrent double-GET with exactly one successful redemption; expiry and failed/partial download behavior still need explicit tests. The listener can bind `anyIPv4` as a fallback, so interface isolation is not guaranteed under all failure paths.
- Required fix: inventory every listener/route, enforce interface binding, authorization, origin/CSRF protections where browser-facing, expiry, rate limits and log redaction.
- Acceptance: automated route matrix and LAN adversarial tests.
- Implementation slice (Jaafar, 2026-12-28): unauthenticated discovery endpoints are rate-limited per peer (60/10s) and ticket redemption per peer (10/min), returning 429 with Retry-After; authenticated write bursts were already limited. Route-matrix/adversarial LAN proof and log-redaction audit remain outstanding.
- Implementation slice A (Jaafar, 2026-12-29, pending CI): automated route matrix covers every listener route for anonymous/wrong-method/query-token rejection; discovery is GET/HEAD-only and redeem POST-only (405 otherwise); foreign browser Origins receive no CORS grant, foreign-Origin preflight and state-changing requests are refused (CSRF defense in depth beside SameSite=Strict); the portal ticket is consumed only by GET; JSON control bodies are byte-bounded (redeem 1 KiB, download-ticket 4 KiB, commit 16 KiB, session-start 1 MiB/10k files) and download-ticket issuance is capped; UDP discovery datagrams are size-capped and per-sender rate-limited with validated port/alias bounds; handler failures return a generic 500 instead of leaking exception text or hanging, and a source audit test asserts no print/debugPrint or exception-text errors in the engine/vault/archive sources. Vault stream route is loopback-only with constant-time token comparison and GET/HEAD only.
- Status: [~] PARTIAL — route matrix, Origin/CSRF, body bounds, UDP bounds and log-redaction audit implemented pending CI; bearer-over-HTTP transport (TD-001/TD-003), interface-binding fallback, packet capture and physical LAN adversarial proof remain open.

## Transfer correctness, resilience and network behavior

### TD-009 — Foreground service lifecycle is incomplete for modern Android behavior
- Severity: HIGH
- Evidence (source audit, 2026-12-28): `TransferForegroundService.onCreate/onStartCommand` promote a persistent notification with `FOREGROUND_SERVICE_TYPE_DATA_SYNC`; `onTimeout(startId)` removes the notification and stops the service; `onTaskRemoved` only calls `super` (the service is intended to survive task dismissal); `onDestroy` removes foreground state. The service returns `START_NOT_STICKY` because the socket listener belongs to the Flutter process. Dart starts it when the LAN server starts and stops it during `TurboEngine.dispose()`. No durable process-death recovery handshake or foreground-service restart orchestration was found.
- Mitigation: service now handles Android 15+ `onTimeout`, removes its foreground notification on timeout/destruction, and uses `START_NOT_STICKY` because the listener is owned by the Flutter process (an automatic service-only restart would create an orphan notification). Task dismissal intentionally leaves the user-visible foreground transfer running; OS timeout remains authoritative. The service lifecycle is wired to server start/dispose, but process death can still terminate the listener without restoring the in-flight socket session.
- Required fix: persist/recover transfer state and coordinate service shutdown/restart with the Dart listener; validate all API levels and OEM policies.
- Acceptance: API-level device tests, screen-off/background, app swipe-away, timeout, battery saver and process death.
- Status: [~] PARTIAL — lifecycle timeout and orphan-restart mitigation committed; CI compile and physical-device recovery tests remain open.

### TD-010 — Adaptive QoS policy does not receive live network/thermal telemetry
- Severity: HIGH
- Evidence: policy accepts RTT, packet loss and thermal inputs, but controller currently supplies peer capability and estimated link rate only; docs say live telemetry is not yet wired.
- Implementation slice (CI #470): UDP echo probes now measure real request/reply RTT and probe-response loss on the LAN discovery socket; Android exposes battery percentage, battery temperature and thermal status, while iOS exposes battery percentage and thermal state (public iOS APIs do not expose battery temperature). The controller collects these signals before a QR-started transfer and feeds them into lane policy; low battery, high RTT/loss and thermal pressure cap concurrency. Loopback UDP and policy tests pass.
- Still open: no real wireless congestion test, p50/p95 throughput comparison, sustained heat/battery run, internet-contention measurement, or two-device data-usage proof. A zero-response UDP probe is treated as unavailable rather than falsely labeled 100% network packet loss.
- Required fix: add measured retry/throughput and internet-contention signals; conservative fallback when unavailable; never claim zero impact.
- Acceptance: controlled congestion tests with concurrent internet video/download and measured p50/p95 RTT, throughput, loss, heat and battery on physical devices.
- Status: [~] PARTIAL — live UDP RTT/probe-loss and platform battery/thermal telemetry are wired into lane policy and tested in CI; real-device and congestion validation remain open.

### TD-011 — Web Drop/Safari transfer concurrency is separate from lane preferences
- Severity: MEDIUM
- Evidence: implementation contract says browser-side concurrency is not governed by the lane/priority controls.
- Required fix: unify or clearly separate and label browser-side concurrency; apply negotiated limits and backoff where technically possible.
- Acceptance: browser sender/receiver tests for 4/8/12/16/20 and priority behavior.
- Implementation slice (Jaafar, 2026-12-28): the Safari/Web Drop portal no longer hardcodes 20 streams; it reads the negotiated `maxParallelStreams` from `/api/turbodrop/info`, which reflects the app's speed-profile lane preference (20/16/2) and updates live when the profile changes. Browser/device tests at each lane count remain outstanding.
- Status: [~] PARTIAL — browser concurrency unified with lane preference in code; device/browser acceptance remains open.

### TD-012 — 20 lanes are application requests, not 20 independent radio channels
- Severity: MEDIUM
- Evidence: transfer policy correctly describes application-level concurrent requests; actual throughput and device impact are not yet benchmarked.
- Required fix: keep UI wording accurate, negotiate peer/resource caps, measure memory/CPU/thermal/throughput and tune safe defaults.
- Acceptance: benchmark low/mid/high devices and weak/strong links; no unsupported speed promises.
- Implementation slice (Jaafar, 2026-12-29, pending CI): UI/docs wording corrected everywhere (radar 24-lane claim, 16/8 "channel" claims in l10n/edition/ai-engine/clone/blueprint removed); copy now states up to 20/16/2 concurrent application lanes, not independent radio channels, with a source-scan guard test (`test/register_stress_td012_td015_test.dart`). Benchmarks on low/mid/high devices and weak/strong links remain outstanding.
- Status: [~] PARTIAL — accurate wording implemented and guard-tested; device benchmarks remain open.

### TD-013 — Transfer resume after process death/reboot and peer re-authentication needs proof
- Severity: HIGH
- Evidence: acceptance plan requires persisted manifests, chunk hashes, re-authentication, process-death recovery; full device validation not demonstrated.
- Required fix: durable manifest, verified chunk hashes, authenticated peer rejoin, atomic finalization, cleanup of stale partials.
- Acceptance: kill app/device, disconnect peer, fill storage, corrupt chunks, restart and resume tests.
- Implementation slice (Jaafar, 2026-12-29, pending CI): automated test restarts the engine on the same destination mid-upload; upload-status reports staged chunk CRCs, corrupt-chunk commit is rejected with staging retained, corrected retry commits byte-exact and repeat commit returns the receipt. Real process death/reboot, peer re-authentication after restart, disconnect and low-storage device tests remain outstanding.
- Status: [~] PARTIAL — restart-resume and corrupt-chunk retry proven in automated test; device acceptance remains open.

### TD-014 — Multi-lane chunk accounting and write serialization need end-to-end race proof
- Severity: HIGH
- Evidence: PR description reports per-upload serialization/accounting fix; this is treated as implemented-but-unverified until stress/regression evidence is attached.
- Required fix: preserve per-upload locking/atomic counters across every write path; ensure cancellation/retry cannot double-count or acknowledge uncommitted bytes.
- Acceptance: high-concurrency randomized stress test, duplicate/reordered chunks, process interruption and receipt consistency.
- Implementation slice (Jaafar, 2026-12-29, pending CI): commit path extracted and serialized per uploadId under the same lock as chunk writes (duplicate/concurrent commit waits, then returns the durable receipt); stress test sends every chunk twice in shuffled order concurrently (82 sends), then 3 concurrent commits yielding exactly one byte-exact file and no staging leftovers. Process interruption on device remains unproven.
- Implementation slice A (Jaafar, 2026-12-29, pending CI): chunk accounting is rebuilt from staged chunk files after a receiver restart so duplicate/reordered retries replace rather than double-count or go negative; declared chunk size is validated per chunk (native and Safari send `X-Turbo-Chunk-Size`); chunk writes are temp-file-plus-rename under the per-upload lock; commit takes the same per-upload lock and destination-name selection is serialized with rename/receipt; failed chunks no longer consume active-upload slots; zero-byte payloads commit. Stress tests send every chunk twice concurrently out of order, assert progress never exceeds the payload and reaches it exactly, and race duplicate commits.
- Status: [~] PARTIAL — both 2026-12-29 slices (per-uploadId commit serialization + duplicate/reordered stress; restart accounting rebuild, declared-size validation, temp-file-plus-rename chunk writes) implemented pending CI; process-interruption and physical multi-lane device proof remain open.

### TD-015 — Duplicate-name, receive receipt and Vault restore fixes require regression proof on final branch
- Severity: HIGH
- Evidence: PR reports fixes for same-basename files, file-before-receipt commit ordering, and safe Vault restore without overwrite; tests exist but full device acceptance is outstanding.
- Required fix: retain tests and prove all paths including retries, collisions, receipt write failure, malicious metadata and low storage.
- Acceptance: tests for duplicate source paths vs different same-named files; rollback and retry; Vault traversal/truncation/collision.
- Implementation slice (Jaafar, 2026-12-29, pending CI): destination-name claim, rename and receipt write are now serialized across uploads (concurrent same-named uploads previously could pick the same path and overwrite); vault restore now runs on the serialized vault IO chain. Tests: 3 concurrent same-named uploads all survive byte-exact under distinct names; concurrent duplicate commits return one receipt/no second copy; 3 concurrent vault restores of a traversal-named entry land as distinct contained files with no temp leftovers. Receipt-write-failure injection, malicious metadata beyond traversal names, and low-storage device tests remain outstanding.
- Implementation slice A (Jaafar, 2026-12-29, pending CI): concurrent same-name commits keep both payloads under distinct names and concurrent duplicate commits yield exactly one file via the durable receipt; receipt-write failure rolls the payload back, retains staged chunks, returns 500 instead of hanging, and a retry then succeeds (all regression-tested). Vault entry IDs are validated (`^[A-Za-z0-9_-]{1,128}$`) at load and at every file-addressing operation so crafted metadata cannot traverse outside the vault (restore/decrypt/stream/shred); new entry IDs carry 128 random bits verified unused; container decoding and restore/stream reject truncated or trailing-byte blobs exactly, including the authenticated zero-length chunk; restore reserves its destination exclusively, truncates overlong names preserving extension, and refuses Windows device names; source-shrink during import and index-save failure roll back instead of indexing a corrupt blob.
- Status: [~] PARTIAL — both 2026-12-29 slices implemented pending CI; slice A's receipt-write-failure rollback/retry and vault entry-ID traversal/truncation tests supersede the HEAD slice's "receipt-write-failure injection remains outstanding" note. Low-storage and physical-device acceptance remain open.

## Product features and capability honesty

### TD-016 — Face grouping is not a complete face-recognition feature
- Severity: HIGH (privacy/feature correctness)
- Evidence: only deterministic embedding clustering core is present; no audited detector or licensed bundled embedding model.
- Required fix: integrate licensed on-device detector + embedding model with provenance/checksum/version; no cloud upload by default.
- Acceptance: representative labeled dataset with precision/recall, false merge/split, airplane-mode, privacy and device performance tests.
- Code audit (2026-12-29, merged head): what exists is embedding math only — `lib/engine/face_embedding_clusterer.dart` (deterministic centroid/cosine clustering of caller-supplied `FaceEmbeddingRecord` vectors, caller-supplied similarity threshold) and `lib/engine/adaptive_face_learner.dart` (enroll/classify/confirm/correct/rename/merge/delete/wipe over supplied vectors; default thresholds 0.72/0.55 are uncalibrated placeholders). Nothing in `lib/` constructs a `FaceEmbeddingRecord` from an image: there is no face detector, no alignment/crop, no embedding inference, and no image-bytes reading in either file. Tests (`test/face_embedding_clusterer_test.dart`, `test/adaptive_face_learner_test.dart`) use synthetic vectors only.
- Model audit (2026-12-29): no face model is bundled. The tree contains no `.tflite`/`.onnx`/`.mlmodel`/`.pt`/`.task` file, `pubspec.yaml` has no ML runtime dependency (only `tesseract_ocr`), and neither `android/` nor `ios/` references ML Kit/TensorFlow/ONNX. `assets/ai_packs/manifest.json` lists `face_detection` and `face_embeddings` under `notBundled`. The catalog entries in `lib/engine/local_model_registry.dart` (`mlkit_face_detection`, `mobilefacenet_embedding`) are names only: `assetPath`, `expectedBytes` and `expectedSha256` are all null, so both compute to `notBundled` and `canClaim(faceEmbedding)` is false in this build. The MobileFaceNet entry records source `https://github.com/sirius-ai/MobileFaceNet_TF` and license "Apache-2.0 (code); weights license must be re-verified" — the weights license is explicitly unverified, and ML Kit is a proprietary SDK under ML Kit Terms of Service, not a redistributable bundled model. Full ledger: `docs/LOCAL_MODEL_INVENTORY.md`.
- Missing before any claim: a licensed detector + embedding model actually bundled (or an SDK integration) with pinned source revision, license covering the weights, asset path, byte size and SHA-256 in the registry; a runtime inference path from image bytes to embedding; threshold calibration and a labelled benchmark (ROC/TPR@FPR, false merge/split, precision/recall) plus on-device latency/memory, all offline. Until then face grouping must not be advertised or enabled.
- Status: [ ] OPEN — clustering/learning math exists over supplied vectors; no detector, no licensed bundled embedding model, no inference path, no benchmark.

### TD-017 — Face grouping workflow, private cache and review controls are missing
- Severity: HIGH
- Evidence: scan/gallery integration, encrypted embedding cache, rename/merge/split/exclude, cancel/resume and delete-derived-data controls are documented as missing.
- Required fix: implement owner-selected scan, reviewable unnamed groups, encrypted local cache, cancellation/resume, delete-all face data.
- Acceptance: multi-face/group-photo, duplicate transfer, cancel/resume, process-death, deletion and no-network tests.
- Code audit (2026-12-29, merged head): the only workflow code is gated scaffolding in `lib/engine/library_media_coordinator.dart` — `enrollFace`/`confirmFace`/`correctFace` throw `StateError` unless `modelRegistry.canClaim(ModelCapability.faceEmbedding)`, which is false in this build (see TD-016), and `ingest` classifies `item.face` only when claimable, otherwise recording that the photo was not face-sorted. No screen or controller calls these face methods, nothing populates `LibraryItem.face` from a gallery/scan, and there is no owner-selected scan, unnamed-group review UI, rename/merge/split/exclude UI, or cancel/resume. `AdaptiveFaceLearner.toJson`/`fromJson` serialize people/examples as plain JSON, but no production code persists it, encrypted or otherwise — there is no private embedding cache, no delete-derived-data control wired to storage, and `wipeAll`/`deletePerson` exist only as in-memory learner methods.
- Missing before any claim: everything in TD-016 (licensed bundled detector + embedding model with source/license/hash pin, inference path, calibrated benchmark) plus the workflow itself — owner-selected scan/gallery integration, reviewable unnamed groups with rename/merge/split/exclude, encrypted local embedding cache with delete-all, cancel/resume across process death, and no-network proof on device. The fail-closed gate is correct behavior, not a shipped feature.
- Status: [ ] OPEN — gated, unreachable scaffolding only; no scan, review UI, encrypted cache, or deletion controls in production paths.

### TD-018 — AI label overstates deterministic heuristics / non-integrated telemetry
- Capability honesty hardening (2026-12-28): HEIC/MOV auto-conversion and perceptual video-shrink controls had no connected execution pipeline; they are now disabled in the UI and controller, with regression tests preventing a false enabled state. The engine documentation now describes deterministic heuristics and command routing rather than a general AI model. Model inventory, pack provenance and real inference acceptance remain open.
- Severity: MEDIUM
- Evidence: AI engine and tuner need capability audit; current lane policy is deterministic thresholds and keyword actions, not a general AI model. No fabricated estimates allowed.
- Required fix: accurately label heuristic automation; inventory each AI pack/model, license, offline behavior and actual inference path.
- Acceptance: feature-to-model inventory and tests proving every advertised AI action is implemented.
- Implementation slice (Jaafar, 2026-12-29, pending CI): `docs/CAPABILITY_HONESTY_MATRIX.md` labels lane tuning/Link Medic/command routing as deterministic rules and Tesseract Arabic as the only bundled model; edition/blueprint copy corrected accordingly. Tests proving every advertised AI action end-to-end remain outstanding.
- Status: [~] PARTIAL — honest labelling and inventory published; per-action implementation proof remains open.

### TD-019 — Built-in document reader does not support literally all file formats
- Severity: MEDIUM
- Evidence: implementation contract lists PDF, DOC/DOCX, PPT/PPTX, XLS/XLSX, CSV, TXT and Markdown plus images; unsupported/proprietary/damaged formats require external fallback.
- Required fix: publish a precise supported-format matrix, safe external-open fallback, large-file/malformed-file handling and no macro/script execution.
- Acceptance: representative fixtures, corrupted/malicious documents, large files and memory pressure on each platform.
- Implementation slice (Jaafar, 2026-12-29, pending CI): precise supported-format matrix published in `docs/CAPABILITY_HONESTY_MATRIX.md` (candidate extensions, macro-risk legacy formats, claim only after valid/corrupt/encrypted fixtures pass per platform, external fallback otherwise). Fixture runs on each platform remain outstanding.
- Status: [~] PARTIAL — format matrix and claim rule published; platform fixture proof remains open.

### TD-020 — RAR creation is not supported
- Severity: MEDIUM
- Evidence: `archive_manager_io.dart` explicitly says RAR is read/extract-only; ZIP creation is supported.
- Mitigation: File Center explicitly states in Arabic/English that RAR creation is unsupported and RAR is extraction-only; ZIP creation is the supported writer. Added `test/archive_capability_contract_test.dart` to guard the implementation/UI contract.
- Required fix: retain capability labels and add compatibility/security fixtures for supported ZIP/RAR variants.
- Acceptance: capability test passes in CI plus ZIP/RAR compatibility/security fixtures.
- Implementation slice A (Jaafar, 2026-12-29, pending CI): `ArchiveManagerService.createArchive(format:)` refuses `ArchiveCreationFormat.rar` with `UnsupportedError` before touching any file (IO and stub parity); ZIP fixtures cover duplicate basenames, empty and unicode files, a `.rar` archive name still producing ZIP bytes, and password ZIP extraction requiring the correct password with no partial output on failure.
- Status: [~] PARTIAL — explicit RAR-creation refusal and ZIP fixtures implemented pending CI; real RAR-variant extraction compatibility fixtures remain open.

### TD-021 — Archive security and compatibility require adversarial validation
- Runtime hardening (2026-12-28): extraction now counts actual decompressed bytes per entry and enforces the 512 MB per-entry ceiling independently of archive-declared uncompressed-size metadata. The existing 2 GB aggregate runtime cap remains in place. A regression test now exercises the shared actual-byte guard at, above, and below its boundary. CI and adversarial fixture validation are still required.
- Severity: HIGH
- Evidence: code includes entry/size/total limits and path checks; must prove archive bombs, symlinks, duplicate names, malformed/encrypted archives and disk exhaustion are safely handled.
- Test expansion (commit `e11ea82f1a653b137a74631d97d36560cee4b0d9`): added adversarial extraction cases for absolute POSIX paths, drive-qualified Windows paths, and backslash-based parent traversal, in addition to existing `../` and symlink-directory rejection tests. CI execution and broader archive-bomb/corrupt/encrypted/low-storage coverage remain pending.
- Required fix: harden extraction and conflict resolution; verify partial outputs are deleted on failure.
- Acceptance: traversal, symlink, archive-bomb, corrupt/password-protected, duplicate-name and low-storage tests.
- Implementation slice A (Jaafar, 2026-12-29, pending CI): extraction preflights every entry path and declared size with overflow-checked totals before writing any byte; actual decompressed bytes must equal declared size per entry; output names are reserved exclusively with suffix retry; any failure deletes every file and directory the extraction created while leaving pre-existing content untouched. Hand-built ZIP fixtures cover duplicate names, hostile late entries, corrupt CRC late entries (extracted prefix removed), declared-size bombs/lies, truncation, and a highly compressible payload within absolute caps.
- Status: [~] PARTIAL — preflight, actual-size verification and partial-cleanup implemented pending CI; low-storage, real RAR/7z adversarial fixtures and filesystem symlink-race proof remain open.

### TD-022 — Arabic OCR is platform-limited and not integrated into scanned-PDF indexing
- Severity: MEDIUM
- Evidence: OCR implementation explicitly supports Android/iOS only, image input up to 20 MiB; it is not integrated into document reader/scanned-PDF indexing.
- Model evidence (CI #470): official Tesseract Arabic LSTM `ara.traineddata` from `tesseract-ocr/tessdata_fast`, pinned upstream commit `87416418657359cb625c412a48b6e1d6d41c29bd`, Apache-2.0 license, is bundled. A Flutter asset-bundle test loads the 1,432,056-byte model asset.
- Still open: no native Tesseract engine load/accuracy/latency corpus run on real Android/iOS devices; no scanned-PDF indexing. No face detector/embedding, Whisper, MobileCLIP or Arabic semantic embedding model weights are bundled; see `docs/LOCAL_MODEL_INVENTORY.md`.
- Required fix: clear capability labels; add PDF OCR/indexing only if implemented and supported; handle RTL/layout/confidence and large files.
- Acceptance: Arabic fixtures, mixed Arabic/English, rotated/low-quality scans, PDF pages and offline verification with CER/WER and device latency/RAM metrics.
- Status: [~] PARTIAL — a named, licensed Arabic OCR model is bundled and asset-loaded in CI; native accuracy/performance and PDF integration remain open.

### TD-023 — Phone migration cannot copy all private app/message data
- Severity: MEDIUM
- Evidence: platform contract recognizes OS sandbox restrictions and supported export/root limitations.
- Required fix: guided category preview and explicit exclusions; never imply private app data or messaging databases are clonable without supported OS export.
- Acceptance: Android/iOS migration matrix and tests per category.
- Implementation slice (Jaafar, 2026-12-29, pending CI): migration categories and sandbox exclusions published in `docs/CAPABILITY_HONESTY_MATRIX.md`; blueprint WhatsApp-database and "all features 100%" claims removed; clone screen already discloses the sandbox limit before transfer. Per-category Android/iOS device tests remain outstanding.
- Status: [~] PARTIAL — honest migration matrix published; device acceptance remains open.

### TD-024 — Trusted auto-accept is not backed by verified peer identity
- Receive-path audit (2026-12-28): /api/turbodrop/session-start and /api/turbodrop/upload-chunk are behind the shared session-token authorization gate; new integration assertions reject both routes without the bearer token. Discovery endpoints remain intentionally unauthenticated and do not authorize receiving. A valid session token still represents a bearer session, not a persisted cryptographic peer identity, and there is no per-session trust approval/revocation lifecycle; this remains partial.
- Severity: HIGH
- Evidence (rechecked 2026-12-28): `lib/state/app_controller.dart` initializes `_trustedAutoAccept = false`; `setTrustedAutoAccept` unconditionally keeps it false. The prior statement that it defaults to true was stale. Full enforcement at every receive/approval entry point has not been proven.
- Mitigation: default is fail-closed; setter refuses to enable auto-accept; settings switch is disabled and explains the security limitation.
- Required fix: implement cryptographic peer identity, secure key persistence, expiry/revocation and bind every receive path to verified identity; otherwise keep the feature unavailable.
- Acceptance: untrusted peer, spoofed name/IP, expired trust, revoked trust, process restart and device tests.
- Additional evidence (CI #470): persistent Ed25519 peer trust/revocation and signed X25519 transcript primitives now have passing tests. They are not yet invoked by the receive authorization path; bearer session-token authorization remains the active transport gate.
- Status: [~] PARTIAL — fail-closed controller, receive-route bearer checks, persistent trust primitives and disabled auto-accept UI are committed; cryptographic identity enforcement on the live receive path and device tests remain open.

## External device-validation blockers — not closure evidence

- No physical Android devices, iPhone/iPad, test router/hotspot, SIM data counter, or packet-capture interface is attached to the current GitHub Actions execution. CI UDP QoS tests use loopback only; they do not represent Wi-Fi airtime, cellular routing, radio loss, or two-device behavior.
- The workflow currently builds Android, Web, Linux and Windows. It does not run an iOS/macOS device build or iOS Keychain/Safari integration test. iOS native telemetry source has been added but has not been compiled/run on a signed iOS device in this execution.
- Therefore, the following cannot honestly be marked accepted here: two-device TCP/UDP transfer, pcap proof of encrypted payloads, zero cellular bytes while transferring, Wi-Fi-only route enforcement under interface changes, thermal/battery behavior under sustained load, Android target API 36 device lifecycle, iOS Safari/Keychain behavior, and native OCR accuracy/latency.
- Required external evidence: attach two supported Android devices and one iOS device; run the acceptance matrix in `docs/ENGINEERING_MAP_40_RECONSTRUCTED.md`; capture both interfaces and OS cellular byte counters before/after; record device model/OS/build SHA, RTT/loss p50/p95, throughput, battery/thermal snapshots, and iOS logs. These are blockers, not passes.

## Platform, release and quality process

### TD-025 — iOS/macOS physical build and native behavior are not validated
- Severity: HIGH
- Evidence: current CI run has Android, Windows, Linux and Web jobs; no iOS/macOS build job appears in the run.
- Required fix: add macOS/iOS CI where feasible and validate real iPhone pairing, Safari bridge, permissions, background behavior and receive/send.
- Acceptance: signed/unsigned build checks as appropriate and physical iPhone/iPad test report.
- Status: [ ] OPEN

### TD-026 — Android target API 36 behavior is not device-validated
- Severity: HIGH
- Evidence: Gradle targetSdk is 36; CI compile does not prove Android 15/16 runtime permission, foreground-service or storage behavior.
- Required fix: validate supported Android API levels and OEM background/battery policies.
- Acceptance: physical-device matrix including Android 14/15/16 where available.
- Status: [ ] OPEN

### TD-027 — Signing identity continuity is not independently proven
- Severity: HIGH
- Evidence: CI runs apksigner verification and prints certificates, but workflow does not compare signer SHA-256 against a pinned expected fingerprint or previous official release.
- CI implementation update (commit `d3d12bb727adf57e287c7bec9798ec0a075110e9`): Android CI derives the expected SHA-256 certificate fingerprint from the decoded release keystore alias, compares every built APK signer, fails closed for missing/multiple/mismatched signers, and records APK SHA-256 checksums plus signer fingerprint as an artifact. This validates consistency with the configured CI keystore, not historical continuity with a previously approved public APK.
- CI failure and correction (2026-12-28): push and PR runs on `d174b1b` built all four Lite/Ultra APK variants, but the verifier failed because `apksigner --print-certs` emitted `V3.0 Signer: certificate SHA-256 digest`, not the only `Signer #N certificate SHA-256 digest` format originally parsed. The parser has been corrected to extract any certificate SHA-256 digest line, normalize and deduplicate fingerprints, and require exactly one unique signer matching the keystore. This correction remains unverified until the next CI run.
- Required fix: pin expected certificate fingerprint in protected configuration; compare every APK; verify key alias/rotation policy and reproducible artifact hashes.
- Acceptance: CI fails on wrong/debug/unexpected signer; compare APK cert fingerprint with last approved release.
- Status: [~] PARTIAL — CI signer-to-keystore comparison and APK checksums implemented; clean CI proof and comparison with a previously approved release certificate remain outstanding.

### TD-028 — APK artifacts exist, but no public/direct release was published
- Release safety hardening (2026-12-28): tag pushes may build artifacts but the publish job now requires a manual workflow dispatch on a tag with the explicit boolean approval input enabled. Automatic tag-triggered publishing is blocked by the workflow condition. A public release has not been created.
- Severity: MEDIUM
- Evidence: run 52188561115 produced Lite and Ultra APK artifacts; publish job was skipped because run was not a tag release. Artifacts expire on 2027-03-27.
- Required fix: after owner approval only, provide durable private/direct distribution or an approved GitHub release; verify APK download, checksum and signer. Do not auto-publish.
- Acceptance: download/install/upgrade test and durable link; no release without explicit approval.
- Status: [ ] OPEN

### TD-029 — CI workflow maintainability and diagnostics need restoration
- Workflow hardening (2026-12-28): Windows, Linux, and Web packaging now emit SHA-256 checksum files alongside their artifacts, and previously anonymous dependency/build steps receive descriptive names. A clean full CI run is still required.
- Severity: MEDIUM
- Evidence: current workflow runs correctly, but several steps are anonymous and prior descriptive labels/diagnostic steps were lost in the rewrite.
- Mitigation: restored descriptive names for analysis, tests, Linux/Web build and packaging steps. The remaining platform steps and artifact checksum/diagnostic coverage still need review.
- Required fix: restore meaningful step names throughout, add explicit artifact checksums and diagnostic output while preserving branch/PR triggers and no automatic public release.
- Acceptance: workflow review and a clean full CI run.
- Status: [~] PARTIAL — meaningful step names and Android signer/checksum artifacts are now present; broader per-platform diagnostics and a clean full CI run remain open.

### TD-030 — No single enforced quality gate / permanent defect ledger existed
- Severity: HIGH (process)
- Evidence: `docs/DEFECT_REGISTER.md`, `docs/QUALITY_GATE.md` and `.github/pull_request_template.md` exist on the hardening branch. Direct GitHub branch API inspection on 2026-12-28 returned `protected=false`, `protection.enabled=false`, and required status checks enforcement `off` with no contexts. Repository-level enforcement is therefore confirmed absent on this branch, not merely unverified.
- Required fix: maintain both documents; every issue gets root cause, files, severity, fix commit, test, CI run and device evidence. Reopened issues retain their original IDs.
- Acceptance: repository rules require the checklist/review and block closure without evidence; no duplicate rediscovery and no "complete" claim while critical/high issues remain open.
- Status: [~] PARTIAL — permanent register, quality-gate document and PR checklist template are committed; branch protection and required checks are confirmed disabled. Enabling repository rules requires repository administration access and remains outstanding.

## Previously reported fixes — track them, do not rediscover as new issues
These are not declared closed until their tests and evidence are attached to the final branch:
- Duplicate source-path deduplication and same-basename collision handling.
- Receive final-file commit before durable success receipt; rollback on receipt failure.
- Per-upload serialized chunk writes and byte accounting.
- Vault restore path sanitization, truncation checks, collision-safe naming and temp-file commit.
- Burn-after-view must not trigger on Range/seek; only a successful full-body GET is eligible.
- Query-token rejection on API routes and one-use browser download tickets.
- LAN listener binding to selected interface.
- 20 application-level lane cap and no invented link-speed estimate.
- ZIP extraction path/size/count defenses.

- Download-ticket refinement: the route audit confirmed one-use redemption on GET (`_downloadTickets.remove(ticket)`); HEAD reads without consuming. This corrects the earlier preliminary note that consumption had not yet been established. Replay/HEAD edge cases still need automated tests.

## Closure record
No defect is closed in the baseline review. Append evidence here when a defect is genuinely accepted:
| ID | Fix commit | Regression test(s) | CI run | Device evidence | Closed date |
|---|---|---|---|---|---|


## New owner-requested acceptance items — 2026-12-28
These IDs are additive. Preserve TD-001 through TD-030 unchanged; do not infer or renumber TD-031 through TD-034.

### TD-035 — Concurrent multi-recipient sending with isolated content and sessions
- Severity: HIGH
- Required behavior: one sender can deliver different selected payload sets to multiple peers concurrently; each peer has an independently authenticated encrypted session, independent cancellation/pause/progress controls, fair scheduling, and bounded resource use.
- Required fix: per-peer session key derivation and nonce/replay domains; recipient-specific manifests and authorization; weighted fair queueing with backpressure and cleanup on peer failure.
- Acceptance: three or more peers receive only their own byte-for-byte verified payloads; cross-recipient substitution, token/session reuse, replay, one-peer cancellation, starvation and one-peer disconnect are tested. Measure aggregate throughput, fairness, CPU/RAM/thermal and network impact.
- Implementation slice (commit pending CI): `lib/engine/multi_recipient_scheduler.dart` adds round-robin recipient chunk scheduling, per-peer session binding, session-sharing rejection and per-peer cancellation. Unit tests cover three recipients, content/session isolation at scheduler boundary, fairness, cancellation and concurrency caps. This is scheduling scaffolding only; cryptographic session establishment, encryption, transfer-engine integration and device performance acceptance remain open.
- Slice B (branch `jaafar/partials26-b`, pending CI): coordinator now tombstones session ownership for its lifetime — a cancelled/failed recipient's sessionId can never be adopted by another recipient and a recipient cannot swap sessions mid-transfer, checked before backpressure waits. New tests: mid-flight cancellation of one of three recipients (others byte-exact, no new chunk for the cancelled peer, queued chunks error), session-reuse-after-cancel rejection, capacity-waiter release on cancel, and small-recipient starvation bound. Still open: per-recipient different payload sets in the send UI (controller currently sends the same file set to all recipients), cryptographic session establishment/encryption integration, throughput/fairness/CPU/RAM/thermal device measurement.
- Status: [~] PARTIAL — scheduler primitive and unit tests added; integration, encrypted sessions, and CI/device evidence remain required.

### TD-036 — Natural-language local media search and correction learning
- Severity: HIGH
- Required behavior: offline Arabic/English natural-language queries (e.g. “صور الساحل”, “فرح محمد”, “عيد ميلاد مازن”), search, sorting and grouping across indexed media, with user corrections improving local results.
- Required fix: licensed on-device OCR/metadata/face models as applicable; encrypted index; explainable match reasons/confidence; correction feedback with undo, deletion and privacy controls. Do not infer identities from names alone.
- Acceptance: fixed multilingual fixture corpus, precision/recall and latency measurements, offline proof, correction-before/after ranking test, index encryption and deletion tests. If a model is unavailable/licensing is unclear, expose only deterministic supported search and label it honestly.
- Implementation slice: `lib/engine/local_media_search.dart` adds deterministic offline metadata search, Arabic normalization, relevance/date sorting, grouping and explicit user-correction boosts. Tests cover the three requested Arabic query examples and correction behavior. This is not semantic AI: OCR/face-model ingestion, encrypted persistent index, privacy/deletion controls and corpus precision/recall measurements are not implemented.
- Slice B (branch `jaafar/partials26-b`, pending CI): `lib/engine/encrypted_search_index_store.dart` persists the AES-256-GCM sealed Arabic index atomically (temp+flush+rename, size-bounded, wrong-key/corruption fail closed with the sealed file preserved, delete removes sealed+temp). Correction undo/clear and full privacy wipe added to `ArabicSearchIndex` (and undo/clear to `LocalMediaSearchIndex`); tests prove persistence across instances, no plaintext on disk, durable correction undo/wipe, and oversize refusal. Still open: wiring the store to a vault-session key in the app composition root, OCR/face-model ingestion into the index, corpus precision/recall and latency measurement, device acceptance.
- Status: [~] PARTIAL — metadata search primitive and tests added; local AI/model integration, encrypted persistence and device acceptance remain open.

### TD-037 — Full local file manager with storage map and reversible operations
- Severity: HIGH
- Required behavior: integrated file browsing and management, storage visualization, duplicate detection, and auditable undoable operations.
- Required fix: scoped permission handling; safe transactional move/copy/rename/delete-to-trash; content-hash duplicate detection; storage map with inaccessible areas explicitly marked; durable operation journal and conflict handling.
- Acceptance: low-storage, permission revocation, symlink/path traversal, duplicate collision, process-death rollback/recovery, undo expiry and large-directory performance tests on Android devices.
- Implementation slice: `lib/engine/file_operation_journal.dart` adds a root-scoped, durable rename journal with collision checks, path containment, symlink resolution and undo that refuses to overwrite a newly occupied original path. Tests cover persistence across reopen, undo, traversal, collision and conflict handling. Storage map, duplicate scanning, copy/delete-to-trash, bulk operations and UI remain unimplemented.
- Slice B (branch `jaafar/partials26-b`, pending CI): journal generalized to rename/copy/delete-to-trash over the same durable journal (legacy rename-only journals still load). Copy is SHA-256-verified before journaling and undo refuses a modified copy; trash moves into `.turbodrop-trash` with hash-checked restore; reserved journal/trash paths and root escapes are refused. `duplicateGroups()` groups by size then content hash (only same-size candidates hashed) and `storageMap()` reports totals, extension/top-folder slices, largest files, trash bytes, inaccessible count and scan truncation, all bounded by `maxFiles`. Tests cover copy/trash undo across reopen, modified-copy refusal, LIFO mixed undo, duplicate grouping, storage map and truncation. Still open: file-manager UI, scoped platform permissions, bulk operations, process-death/low-storage/permission-revocation device tests.
- Status: [~] PARTIAL — safe reversible rename foundation and tests added; full file manager and device acceptance remain open.

### TD-038 — Biometric/PIN protected send-and-receive vault with media isolation
- Severity: CRITICAL
- Required behavior: explicit secure send/receive staging protected by platform biometric and PIN fallback; vault content must not appear in public file collections, Android MediaStore/gallery, or audio libraries.
- Required fix: hardware-backed key wrapping where supported; authenticated encryption at rest and in transit; scoped private storage, MediaStore exclusion and no plaintext temp files; safe import/export with explicit user approval; robust lockout and key rotation.
- Acceptance: forensic filesystem/media-index checks, biometric cancellation/fallback, wrong-PIN/lockout across restart, backup/restore, rooted-device threat review and physical Android/iOS tests.
- Security mitigation (commit pending CI): disabled biometric-only unlock in `AppController`. The existing Vault key is PIN-derived and not wrapped by Android Keystore/iOS Keychain; an OS biometric prompt alone previously toggled the UI to unlocked while loading with the in-memory PIN, which is not a valid biometric key-unwrapping design. Regression test asserts the biometric path fails closed. Existing Android private app storage and `.nomedia` are present, and MediaStore/directory listing exclude the vault path, but hardware-backed key wrapping, full biometric+PIN integration, media-index forensic checks and iOS validation remain open.
- Slice B (branch `jaafar/partials26-b`, pending CI): `lib/engine/vault_media_isolation.dart` guarantees `.nomedia` in the vault root and every existing subdirectory, audits for plaintext media and missing markers, and fails closed when a marker path is blocked by a non-file entry. Wired into vault-engine initialize and `AppReceiveStorage.ensureVaultNomedia` (before any blob write). Listing-exclusion helpers (`isPathInsideVault`/`excludeVaultPaths`) keep vault paths out of library/gallery candidates; tests cover marker creation, plaintext detection, blocked-marker failure, and non-appearance in listings. Still open: hardware-backed key wrapping/biometric unlock integration, MediaStore forensic checks on physical Android/iOS, backup/restore and rooted-device review.
- Status: [~] PARTIAL — fail-closed biometric mitigation and regression test added; secure hardware key wrapping and full vault acceptance remain open.

### TD-039 — Measured adaptive compression before transfer
- Severity: HIGH
- Required behavior: optional compression levels, preview of expected output size and estimated duration, and per-file measured ratio before sending.
- Required fix: type-aware codecs with lossless default; never recompress already-compressed media without explicit lossy consent; bounded CPU/RAM/temp storage; cancellation and original preservation.
- Acceptance: representative document/image/audio/video/archive corpus; report original/compressed bytes, ratio, wall time, CPU/RAM and quality/integrity; verify round-trip hashes for lossless modes and clear warnings for lossy modes.
- Implementation slice: `lib/engine/smart_compression.dart` adds measured lossless GZip preview for generic bytes, preserves originals when output is not smaller, bypasses known pre-compressed formats, validates levels, and estimates transfer time only when a link rate is supplied. Tests cover byte-exact round-trip and measured size. This is not universal multimedia transcoding or a corpus-wide best-compression guarantee.
- Slice B (branch `jaafar/partials26-b`, pending CI): `CompressionBenchmark` runs a deterministic representative corpus (Arabic/English text, JSON, CSV, log, code, patterned/random binary, pre-compressed jpg/mp4/zip, empty/tiny) through the lossless engine, restores every entry and verifies SHA-256 round-trip equality (mismatch throws), and reports per-entry/total bytes, ratio and wall time. Entry-count/per-entry/total byte limits skip oversize entries with recorded reasons. `SmartCompressionEngine.restore` added. Still open: UI preview wiring, type-aware/media codecs, lossy-consent flow, CPU/RAM/temp-storage measurement on devices.
- Status: [~] PARTIAL — lossless generic compression primitive and tests added; media codecs, broad corpus benchmarks, UI preview and device performance remain open.


### TD-040 — Five approved adaptive visual themes
- Scope: Turbo Night, Nile Sands, Hamza Rocket, Crystal Glass and Focus, each with true light and dark palettes, live theme switching and persisted preference.
- Implementation: `lib/core/themes.dart`, `lib/state/app_controller.dart`, `lib/screens/settings_screen.dart`; five acceptance tests in `test/turbo_themes_test.dart` cover all ten palette variants, stable identities, focus typography, live switching, and preference restoration after controller recreation. Theme loading now runs even when the transfer server is disabled.
- Acceptance still required: CI on this commit, screenshot/golden review on target form factors, and manual contrast/accessibility review. Crystal uses translucent surfaces; no blur/backdrop-filter is claimed. Rocket launch-stage motif is represented in the theme selector; app-wide animated speed telemetry is not claimed.
- Slice B (branch `jaafar/partials26-b`, pending CI): computed WCAG 2.x contrast tests for all ten variants (translucent Crystal surfaces composited over background): textPrimary/textSecondary vs background/surface/elevated, onPrimary/primary, primary vs background/surface, danger/success vs surface and onError/danger all >= 4.5:1, secondary >= 3:1. Several light-variant colors (and dark danger where needed) were adjusted to actually pass; `onError` now pairs dark text on dark variants. Still open: screenshot/golden review on target form factors and manual accessibility review on devices.
- Status: [~] PARTIAL — implementation and five tests added; screenshot/device acceptance pending.


## Independent audit — Jaafar branch head 88fb1ae (2026-12-28)

This section is an audit snapshot, not a closure claim. The Jaafar branch head reviewed was `88fb1ae2dde7e4813ac0a7df9a61e9692dbbf662`. GitHub Actions Run #646 (push) and Run #647 (pull_request) both completed successfully on this head. These green runs establish the workflow result for this commit; they do not independently establish the T1–T7 security, transport, device, or model-runtime acceptance criteria below. Keep the current ledger count at **10 OPEN, 26 PARTIAL, 0 CLOSED** until item-specific evidence justifies a change.

### Findings requiring implementation and item-specific verification

- **T1 — Guard/pipeline wiring:** `AppController.attachTransferPipeline` is an optional attachment point; the reviewed controller code does not establish a production composition root that attaches it. `TransferPipeline` documents that its current engine adapter reports envelope delivery as unverified and does not advance receiver-verified block state. Do not claim the guard is protecting production transfers until the real app path is wired and tested.
- **T2 — Single network teardown path:** No verified evidence in this audit establishes one idempotent cleanup owner covering success, error, cancellation, peer loss, and lifecycle destruction. Keep open/partial pending call-site inventory and lifecycle tests.
- **T3 / TD-002 — QR, Safari, and session-ticket transport:** The register's prior audit records a remaining bearer-ticket-over-HTTP exposure and raw HTTP chunk paths. A one-use ticket or HttpOnly cookie alone does not provide transport confidentiality or device-bound mutual authentication. Require TLS/WSS (or an equivalently authenticated encrypted channel) end-to-end for native and Safari lanes, plus replay/MITM/downgrade tests and packet capture.
- **T4 — Small-file request limits:** Update (2026-12-29, integrated merge): bounded batching is implemented and regression-tested — at most 64 files / 4 MiB per batch request, one session + one batch-status resume check per 8,192 files, per-file results so one failure never fails its mates, and a 5,000-file simulation completing in 82 requests with a no-resend resume (`test/small_file_batch_test.dart`). Bodies are AEAD-sealed for native and browser senders; plaintext batch requests are rejected (HTTP 426). Still not proven: real two-device 5,000-file transfer, thermal/battery behaviour, and behaviour on lossy Wi-Fi; T4 therefore remains PARTIAL, not closed.
- **T5 — FileProvider scope:** At this head, `android/app/src/main/res/xml/file_paths.xml` still grants `external-path path="."` and `root-path path="."`. These broad roots must be removed only after every provider URI producer is migrated to narrow app-owned staging/cache paths and sharing tests pass.
- **T6 — Least-privilege permissions:** The reviewed Android manifest still declares broad storage access (`MANAGE_EXTERNAL_STORAGE`, `QUERY_ALL_PACKAGES`, media/storage permissions) and contacts access. Remove only after mapping each permission to a user-visible feature and validating denial/revocation and supported Android versions.
- **T7 — Streaming:** `TransferPipeline.sendFile` currently reads the complete source using `File.readAsBytes()`; `DeltaBlocks` is documented as in-memory. Large-file streaming, bounded memory, cancellation, resume, and integrity tests remain required.
- **SHAREit parity / hotspot:** Keep TurboDrop's own hotspot path as a distinct product requirement; do not silently remove it while adding SHAREit-style receiving, QR, device discovery, progress, and app-sharing workflows. Verify each flow as an actual transfer rather than a screen-only feature.
- **Local models:** A model is not accepted by display name or file presence. Record exact upstream source/revision, license, SHA-256, runtime compatibility, and a successful offline inference test on target hardware for each model independently.

No defect status is changed by this audit section. The five theme names are present in `lib/core/themes.dart`, but name presence alone does not prove UI wiring or theme behavior. The reconstructed 40-point map remains explicitly reconstructed, not the missing original map.
