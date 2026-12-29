# AI Face-Pick Share + Network-Friendly Transfer — Implementation Contract

Status: **partially implemented; not release-ready**. A deterministic embedding-clustering core and unit tests exist, but face detection, a licensed bundled embedding model, gallery scanning, encrypted cache, review UI, and real-device accuracy tests are still missing. Network lane/priority controls are integrated at a basic concurrency-policy level; live congestion telemetry and fairness benchmarks remain outstanding. Do not advertise complete face grouping or adaptive internet QoS until the acceptance tests below pass.

## 1. AI Face-Pick Share

### User flow
1. User opens Gallery > "اختيار الصور حسب الشخص".
2. User grants scoped photo access through Android Photo Picker / MediaStore. Do not request broad storage access solely for this feature.
3. The app scans only the user's selected photos (or a user-selected album), locally and on-device.
4. Face detector finds zero or more faces per image. Images with no detectable face remain in "غير مصنفة".
5. A local face-embedding model creates a numeric representation for each detected face. Embeddings remain private on-device and are never uploaded.
6. A clustering stage groups likely matches. Each group is initially labelled "شخص 1", "شخص 2", etc.; never infer a real name.
7. User can rename a group, merge/split groups, exclude individual photos, and choose a representative thumbnail.
8. User selects a person group and reviews the selected count and total size, then confirms transfer through the existing verified transfer pipeline.

### Identity matching safeguards
- Face detection is not face recognition. A detector alone must never be used to claim that two images contain the same person.
- Use a licensed, bundled on-device embedding model with documented provenance, supported Android ABIs, model checksum, and version.
- Calibrate similarity thresholds against a representative validation set. Provide "محتمل" / "غير مؤكد" states; do not silently force uncertain matches into a person group.
- Handle multiple faces per image: a photo may appear in more than one person's group, with deduplication at transfer selection.
- Do not identify public figures or infer sensitive traits. This feature only clusters images selected by the device owner.
- Provide "مسح بيانات الوجوه" to delete embeddings and cluster metadata. Keep embeddings in app-private storage, encrypted at rest where practical, and exclude them from cloud backup.
- Never overwrite or alter original images. Transfer original bytes and metadata; thumbnails/previews are separate derivatives.
- If no compatible model is bundled, show "ميزة التعرف غير متاحة على هذا الجهاز" rather than silently switching to a cloud service.

### Performance and battery
- Run in cancellable background batches, with progress and pause/resume.
- Limit parallel inference based on memory/thermal state; do not reuse the network transfer stream count for ML workers.
- Prefer charging/idle processing for large libraries; allow user to start immediately.
- Cache embeddings by media content hash + model version. Invalidate when the model changes or the image content changes.
- Exclude videos from v1 unless a separate frame-sampling pipeline is implemented and explicitly enabled.

### Acceptance tests
- 100-photo test set with known labels: report precision, recall, false-merge and false-split rates; do not ship based only on a demo.
- Include group photos, side profiles, masks, low light, age changes, duplicates, multiple faces, and no-face images.
- Verify no network calls occur during scan (instrumented test / airplane-mode run).
- Verify cancel/resume, process death recovery, low-storage handling, and deletion of embeddings.
- Verify selecting one person transfers only reviewed items; duplicate photo bytes are sent once while membership in multiple person groups remains visible.
- Test on low-, mid-, and high-memory Android devices.

## 2. Network-friendly parallel transfer

### User controls
- Manual stream choices: 4, 8, 12, 16, and 20, plus "تلقائي".
- The receiver advertises its supported maximum; negotiated streams are the minimum of sender choice, receiver capability, and local resource cap.
- The number means concurrent application-level chunk requests, not independent Wi-Fi radio channels.

### Protect other internet activity
- Default to a conservative background share of available link capacity; do not assume a local Wi-Fi transfer is isolated from internet traffic when both use the same interface/router.
- Measure RTT to a stable internet endpoint only when connectivity exists, without uploading user files or content. Also observe local transfer throughput, retransmits/timeouts, CPU, thermal state, and battery.
- Use additive-increase / multiplicative-decrease: increase streams gradually only while latency and error rates remain healthy; quickly reduce concurrency and pacing when RTT rises or other traffic appears congested.
- Add a configurable transfer bandwidth ceiling and a "أولوية الإنترنت" mode. If network measurement is unavailable, fall back to conservative pacing.
- Never promise zero impact: a shared Wi-Fi radio/router has finite airtime and capacity. State clearly that local transfers can affect internet performance; the goal is to minimize and adapt that impact.
- Do not run internet speed tests continuously. Use short, low-volume probes and local socket feedback.
- Keep local transfer local; no relay/cloud upload unless the user explicitly chooses remote transfer.

### Acceptance tests
- Test local transfer while a separate device performs sustained internet downloads and video calls.
- Record baseline vs concurrent internet throughput, p50/p95 RTT, packet loss, transfer speed, CPU, and temperature.
- Verify 4/8/12/16/20 manual caps and receiver negotiation.
- Verify automatic mode backs off under congestion and increases only gradually after recovery.
- Ensure no user file bytes are used in connectivity probes.
- Verify pause/resume and integrity checks still pass after adaptive stream changes.

## 3. Release gate
Do not call either capability "complete" until model licensing/provenance, Android integration, unit tests, instrumented tests, real-device performance tests, and privacy review are complete. Build success alone is not feature validation.
