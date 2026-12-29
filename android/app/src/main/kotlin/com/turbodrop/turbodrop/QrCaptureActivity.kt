package com.turbodrop.turbodrop

import com.google.zxing.BarcodeFormat
import com.google.zxing.DecodeHintType
import com.journeyapps.barcodescanner.CaptureActivity
import com.journeyapps.barcodescanner.DefaultDecoderFactory

/**
 * Built-in QR scanner tuned for reading a TurboDrop QR from another
 * phone's screen: QR-only decoding, try-harder + inverted hints,
 * continuous autofocus, metering and barcode scene mode.
 */
class QrCaptureActivity : CaptureActivity() {
    override fun initializeContent() {
        super.initializeContent()
        try {
            val view = barcodeView.barcodeView
            view.decoderFactory = DefaultDecoderFactory(
                listOf(BarcodeFormat.QR_CODE),
                mapOf(
                    DecodeHintType.TRY_HARDER to true,
                    DecodeHintType.ALSO_INVERTED to true
                ),
                "UTF-8",
                0
            )
            view.cameraSettings.apply {
                isAutoFocusEnabled = true
                isContinuousFocusEnabled = true
                isMeteringEnabled = true
                isBarcodeSceneModeEnabled = true
                isExposureEnabled = true
                requestedCameraId = 0
            }
        } catch (_: Throwable) {
            // Library defaults remain usable if a vendor camera rejects a
            // setting; never crash the scanner over tuning.
        }
    }
}
