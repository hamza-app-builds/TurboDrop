package com.turbodrop.turbodrop

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.EncodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The exact QR contract MainActivity renders (4-module quiet zone,
 * error-correction M, integer modules) must decode back with ZXing's
 * reader using the scanner hints, in both pairing directions.
 */
class QrRoundTripTest {
    private fun roundTrip(payload: String): String {
        val matrix = QRCodeWriter().encode(
            payload,
            BarcodeFormat.QR_CODE,
            0,
            0,
            mapOf(
                EncodeHintType.MARGIN to 4,
                EncodeHintType.CHARACTER_SET to "UTF-8",
                EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M
            )
        )
        assertTrue("QR density too high: ${matrix.width}", matrix.width <= 61)
        // A camera never sees 1px modules: MainActivity renders integer
        // modules at 640-1024px, so decode the same scaled image here.
        val scale = 12
        val source = object : com.google.zxing.LuminanceSource(
            matrix.width * scale,
            matrix.height * scale
        ) {
            override fun getRow(y: Int, row: ByteArray?): ByteArray {
                val out = row?.takeIf { it.size >= width } ?: ByteArray(width)
                for (x in 0 until width) {
                    out[x] = if (matrix[x / scale, y / scale]) 0 else 255.toByte()
                }
                return out
            }

            override fun getMatrix(): ByteArray {
                val out = ByteArray(width * height)
                for (y in 0 until height) {
                    for (x in 0 until width) {
                        out[y * width + x] =
                            if (matrix[x / scale, y / scale]) 0 else 255.toByte()
                    }
                }
                return out
            }
        }
        val bitmap = BinaryBitmap(HybridBinarizer(source))
        return MultiFormatReader().decode(
            bitmap,
            mapOf(
                DecodeHintType.TRY_HARDER to true,
                DecodeHintType.ALSO_INVERTED to true,
                DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE)
            )
        ).text
    }

    @Test
    fun compactPairingQrDecodesInBothDirections() {
        val ticket = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        for (role in listOf("s", "v")) {
            val payload =
                "turbodrop://pair?i=192.168.43.1&a=192.168.1.20%2C10.0.0.8" +
                    "&n=Android+16+%28SM-X216B%29&r=$role&t=$ticket" +
                    "&s=AndroidShare_9421&w=td-secret-pass"
            assertTrue(payload.length <= 190)
            assertEquals(payload, roundTrip(payload))
        }
    }
}
