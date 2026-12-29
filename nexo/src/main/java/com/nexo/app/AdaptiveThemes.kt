package com.nexo.app

enum class SourceKind { VERTICAL_PULSE, SHORT_SCREEN, SOCIAL_CARD, VISUAL_FRAME, AUDIO_STUDIO, LIBRARY_SHELF, CINEMA_SUMMARY, MY_LIBRARY, GENERIC }
enum class ButtonSide { START, END, BOTTOM }
enum class InfoPosition { BOTTOM, TOP }
enum class NexoTransition { SLIDE_VERTICAL, FADE, SCALE, PAGE }

data class AdaptiveLayout(
    val kind: SourceKind,
    val id: String,
    val name: String,
    val description: String,
    val accent: Int,
    val onAccent: Int,
    val accent2: Int,
    val buttonSide: ButtonSide,
    val infoPosition: InfoPosition,
    val transition: NexoTransition,
    val transitionMs: Long
)

/**
 * Adaptive Source Themes inside NEXO identity.
 * Layouts are inspired by content shape (vertical clip, short, social, audio, book),
 * closest familiar layout/feel without platform logos, names, assets or brand identity, and every screen keeps a NEXO badge.
 */
object AdaptiveThemes {
    val all: List<AdaptiveLayout> = listOf(
        AdaptiveLayout(SourceKind.VERTICAL_PULSE, "vertical-pulse", "نبض عمودي",
            "تقليب عمودي سريع وأزرار جانبية للمقاطع القصيرة",
            0xFF00E5FF.toInt(), 0xFF00131A.toInt(), 0xFFFF2E63.toInt(),
            ButtonSide.END, InfoPosition.BOTTOM, NexoTransition.SLIDE_VERTICAL, 220),
        AdaptiveLayout(SourceKind.SHORT_SCREEN, "short-screen", "شاشة قصيرة",
            "ريلز مركزة بشريط تقدم وأزرار يمين ومعلومات أسفل",
            0xFFFF3B30.toInt(), 0xFF1A0000.toInt(), 0xFFFFFFFF.toInt(),
            ButtonSide.END, InfoPosition.BOTTOM, NexoTransition.FADE, 180),
        AdaptiveLayout(SourceKind.SOCIAL_CARD, "social-card", "بطاقة اجتماعية",
            "معلومات أعلى وأزرار أسفل بأسلوب اجتماعي هادئ",
            0xFF4DA3FF.toInt(), 0xFF001A33.toInt(), 0xFF7FE7DC.toInt(),
            ButtonSide.BOTTOM, InfoPosition.TOP, NexoTransition.SLIDE_VERTICAL, 260),
        AdaptiveLayout(SourceKind.VISUAL_FRAME, "visual-frame", "إطار بصري",
            "إطار ملون وأزرار جانبية للمقاطع البصرية",
            0xFFFF7AC0.toInt(), 0xFF2B0018.toInt(), 0xFFFFAA00.toInt(),
            ButtonSide.END, InfoPosition.BOTTOM, NexoTransition.SCALE, 240),
        AdaptiveLayout(SourceKind.AUDIO_STUDIO, "audio-studio", "استوديو صوتي",
            "بودكاست وصوت بتركيز على التشغيل والتقديم",
            0xFFB388FF.toInt(), 0xFF1A0033.toInt(), 0xFF00E5A0.toInt(),
            ButtonSide.BOTTOM, InfoPosition.TOP, NexoTransition.FADE, 200),
        AdaptiveLayout(SourceKind.LIBRARY_SHELF, "library-shelf", "رف مكتبة",
            "كتب ومستندات بهدوء ورقي وانتقال صفحة",
            0xFFFFD98A.toInt(), 0xFF2E2418.toInt(), 0xFF7FE7DC.toInt(),
            ButtonSide.BOTTOM, InfoPosition.TOP, NexoTransition.PAGE, 300),
        AdaptiveLayout(SourceKind.CINEMA_SUMMARY, "cinema-summary", "سينما الملخصات",
            "ملخصات أفلام بذهب سينمائي وبطاقة عنوان بارزة",
            0xFFF5C518.toInt(), 0xFF1A1400.toInt(), 0xFFFF7A45.toInt(),
            ButtonSide.END, InfoPosition.BOTTOM, NexoTransition.SCALE, 280),
        AdaptiveLayout(SourceKind.MY_LIBRARY, "my-library", "مكتبتي",
            "ملفات الجهاز والمشاركة بأسلوب NEXO الأساسي",
            0xFF00D2FF.toInt(), 0xFF00131A.toInt(), 0xFFFFAA00.toInt(),
            ButtonSide.END, InfoPosition.BOTTOM, NexoTransition.SLIDE_VERTICAL, 220),
        AdaptiveLayout(SourceKind.GENERIC, "generic", "NEXO الأساسي",
            "تجربة موحدة لكل المصادر",
            0xFF00D2FF.toInt(), 0xFF00131A.toInt(), 0xFFFFAA00.toInt(),
            ButtonSide.BOTTOM, InfoPosition.BOTTOM, NexoTransition.FADE, 200)
    )

    fun byId(id: String?): AdaptiveLayout = all.firstOrNull { it.id == id } ?: all.last()
    fun byKind(kind: SourceKind): AdaptiveLayout = all.first { it.kind == kind }

    fun detect(url: String, source: String, section: String, kind: MediaKind): AdaptiveLayout {
        val host = NexoCore.hostOf(url)
        val text = (url + " " + source).lowercase()
        return when {
            section == "podcast" || (kind == MediaKind.AUDIO && section != "inbox") ->
                byKind(SourceKind.AUDIO_STUDIO)
            section == "books" || kind == MediaKind.DOCUMENT ->
                byKind(SourceKind.LIBRARY_SHELF)
            section == "movies" -> byKind(SourceKind.CINEMA_SUMMARY)
            host.contains("tiktok") || text.contains("tiktok") -> byKind(SourceKind.VERTICAL_PULSE)
            host.contains("youtube") || host.contains("youtu.be") -> byKind(SourceKind.SHORT_SCREEN)
            host.contains("instagram") -> byKind(SourceKind.VISUAL_FRAME)
            host.contains("facebook") || host.contains("fb.watch") -> byKind(SourceKind.SOCIAL_CARD)
            source.contains("مكتبة") || source.contains("ملف شاركه") || url.isBlank() ->
                byKind(SourceKind.MY_LIBRARY)
            else -> byKind(SourceKind.GENERIC)
        }
    }

    fun detect(item: NexoItem): AdaptiveLayout =
        detect(item.url, item.source, item.section, item.kind)

    /** Auto follows the clip source; manual pins one layout. Applied between clips, never mid-playback. */
    fun resolve(autoEnabled: Boolean, manualId: String?, item: NexoItem): AdaptiveLayout =
        if (autoEnabled) detect(item) else byId(manualId)
}
