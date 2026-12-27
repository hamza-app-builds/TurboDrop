Arabic OCR language model
=========================

File: assets/tessdata/ara.traineddata
Source: https://github.com/tesseract-ocr/tessdata_fast
Pinned source commit: 87416418657359cb625c412a48b6e1d6d41c29bd
Model blob SHA-256 should be verified in the release pipeline before publishing.
License: Apache License 2.0 (see LICENSE in this directory).

The model is the official Tesseract tessdata_fast Arabic LSTM model. It is
bundled with the app so OCR does not require uploading user images or
downloading language data at runtime. The model adds approximately 1.4 MB
before APK compression.
