package com.turbodrop.turbodrop

import com.google.zxing.BarcodeFormat
import com.google.zxing.DecodeHintType
import com.journeyapps.barcodescanner.CaptureActivity
import com.journeyapps.barcodescanner.DecoratedBarcodeView
import com.journeyapps.barcodescanner.DefaultDecoderFactory

/**
 * Built-in QR scanner tuned for reading a TurboDrop QR from another
 * phone's screen: QR-only decoding, try-harder + inverted hints,
 * continuous autofocus, metering and barcode scene mode.
 */
class QrCaptureActivity : CaptureActivity() {
    override fun initializeContent(): DecoratedBarcodeView {
        val decorated = super.initializeContent()
        try {
            val view = decorated.barcodeView
            view.decoderFactory = DefaultDecoderFactory(
                listOf(BarcodeFormat.QR_CODE),
                mapOf(
                    DecodeHintType.TRY_HARDER to true,
                    DecodeHintType.ALSO_INVERTED to true
                ),
                "UTF-8",
                2 // MixedDecoder: normal + inverted frames
            )
            view.cameraSettings.apply {
                setAutoFocusEnabled(true)
                setContinuousFocusEnabled(true)
                setMeteringEnabled(true)
                setBarcodeSceneModeEnabled(true)
                setExposureEnabled(true)
                setRequestedCameraId(0)
            }
        } catch (_: Throwable) {
            // Library defaults remain usable if a vendor camera rejects a
            // setting; never crash the scanner over tuning.
        }
        return decorated
    }
}
