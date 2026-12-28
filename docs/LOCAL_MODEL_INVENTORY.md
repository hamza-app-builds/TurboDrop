# Local Model Inventory — Evidence Ledger

**This is an evidence ledger, not a claim that every requested model is present.**
## Verified repository asset
| Model | Evidence | Status |
|---|---|---|
| Tesseract Arabic LSTM (tessdata_fast ara.traineddata) | File: assets/tessdata/ara.traineddata; 1,432,056 bytes; source: tesseract-ocr/tessdata_fast at commit 87416418657359cb625c412a48b6e1d6d41c29bd; Apache-2.0 in assets/tessdata/LICENSE; SHA-256: e3206d3dc87fd50c24a0fb9f01838615911d25168f4e64415244b67d2bb3e729. | Bundle integrity is checked by LocalModelRegistry.verifyBundledAsset. Real Arabic Tesseract inference and OCR indexing passed the Linux integration smoke test in CI Runs #630 and #631 (synthetic Arabic image → recognized Arabic text → searchable library item). This proves the Linux runtime path only; labelled-corpus accuracy/CER-WER and Android/iOS device inference, latency and memory remain unverified. |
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