package com.nexo.app

import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

data class NexoTheme(
    val id: String,
    val name: String,
    val description: String,
    val dark: Boolean,
    val bg: Int,
    val card: Int,
    val text: Int,
    val muted: Int,
    val accent: Int,
    val onAccent: Int,
    val accent2: Int,
    val onAccent2: Int,
    val overlayAccent: Int,
    val danger: Int = 0xFF8E2434.toInt(),
    val onDanger: Int = 0xFFFFFFFF.toInt()
)

object NexoThemes {
    val all: List<NexoTheme> = listOf(
        NexoTheme(
            id = "nexo-night", name = "نيكسو ليلي",
            description = "داكن سينمائي بسماوي وذهبي — هوية NEXO الأساسية",
            dark = true,
            bg = 0xFF0A0C18.toInt(), card = 0xFF181C30.toInt(),
            text = 0xFFFFFFFF.toInt(), muted = 0xFFC7D2FE.toInt(),
            accent = 0xFF00D2FF.toInt(), onAccent = 0xFF00131A.toInt(),
            accent2 = 0xFFFFAA00.toInt(), onAccent2 = 0xFF1A1000.toInt(),
            overlayAccent = 0xFF00D2FF.toInt()
        ),
        NexoTheme(
            id = "golden-cinema", name = "سينما ذهبية",
            description = "أسود دافئ وذهب الشاشة الكبيرة لعشاق الأفلام",
            dark = true,
            bg = 0xFF14100B.toInt(), card = 0xFF2A2118.toInt(),
            text = 0xFFFFF7E6.toInt(), muted = 0xFFE8D5B5.toInt(),
            accent = 0xFFF5C518.toInt(), onAccent = 0xFF1A1400.toInt(),
            accent2 = 0xFFC2410C.toInt(), onAccent2 = 0xFFFFFFFF.toInt(),
            overlayAccent = 0xFFF5C518.toInt()
        ),
        NexoTheme(
            id = "calm-nile", name = "نيل هادئ",
            description = "فاتح مريح بأخضر النيل ولمسة شمس",
            dark = false,
            bg = 0xFFEAF6F3.toInt(), card = 0xFFFFFFFF.toInt(),
            text = 0xFF0B2E2A.toInt(), muted = 0xFF335E58.toInt(),
            accent = 0xFF00695C.toInt(), onAccent = 0xFFFFFFFF.toInt(),
            accent2 = 0xFFF2B705.toInt(), onAccent2 = 0xFF231A00.toInt(),
            overlayAccent = 0xFF7FE7DC.toInt()
        ),
        NexoTheme(
            id = "library-paper", name = "ورق مكتبة",
            description = "ورقي دافئ للكتب والبودكاست والقراءة الطويلة",
            dark = false,
            bg = 0xFFF7F0DF.toInt(), card = 0xFFFFFDF5.toInt(),
            text = 0xFF2E2418.toInt(), muted = 0xFF5C4B36.toInt(),
            accent = 0xFF7A3E1D.toInt(), onAccent = 0xFFFFFFFF.toInt(),
            accent2 = 0xFF2F6B4F.toInt(), onAccent2 = 0xFFFFFFFF.toInt(),
            overlayAccent = 0xFFFFD98A.toInt()
        ),
        NexoTheme(
            id = "violet-energy", name = "طاقة بنفسجية",
            description = "بنفسجي ووردي نابض للخلاصة والمقاطع القصيرة",
            dark = true,
            bg = 0xFF160B2E.toInt(), card = 0xFF2A1650.toInt(),
            text = 0xFFFFFFFF.toInt(), muted = 0xFFE3D7FF.toInt(),
            accent = 0xFFFF4FA3.toInt(), onAccent = 0xFF2B0018.toInt(),
            accent2 = 0xFF7C3AED.toInt(), onAccent2 = 0xFFFFFFFF.toInt(),
            overlayAccent = 0xFFFF7AC0.toInt()
        )
    )

    fun byId(id: String?): NexoTheme = all.firstOrNull { it.id == id } ?: all[0]

    private fun channel(c: Int): Double {
        val s = c / 255.0
        return if (s <= 0.03928) s / 12.92 else ((s + 0.055) / 1.055).pow(2.4)
    }

    fun luminance(argb: Int): Double {
        val r = channel((argb shr 16) and 0xFF)
        val g = channel((argb shr 8) and 0xFF)
        val b = channel(argb and 0xFF)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /** WCAG contrast ratio, 1.0 (none) to 21.0 (black/white). */
    fun contrast(a: Int, b: Int): Double {
        val la = luminance(a); val lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
