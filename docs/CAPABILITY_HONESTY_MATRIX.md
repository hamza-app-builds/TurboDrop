# TurboDrop — Capability Honesty Matrix

Last updated: 2026-12-29 (register slices TD-012/TD-018/TD-019/TD-023).
This document states only what the code does today. Anything not listed as
implemented is not claimed. `docs/DEFECT_REGISTER.md` remains the authority
on open/partial status; this matrix closes nothing by itself.

## Transfer lanes (TD-012)

- A "lane" is one concurrent application-level HTTP chunk/range request.
  Lanes are **not** independent Wi-Fi radio channels and do not multiply
  the physical link rate.
- Speed-profile caps: Hyper-Turbo up to 20 lanes, Turbo Standard up to 16,
  Eco Background up to 2. The effective count is further limited by peer
  capability, priority mode and measured link/thermal/battery signals.
- No throughput, battery or thermal figure is promised until measured on
  physical devices (see TD-010/TD-012 acceptance).

## "AI" labelling (TD-018)

- Lane tuning, Link Medic, command routing and transfer advice are
  deterministic rules over measured inputs (thresholds and keyword
  matching), not a general AI model. UI copy must say so where it names
  these features.
- The only bundled local model is Tesseract Arabic OCR
  (`assets/tessdata/ara.traineddata`, Apache-2.0; provenance and SHA-256 in
  `docs/LOCAL_MODEL_INVENTORY.md`). No face detector/embedding, Whisper,
  MobileCLIP or Arabic semantic-embedding weights are bundled; face
  grouping and natural-language search therefore remain deterministic
  metadata/clustering only (TD-016/TD-017/TD-036).

## Document reader formats (TD-019)

- Candidate extensions in `lib/engine/document_compatibility.dart`:
  pdf, docx, xlsx, pptx, doc, xls, ppt, odt, ods, odp, rtf, txt, md, csv,
  tsv, log, epub. Legacy doc/xls/ppt carry a macro-risk warning; macros and
  scripts are never executed.
- A format is only *claimed* built-in on a platform after valid, corrupt
  and encrypted fixtures all pass on that platform. Everything else routes
  to an external app or is labelled unsupported. "All file formats" is
  never claimed.

## Archives (TD-020/TD-021)

- ZIP creation is supported. RAR is extraction-only; RAR creation is not
  supported and is labelled as such in the UI.
- Extraction enforces path-traversal, symlink, entry-count and
  actual-decompressed-byte limits; adversarial fixture proof is tracked in
  TD-021.

## Phone migration (TD-023)

- Migratable, user-visible categories only: photos/videos and files the
  user selects or grants, contacts exported to a real `.vcf`, documents,
  and installed-app APKs where Android permits enumeration/install.
- Never claimed: private app data, other apps' sandboxed storage, or
  messaging databases (e.g. WhatsApp chat databases) without a supported
  OS export. Android/iOS sandbox rules block non-root apps from copying
  them; the clone screen states this before transfer.
- Category-by-category device acceptance remains open in TD-023.
