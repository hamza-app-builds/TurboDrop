# Feature Acceptance Contract (Mandatory)

This contract applies to every user-visible feature and every defect fix in this repository.

## Completion definition
1. **User entry point:** the user can reach and operate it from the real product UI; controls are not decorative or disconnected.
2. **Real execution path:** the UI invokes the production engine/service and performs the intended work on real inputs. A class, protocol primitive, demo screen, fake result, mock, static check, or placeholder does not satisfy this.
3. **End-to-end integration:** the full path from user action through validation, execution, persistence/network/native boundary, result, and UI feedback is connected. A standalone protocol or algorithm remains **PARTIAL** until integrated into the real user flow.
4. **Failure behavior:** errors, permission denial/revocation, cancellation, timeout, retries, duplicate actions, process interruption, and recovery are handled where applicable.
5. **Automated tests:** unit tests for invariants plus integration/widget/instrumented tests exercise the real composition and assert observable outcomes.
6. **Device acceptance:** Android/iOS APIs, networking, background execution, storage, sensors, thermal/battery, media, or cryptography require physical-device or explicitly equivalent native integration evidence, with tested OS/device matrix.
7. **Evidence:** link commit, exact CI run/jobs, test names/results, artifact hashes, and device measurements.
8. **Truthful UX/docs:** UI and docs describe only what works. Unsupported paths are disabled or clearly labelled unavailable.

## Status rules
- **OPEN:** no working implementation or no meaningful evidence.
- **PARTIAL:** some code or isolated tests exist, but one or more completion conditions are unmet.
- **CLOSED:** every applicable condition is proven.
- Never promote status because a screen, setting, protocol class, dependency, model name, or build artifact exists.
- Compilation, static checks, unit tests alone, or unrelated green CI are not feature acceptance.

## Local model inventory and release policy
Every model needs exact name/version/task; publisher/source URL and immutable revision; license file and distribution/modification review; bundled path, byte size, SHA-256, ABI/runtime and edition; production inference path; labelled evaluation set and task-specific accuracy; p50/p95 latency and memory on named physical devices; offline proof; and model-load/inference failure handling.
A model is **BUNDLED + ACTIVE** only when its bytes are in the shipped package, checksum verified, loaded by production runtime, and exercised by a real user flow. SDK availability, package dependency, model download instructions, or a manifest string do not count. Never claim accuracy or speed without benchmark evidence.

## Required report per release
Per feature: stable ID, UI route, engine entry point, persistence/native/network path, tests, exact CI run, device evidence, status, and remaining limitation. Preserve existing defect IDs.