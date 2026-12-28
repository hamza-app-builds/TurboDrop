# Local Model Inventory — Evidence Ledger

**This is an evidence ledger, not a claim that every requested model is present.**
## Verified repository asset
| Model | Evidence | Status |
|---|---|---|
| Tesseract Arabic LSTM (tessdata_fast ara.traineddata) | File: assets/tessdata/ara.traineddata; 1,432,056 bytes; source pinned in assets/tessdata/README.md to upstream commit 87416418657359cb625c412a48b6e1d6d41c29bd; README states Apache-2.0 and approx. 1.4 MB before APK compression. | Bundled asset verified. Exact license-file audit, release checksum verification, runtime integration, OCR accuracy and physical-device latency still require proof. |
## Requested models — not verified as bundled and active
| Requested model | Required task | Source/license | Bundled bytes | Accuracy/latency | Status |
|---|---|---|---|---|---|
| Google ML Kit | Exact API/model must be named (text recognition, face detection, etc.). | Exact API terms and model delivery/license review pending. | No model asset verified. | No benchmark. | NOT VERIFIED / NOT CLAIMED |
| MobileFaceNet | Face embedding, not detection. | Exact upstream checkpoint and license review pending. | No checkpoint verified. | No labelled face benchmark or device timing. | NOT VERIFIED / NOT CLAIMED |
| EfficientNet-Lite | Exact variant and classification/feature task required. | Exact publisher/checkpoint/license pending. | No checkpoint verified. | No labelled benchmark or device timing. | NOT VERIFIED / NOT CLAIMED |
| Mini CLIP | Image/text retrieval; exact architecture/checkpoint required. | Exact upstream/model card/license pending. | No checkpoint verified. | No Recall@K/mAP or device timing. | NOT VERIFIED / NOT CLAIMED |
| Whisper | Exact checkpoint size/quantization and supported languages required. | Exact checkpoint source and code/model license review pending. | No checkpoint verified. | No Arabic WER/CER or real-time factor. | NOT VERIFIED / NOT CLAIMED |
| Arabic embedding model | Exact model and task (retrieval/reranking/clustering) required. | Exact publisher/model card/license pending. | No checkpoint verified. | No Recall@K/MRR/nDCG or device timing. | NOT VERIFIED / NOT CLAIMED |
## Benchmark protocol
- Pin dataset revision and document consent/provenance; split by source/person to avoid leakage.
- Record preprocessing, quantization, runtime/delegate, device model, OS, warm-up, repetitions, p50/p95 latency, peak memory, battery and thermal observations.
- OCR: CER/WER and exact match. Face: ROC/TPR@FPR and false merge/split. Retrieval: Recall@K and nDCG. Speech: WER/CER and real-time factor. Classification: accuracy/F1 only for a defined labelled task.
- Run offline with network disabled and verify exact model checksum loaded by production runtime.
- Never substitute heuristics, random embeddings, cloud endpoints, or SDK presence for model inference.