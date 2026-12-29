# TurboDrop Next-Generation UX, Turbo Modes & Trusted Pairing

Status: implementation specification for the next development phase.
Target: Android-first validation, while preserving existing cross-platform behavior.
This document does not claim that the features below are implemented.

## Product direction

TurboDrop should feel like a polished file-transfer and file-management product, not a screen full of technical switches. The primary journey is: choose content first, choose a nearby device, authenticate once on first use, then transfer directly on later visits when the previously trusted device is available.

## 1. Home and content-first journey

- Put Send and Receive as the two dominant actions.
- Make file selection the first step for Send. Support photos, videos, audio, documents, APKs, folders and multi-select.
- Receive should start discoverability immediately and show the local device identity/status.
- Keep advanced tools (archive, document reader, OCR, vault, cleanup, settings) in a separate File Center / Tools area.
- Use a coherent theme system with dark graphite/navy surfaces, vivid electric blue or violet actions, and restrained success green. Provide light and dark themes, accessible contrast, reduced-motion support, and user-selectable accent palettes.
- Avoid copying competitor logos, exact screen layouts, icons, or proprietary visual assets. Use familiar transfer conventions with TurboDrop's own design language.

## 2. Transfer screen contract

The pinned overall progress area must show:
- transferred bytes / total bytes and remaining bytes;
- overall percentage and a clear progress bar;
- live aggregate throughput, sampled over a rolling window;
- estimated time remaining only when enough valid speed samples exist; otherwise show “calculating”;
- completed / total file count;
- explicit active mode label directly under the bar: “Turbo Plus” or “Turbo Standard”;
- pause/resume and cancel controls with confirmation where needed.

Below it, show every selected item, including folder contents expanded into individual files when a manifest is available. Each row shows type icon/thumbnail, name, size, per-file progress, status (queued/transferring/verifying/completed/failed), and actionable retry/open controls. A folder summary may group children, but must not hide the individual file progress.

ETA must be calculated from remaining bytes divided by a smoothed, recent aggregate throughput. Suppress ETA during discovery, authentication, pauses, zero/unstable speed, or when the estimate is not meaningful. Do not invent an ETA.

## 3. Turbo modes

### Turbo Standard
Balanced defaults, moderate concurrency, thermal/battery-aware behavior and good coexistence with ordinary internet traffic.

### Turbo Plus
User-selectable maximum-performance profile. It requests the best safe settings supported by both devices and the active link. It must not blindly force a fixed number of streams. Negotiate:
- device CPU, memory and thermal state where available;
- network type, link quality and measured throughput;
- receiver write speed and available storage;
- protocol limits and peer-advertised concurrency;
- adaptive chunk size and concurrency with backoff on congestion/errors.

Show the selected mode and actual negotiated settings. If Turbo Plus cannot be sustained, explain the fallback and retain user control. Never promise a universal speed or claim it beats every competitor without reproducible benchmarks.

## 4. TurboLink trusted pairing

Goal: first-time pairing is simple; later sessions reconnect without rescanning while preserving strong authentication.

First-time flow:
1. Both devices open TurboDrop. Sender chooses content first; receiver opens Receive.
2. Discover peers on the same LAN/hotspot. QR is a fallback bootstrap, not a required step for every transfer.
3. QR payload contains a short-lived pairing challenge and public-key/bootstrap information only. Never embed a reusable long-term secret or Wi-Fi password in a permanent QR.
4. Both devices display peer name and a short authentication fingerprint. User confirms once on both ends (or scans the receiver's challenge).
5. Exchange device public keys and establish a mutually authenticated encrypted channel. Persist only protected identity/key material using platform secure storage (Android Keystore / iOS Keychain); do not store raw reusable bearer tokens in SharedPreferences.
6. Save trust record with peer identity, key fingerprint, creation/last-used time, expiry policy and revocation state.

Returning flow:
- Discover a previously trusted peer and verify its cryptographic identity.
- Establish a fresh ephemeral session key for every transfer; do not reuse old session tokens.
- If the peer identity and trust record validate, connect directly without another QR scan.
- Default trust duration: 30 days, configurable to longer/indefinite only with explicit user choice. Expired trust can be renewed with one confirmation.
- Revoke / forget device must invalidate the local trust record immediately; provide a “trusted devices” management screen.
- If keys change, device is reset, identity is ambiguous, or network discovery is suspicious, stop and require re-pairing. Never silently trust a same-name device.

QR direction must be unambiguous and role-checked. A sender must not accept a sender-role QR as a receiver endpoint. QR scan success is not authentication success. Do not play a success sound or show “connected” until challenge-response and peer confirmation complete.

## 5. Reliability and protocol states

Use an explicit state machine:
idle -> selecting -> discovering -> pairing (first-time only) / authenticating (trusted peer) -> connected -> manifest exchange -> transferring -> verifying -> completed.
Failure states must identify timeout, wrong QR role, invalid challenge, peer identity mismatch, permission issue, network unreachable, insufficient storage, checksum mismatch and remote rejection.

Both devices must receive the same session ID and manifest. Receiver UI should open only after a valid incoming session event, not merely because a QR was scanned. Sender must wait for an authenticated receiver acknowledgement before uploading. Never treat a scanner beep as success.

## 6. File management differentiators

Prioritize features that can be implemented and validated locally:
- unified File Center with category filters, search, sorting, recents and storage usage;
- safe archive manager with preview/list-before-extract, path traversal protection and clear RAR-create limitations;
- duplicate finder using content hashes, with review before deletion;
- smart cleanup recommendations that never delete without user confirmation;
- batch rename and move/copy operations;
- transfer history with retry, resend and integrity status;
- trusted-device manager and per-device transfer permissions;
- optional private vault with platform-backed encryption and recovery warnings;
- offline-first indexing and local OCR where supported.

AI features must remain on-device when feasible, explain what data is processed, and be optional. No cloud upload by default.

## 7. Performance engineering and acceptance benchmarks

Measure on physical devices, not emulator-only:
- cold start and warm start;
- peer discovery time;
- first-time pairing time and trusted reconnect time;
- throughput for one large file and batches of many small files;
- CPU, memory, battery, thermal throttling and receiver write speed;
- foreground internet latency while transfer is active;
- packet loss, disconnect recovery and checksum correctness.

Run repeatable tests on 2.4 GHz Wi-Fi, 5 GHz Wi-Fi, phone hotspot and mixed device capability. Compare with baseline and competitors under the same devices, network, file set and conditions. Report median and p95, not one best run.

Acceptance gates:
- no false “connected” state after QR scan alone;
- wrong-role QR rejected with a clear message;
- first-time pairing works both scan directions;
- trusted peer reconnect succeeds without QR and rejects changed identity;
- revoke/expiry forces re-authentication;
- sender and receiver agree on manifest and final byte counts;
- every file reaches completed only after integrity verification;
- ETA is hidden until reliable and converges as throughput stabilizes;
- internet remains usable and adaptive concurrency backs off under congestion;
- no file loss or silent overwrite on retry.

## 8. Delivery sequence

A. Fix QR role validation, session handshake and receiver-side session opening.
B. Add explicit transfer state machine and structured diagnostics.
C. Implement trusted device identity, secure key storage and 30-day trust policy.
D. Redesign content-first home, pairing screen and transfer progress UI.
E. Add Turbo Plus negotiation and adaptive performance controller.
F. Add File Center differentiators and device-level regression/benchmark suite.

Each phase must build, pass automated tests and be validated on two physical devices before being called complete.
