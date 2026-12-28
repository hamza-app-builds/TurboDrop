# TurboDrop Engineering Coverage Map — Reconstructed, Not Original

**Important provenance note (2026-12-28):** The original 40-point engineering map referenced in the handoff was not present in the repository tree or the searchable project files available for this review. This document is therefore a transparent *coverage reconstruction*, not a recovered copy of that original map. It does not claim that the original wording, order, or scope has been reproduced. The first 36 entries map one-to-one to the 36 existing defect-register IDs; entries 37–40 are cross-cutting acceptance gates already required by `docs/QUALITY_GATE.md`, not newly invented product features or new defect IDs.

## A. Defect-register coverage (36 points)

| # | Existing ID | Registered scope | Current register status |
|---:|---|---|---|
| 1 | TD-001 | Authenticated end-to-end encryption for transfer payloads | PARTIAL |
| 2 | TD-002 | Remove global Android cleartext HTTP allowance and migrate transport | PARTIAL |
| 3 | TD-003 | One-use QR pairing ticket; no reusable session token in QR | PARTIAL |
| 4 | TD-004 | Persistent trusted-peer cryptographic identity and secure key storage | PARTIAL |
| 5 | TD-005 | Android permissions: least privilege, consent, denial/revocation | PARTIAL |
| 6 | TD-006 | Vault key protection bound to Android Keystore / iOS Keychain | PARTIAL |
| 7 | TD-007 | Persisted Vault failed-attempt lockout | PARTIAL |
| 8 | TD-008 | Session credentials, QR and local HTTP endpoint threat review | PARTIAL |
| 9 | TD-009 | Modern Android foreground-service lifecycle and recovery | PARTIAL |
| 10 | TD-010 | Live telemetry for adaptive QoS | PARTIAL |
| 11 | TD-011 | Web Drop/Safari concurrency consistent with lane policy | PARTIAL |
| 12 | TD-012 | Honest distinction between application lanes and physical radio channels | OPEN |
| 13 | TD-013 | Resume after process death/reboot with peer re-authentication | OPEN |
| 14 | TD-014 | Multi-lane chunk accounting and write-serialization race proof | PARTIAL |
| 15 | TD-015 | Duplicate names, receive receipts and Vault restore regression proof | PARTIAL |
| 16 | TD-016 | Complete, validated face-recognition model and workflow | OPEN |
| 17 | TD-017 | Face grouping review controls and private cache | OPEN |
| 18 | TD-018 | Correct AI capability labels; no heuristic/telemetry overclaims | OPEN |
| 19 | TD-019 | Document reader format support accurately scoped | OPEN |
| 20 | TD-020 | RAR creation capability disclosure / supported archive behavior | PARTIAL |
| 21 | TD-021 | Adversarial archive security and compatibility validation | PARTIAL |
| 22 | TD-022 | Arabic OCR and scanned-PDF indexing integration | PARTIAL |
| 23 | TD-023 | Honest limits on phone migration and private app/message data | OPEN |
| 24 | TD-024 | Trusted auto-accept backed by verified persistent peer identity | PARTIAL |
| 25 | TD-025 | iOS/macOS builds and native behavior validation | OPEN |
| 26 | TD-026 | Android API 36 physical-device validation | OPEN |
| 27 | TD-027 | Independent signing-identity continuity proof | PARTIAL |
| 28 | TD-028 | Direct/public release artifact state and release controls | OPEN |
| 29 | TD-029 | CI workflow diagnostics and maintainability | PARTIAL |
| 30 | TD-030 | Enforced quality gate and permanent defect ledger | PARTIAL |
| 31 | TD-035 | Concurrent multi-recipient sending with isolated content and sessions | PARTIAL |
| 32 | TD-036 | Natural-language local media search and correction learning | PARTIAL |
| 33 | TD-037 | Full local file manager, storage map and reversible operations | PARTIAL |
| 34 | TD-038 | Biometric/PIN send-and-receive Vault with media isolation | PARTIAL |
| 35 | TD-039 | Measured adaptive compression before transfer | PARTIAL |
| 36 | TD-040 | Five adaptive visual themes and accessibility review | PARTIAL |

The source register contains TD-001..TD-030 and TD-035..TD-040. No TD-031..TD-034 IDs were found in the register; this reconstruction deliberately does not fabricate them.

## B. Cross-cutting acceptance gates (4 points)

These are release/verification gates drawn from `docs/QUALITY_GATE.md`. They do not create additional TD IDs.

| # | Gate | Required evidence | Current limitation |
|---:|---|---|---|
| 37 | Physical-device lifecycle and network validation | Android install/upgrade; foreground/background, screen-off, process death, Wi-Fi/cellular switching, resume, storage-full and battery-saver tests | No physical-device test evidence is available in this repository review |
| 38 | Two-device end-to-end transport validation | Real two-device transfers; authenticated identity; packet capture; tamper/replay/wrong-peer/downgrade rejection; byte-for-byte integrity | CI loopback/fake peers are not a substitute for two independent physical devices or packet capture |
| 39 | Local model provenance and inference | Exact model name, pinned source revision, license, SHA-256, offline runtime inference, accuracy and latency on target devices | Arabic Tesseract LSTM asset is present; runtime model-load checksum, OCR corpus accuracy and physical-device latency are not yet evidenced. Face/embedding/speech/semantic models are not verified as bundled |
| 40 | Build, signing and release provenance | Green CI on the latest head; all platform artifacts; signer fingerprint compared with an independently approved prior identity; install/upgrade evidence; no release without approval | A successful workflow run alone does not prove historical signer continuity or physical install/upgrade acceptance |

## C. Rules for using this map

1. Keep the original defect IDs as the authoritative implementation ledger; this map is an index only.
2. Never mark an item CLOSED because code exists or a unit test passes. Require the defect-register closure criteria and any device/network evidence applicable to that item.
3. If the original 40-point source map is later recovered, compare it point-by-point and replace this reconstruction only after preserving its provenance and mapping differences explicitly.
4. Keep externally blocked evidence OPEN/PARTIAL and record the exact missing device, network capture, model artifact, or administrative permission. Do not convert an unavailable test into a pass.


## Jaafar implementation audit overlay — 2026-12-28

Reviewed source head before this documentation overlay: `88fb1ae2dde7e4813ac0a7df9a61e9692dbbf662` (Runs #646 push and #647 pull_request green). The overlay does not alter any point's status and does not claim the original 40-point map was recovered.

| Gate / point | Evidence observed | Acceptance still missing |
|---|---|---|
| T1 / points 1, 8, 14 | Guard and pipeline types exist; controller exposes optional pipeline attachment | Production composition-root wiring; receiver-side AEAD/hash verification; real path binding and measured counters |
| T2 / points 9, 13 | Lifecycle code exists in platform layers | One idempotent teardown path and tests for all terminal events and process/network transitions |
| T3 / TD-002 / points 2, 3, 8 | One-use QR ticket work is documented in prior register entries | Encrypted authenticated transport for Android and Safari; ticket/device binding; MITM, replay, downgrade and packet-capture proof |
| T4 / points 10, 14, 35 | Rate-limit/retry components exist | Bounded batching/backpressure and high-cardinality small-file regression (including 5,000 files) |
| T5 / points 5, 37 | FileProvider configured | Remove broad root/external roots after producer migration; test URI grants and share/receive flows |
| T6 / point 5 | Manifest declares broad storage/package/contact permissions | Feature-to-permission inventory, least-privilege migration, denial/revocation tests on supported API levels |
| T7 / points 1, 14, 38 | Delta block pipeline exists | Streaming manifest/block source, bounded-memory large-file test, receiver verification and cancellation/resume proof |
| SHAREit parity | Product requirement includes device discovery, QR and TurboDrop hotspot | End-to-end sender/receiver flows, app APK sharing, preflight space check, verified resume, timer cleanup, real two-device acceptance |
| Local models / point 39 | Tesseract Arabic asset is referenced by prior audit | Per-model provenance, license, pinned revision, SHA-256, offline runtime inference and target-device measurements |
| Themes / point 40 | Five theme identifiers exist in `lib/core/themes.dart` | UI selection/persistence wiring, every screen's theme application, accessibility and regression tests |

**Status rule:** retain 10 OPEN / 26 PARTIAL / 0 CLOSED. A green CI run on a documentation-only overlay does not close implementation points; only item-specific tests and required device/network/model evidence can do so.
