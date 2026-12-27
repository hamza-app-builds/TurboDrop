# TurboDrop — unified feature delivery and acceptance plan

This is the implementation contract for the requested full feature set. It is
not a claim that every feature is already implemented. Features move to
"complete" only after code, platform integration, tests, and device validation.

## 1. Transfer priority and lanes

User controls:
- Priority: **Transfer first**, **Balanced**, **Internet first**.
- Lanes: **Auto**, 4, 8, 12, 16, or 20.
- Auto negotiates the weaker sender/receiver capability.
- The selected value is a maximum, not a promise of throughput.

The first pure policy implementation lives in
`lib/engine/transfer_policy.dart`. It applies peer/profile caps and backs off
for packet loss, high RTT, and thermal pressure. The transport must consume
`TransferPolicyDecision.applicationLanes` before this feature is considered
integrated. It must not continue using `SpeedProfile.maxStreams` as the sole
concurrency source.

**Important physical limit:** on the same Wi-Fi/router, TurboDrop and internet
traffic share airtime, radio scheduling, and router capacity. No app can promise
zero impact. Internet-first must reduce concurrency and pause/back off when
congestion is observed; balanced is the default. Never run continuous speed
tests. Measure only lightweight transfer/network telemetry and disclose when
metrics are unavailable.

## 2. Built-in file center

A single file center should provide:
- In-app reader: PDF; DOCX, XLSX, PPTX; TXT, Markdown, CSV, RTF; images;
  common audio/video preview; and safe source/metadata view for unknown formats.
- Document text extraction/OCR with on-device processing where supported.
- Search, recent files, bookmarks, share, print/export where platform APIs allow.
- Clear per-format capability matrix and a safe external-open fallback.
- Large-file streaming/page rendering; do not load whole documents into RAM.
- Sandboxed parsing, file-size limits, malformed-file handling, and no execution
  of embedded macros, scripts, or active content.

"All formats" cannot honestly mean every proprietary or damaged format. Show
supported formats explicitly, and offer an external-app fallback for unsupported
ones. Office preview must not silently modify originals.

## 3. Archive manager (ZIP / RAR / other archives)

- ZIP: create, list, extract selected entries, extract all, password-protected
  archive support only where the chosen library supports it, progress, cancel,
  and integrity/error reporting.
- RAR: prioritize extraction and listing; creating native RAR archives is not
  generally available in open-source libraries and must not be represented as
  supported unless a properly licensed implementation is integrated.
- Evaluate 7z/TAR/GZ only after ZIP/RAR security and compatibility tests.
- Defend against path traversal, absolute paths, symlinks, archive bombs,
  excessive nesting, duplicate names, and disk exhaustion.
- Extract to a user-selected destination; preview contents before extraction.
- Never overwrite existing files silently. Use a conflict-resolution screen.

## 4. AI photo intelligence

- On-device face detection plus a licensed face-embedding model (detection alone
  cannot group the same person).
- Cluster into unnamed groups ("Person 1", etc.); user can rename, merge, split,
  exclude, and select a group to transfer.
- A photo with multiple faces may belong to multiple groups, but transfer its
  bytes only once.
- No face images or embeddings uploaded to a cloud service by default.
- Cache embeddings by content hash and model version; allow deletion of all
  derived face data. No identity inference, sensitive-attribute inference, or
  public-figure identification.
- Test false merges/splits and precision/recall on varied lighting, angles,
  occlusion, and low-quality photos before release.

### Face grouping core progress

- Added a deterministic centroid-based embedding clusterer in
  `lib/engine/face_embedding_clusterer.dart`.
- It keeps photos containing different detected people in separate groups,
  allows a group photo to belong to multiple people groups, and exposes unique
  media IDs so transfer can send a photo only once.
- It rejects invalid vectors, mismatched model dimensions, invalid thresholds,
  and ambiguous matches rather than forcing a potentially incorrect merge.
- This is the clustering core only. The audited on-device detector/embedding
  model, media-library scan, encrypted local embedding cache, user review
  controls (rename/merge/split/exclude), cancellation/resume, and device
  accuracy evaluation are not yet integrated. No face recognition feature is
  advertised as complete until those pieces are present.

## 5. AI visual search and documents

- On-device image search by object/scene descriptions only where a local model
  is available and licensed.
- OCR for scanned PDFs and images; language selection and confidence display.
- Search indexes are local, rebuildable, and deletable.
- OCR/search must never transmit user files without explicit consent.

## 6. Duplicate detection and smart cleanup

- Fast size/name candidate filtering followed by SHA-256 content verification.
- Similar-photo detection is separate from exact duplicate detection and must
  show a review screen; never delete automatically.
- Explain reclaimable space and preserve at least one copy.
- Exclude vault contents unless explicitly unlocked and selected.

## 7. Multi-device transfer and migration

- Multi-recipient session manifests, per-peer progress, independent retry, and
  deduplicated source reads.
- Old-phone-to-new-phone guided migration with category preview, permission
  explanation, size estimate, and a resumable manifest.
- Be explicit about OS sandbox limits: private app data and some messaging
  databases cannot be copied by an ordinary app without supported export/root.
- Cross-platform iPhone support must use a real iOS share extension/native
  receiver or clearly labelled Safari bridge capabilities; do not imply parity
  where platform APIs do not allow it.

## 8. Resume, scheduling, and device radar

- Persist transfer manifest, chunk boundaries, peer/session identity, and
  verified chunk hashes safely; resume only after re-authenticating the peer.
- Recover after process death/reboot where OS background execution permits;
  surface when the OS has stopped the task.
- Scheduler supports Wi-Fi-only, charging-only, time window, and user pause.
- Device radar displays only actually discovered peers, authenticated through
  QR pairing and one-time session approval. Never trust a device based on name
  or IP alone.

## 9. Private vault and people albums

- Existing encrypted vault format requires migration before any format/PIN
  change. Do not silently rewrite user vault data.
- Local biometric/PIN gate, anti-screenshot where supported, export/delete
  controls, and clear recovery limitations.
- Person albums may be vaulted only after user review; no automatic hiding.

## 10. Validation and release gates

Each platform needs automated tests plus physical-device validation:
- Reader: representative fixtures per format, corrupted files, large files,
  memory pressure, malicious documents, and unsupported-format fallback.
- Archives: traversal, archive bombs, encrypted archives, corrupt archives,
  duplicate names, and insufficient disk space.
- Transfer: 4/8/12/16/20 and Auto across weak/strong peers; concurrent internet
  video/download tests; RTT p50/p95, loss, throughput, temperature, and battery.
- AI: airplane-mode proof, deletion proof, false-merge/split review, low-memory
  device tests, and licensed-model inventory.
- Migration/resume: process kill, app restart, peer disconnect, storage full,
  and partial corruption.
- iOS: real device build, send/receive, background behavior, and QR pairing.

Do not release a feature based only on a visible button, mock data, a successful
compile, or a document describing the feature. Keep the development branch and
draft PR isolated from main until the owner explicitly approves merge/release.


## 11. Current implementation status (2026-12-27)

Implemented in the development branch:
- Added `TransferPriority` (transfer-first, balanced, internet-first) and
  `TransferLaneSelection` (Auto, 4, 8, 12, 16, 20).
- Added a deterministic lane policy with peer/profile caps and optional RTT,
  packet-loss, and thermal-pressure inputs, plus unit tests.
- Added controls to the home screen and passed the selected effective lane
  count through the Dart facade into the native IO sender and receiver.
- The transport caps effective concurrency at 20 application-level requests.

Not yet complete:
- Transfer priority and lane selection are now persisted locally with
  SharedPreferences and restored during controller startup. If local
  preferences are unavailable, the app safely falls back to Balanced + Auto.
- The current controller supplies peer-advertised stream capability and an
  estimated link rate, but does not yet feed live RTT, packet-loss, or thermal
  telemetry into the policy.
- Web Drop/Safari upload still has its separate browser-side concurrency path;
  it is not yet governed by this preference control.
- Added a File Center tab and integrated the MIT-licensed Document Viewer Plus
  reader for PDF, DOC/DOCX, PPT/PPTX, XLS/XLSX, CSV, TXT and Markdown. Added
  a separate local image viewer for JPG/JPEG/PNG/WebP/GIF/BMP with zoom. It can
  open locally picked documents and transferred documents. It is not a promise
  to render every proprietary/damaged file perfectly; unsupported formats need
  the external-app fallback. Arabic OCR is available only in the separate image preview on Android/iOS (local processing, 20 MiB input cap); it is not integrated into this document reader or scanned-PDF indexing.
- Added a native-platform archive manager using the MIT-licensed koni_archive
  package: streamed ZIP creation; archive listing; and bounded extraction for
  ZIP, RAR, 7z and supported TAR/compressed variants. RAR is read/extract only;
  RAR creation is deliberately not offered. The web archive UI is still
  disabled pending a browser save/download implementation.
- Added ZIP round-trip, overwrite-protection and path-traversal regression tests.
  The archive dependency is from an unverified publisher with a small public
  footprint; it requires independent source review and real-device validation
  before a public release. Its size/count/decode guards and path checks are
  defense-in-depth, not a substitute for that review.
- AI face grouping, image semantic search, OCR indexing, multi-recipient
  sessions, scheduled transfers, full process-death recovery, and native iOS
  integration remain implementation work, not completed capabilities.
- No device-level internet fairness benchmark has been run. A concurrency cap
  is a useful control, not proof of zero impact on shared Wi-Fi.

At commit `7579a2ff6031097eafd2be92635972a9a17c61ea`, GitHub Actions reports
`flutter pub get`, `flutter analyze`, and all **28 automated tests** successful.
Android APK and Windows/Linux/Web build jobs were queued after verification;
their final outcomes are not yet confirmed. No physical-device validation has
been completed.


### Additional hardening (2026-12-27)

- Transfer priority and lane choices persist across application restarts.
- ZIP creation now deletes incomplete output archives when a source read or
  archive write fails.
- Archive extraction canonicalizes the chosen destination, rejects absolute
  and parent-traversal paths, checks every destination directory component for
  symlinks, and enforces the actual streamed output cap. Filesystem race
  conditions cannot be eliminated by Dart path checks alone; this is
  defense-in-depth and does not replace a platform-native no-follow open.
- Added a pure Dart face-embedding clustering core and regression tests.
  It does not yet perform image decoding, face detection, or embedding
  inference.


### File Center media preview additions (2026-12-27)

- The File Center picker now routes supported raster image files to a dedicated
  zoomable local image viewer, and document formats to the document reader.
- Transferred supported images expose the same in-app preview action.
- Image formats are limited to JPG/JPEG/PNG/WebP/GIF/BMP. HEIC, RAW camera
  formats, archives, executables, and unsupported/proprietary formats use an
  external-app fallback instead of being falsely claimed as universally
  readable.
- File Center previews enforce a 100 MiB input limit; image decode dimensions
  are bounded to reduce memory spikes. Existing native audio/video playback
  remains available from transferred-file actions where the platform supports it.


## Latest continuation pass — 2026-12-27

- Fixed three analyzer blockers: FilePicker v13 file-size access, awaiting asynchronous preference reads, and archive regression test API/constructor usage.
- CI run 126 confirmed `flutter pub get`, `flutter analyze`, and `flutter test` successful on commit `c0cdba852011ef31b4053c92b4fb8a18ba9ff0c5`.
- Android build in run 126 was cancelled during Flutter SDK setup after a newer PR run superseded it; no APK artifact was produced by that run.
- Transfer preference writes now use `SharedPreferencesAsync` consistently and are serialized with a captured snapshot, preventing rapid changes from racing and leaving stale settings.
- Current branch head at this update: `ffa3725cd922d8b9d8004a09c0d4ab7053a53a71`. CI run 127 is in progress; its final analyzer/test/build outcomes are not yet known.
- No release, tag, merge, or APK publication has been performed.


## CI concurrency hardening — 2026-12-27

- Changed Actions concurrency to `cancel-in-progress: false` for this workflow. Rapid commits to the same PR no longer cancel a running analyzer/test/build job; newer runs wait in the queue.
- This prevents the repeated cancellation pattern observed while Flutter SDK setup and analysis were still running.
- The change affects workflow scheduling only; it does not claim an APK or desktop build has passed.


## Offline Arabic OCR — initial mobile integration

- Added the official Tesseract Arabic fast LSTM model (`ara.traineddata`) from the pinned upstream commit `87416418657359cb625c412a48b6e1d6d41c29bd`; model data are Apache-2.0 licensed.
- Added `tesseract_ocr 0.6.0` and the asset manifest so Android/iOS recognition can run locally without sending image data to a server.
- The image preview now exposes Arabic text extraction, displays selectable RTL text, and offers copy-to-clipboard. OCR input is capped at 20 MiB before reading large files into memory.
- The OCR service explicitly rejects Web/Desktop calls, preventing the plugin's Web CDN loader from being invoked and limiting the feature to native Android/iOS for now.
- The plugin's desktop native targets require Tesseract/Leptonica development libraries. CI now installs those dependencies for Linux and Tesseract for Windows before building. Linux end-user packaging still needs a bundled/system-library decision before enabling OCR there.
- Unit tests cover empty input, normal input, and the 20 MiB limit. Real recognition accuracy/performance still requires representative Arabic scans and physical Android/iOS devices.


## Android release-build diagnosis — 2026-12-27

- An Android Lite release build on the earlier pre-OCR commit reached the release lint task and failed in `webview_flutter_android:lintVitalAnalyzeRelease`.
- The diagnostic is an Android Lint internal `NoSuchMethodError` for `java.util.List.removeLast()`, not a Dart analyzer or unit-test failure. The workflow had provisioned JDK 17 while this repository uses Android Gradle Plugin 9.3.1.
- Updated the Android CI JDK to 21 to provide the Java collection API expected by the lint runtime. This is a targeted build-environment correction; it must be confirmed by the next Android build.
- The most recent successful Flutter verification remains the earlier run's `flutter analyze` and `flutter test`. The Android release APK was not produced by that failed job.


## Tesseract Dart API compatibility — 2026-12-27

- The first OCR wiring referenced `extractTextFromBytes`, which exists in the upstream repository's current branch but is not part of the published `tesseract_ocr 0.6.0` API resolved by pub. CI correctly caught the mismatch.
- Reworked the service to use the published `TesseractOcr.extractText(imagePath, config: ...)` API. Existing file paths are passed directly; bytes-only image selections are staged briefly in an app-private temporary directory and deleted in a `finally` block.
- The OCR API correction is in the current branch; a fresh Flutter analyzer/test run is required before considering this fixed.


## OCR analyzer cleanup — 2026-12-27

- Removed a duplicate `flutter/foundation.dart` import introduced while switching the image preview to the released path-based OCR API.
- The service uses the published 0.6.0 API, enforces the 20 MiB bound, and removes temporary files in a `finally` block for byte-backed selections.


## Windows OCR build scope — 2026-12-27

- The published `tesseract_ocr 0.6.0` package metadata lists Android, iOS, Linux, macOS and Web, but not Windows. The app deliberately hides the OCR action on Windows, so the Windows CI job does not install an unused Tesseract package or set a Windows native prefix.
- Linux keeps its system Tesseract/Leptonica development dependencies because the published package includes a Linux native implementation. Android/iOS remain the supported in-app OCR targets in this release.
