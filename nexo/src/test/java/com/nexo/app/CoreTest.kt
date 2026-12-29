package com.nexo.app

fun check(cond: Boolean, msg: String) {
    if (!cond) throw AssertionError("FAIL: $msg")
    println("PASS: $msg")
}

fun main() {
    // URL extraction from shared text
    val urls = NexoCore.extractUrls("شوف ده https://example.com/a.mp4?x=1 وكمان https://youtu.be/abc.")
    check(urls.size == 2, "extract 2 urls")
    check(urls[1] == "https://youtu.be/abc", "trim trailing dot")

    // Rights classification: direct files vs platform pages
    check(NexoCore.classify("https://example.com/movie.mp4") == MediaKind.VIDEO, "direct mp4 video")
    check(NexoCore.classify("https://example.com/song.mp3") == MediaKind.AUDIO, "direct mp3 audio")
    check(NexoCore.classify("https://example.com/book.epub") == MediaKind.DOCUMENT, "direct epub doc")
    check(NexoCore.classify("https://www.youtube.com/watch?v=abc") == MediaKind.LINK_ONLY, "youtube page link only")
    check(NexoCore.classify("https://www.instagram.com/reel/abc/") == MediaKind.LINK_ONLY, "instagram reel link only")
    check(NexoCore.classify("https://example.com/watch", "video/mp4") == MediaKind.VIDEO, "content-type video")
    check(NexoCore.classify("https://example.com/page.html", "text/html") == MediaKind.LINK_ONLY, "html link only")

    // Filename safety
    val sanitized = NexoCore.sanitizeFilename("../../etc/passwd")
    check(!sanitized.contains("/") && !sanitized.startsWith("."), "sanitize traversal")
    check(NexoCore.guessFilename("https://x.com/a%20b.mp4", null, null) == "a b.mp4", "guess decoded name")
    check(NexoCore.guessFilename("https://x.com/dl", "attachment; filename=\"film.mp4\"", null) == "film.mp4", "guess disposition")

    // Resume + progress
    check(NexoCore.rangeHeader(0) == null, "no range at zero")
    check(NexoCore.rangeHeader(500) == "bytes=500-", "range header")
    check(NexoCore.progressPercent(50, 200) == 25, "progress 25")
    check(NexoCore.progressPercent(10, -1) == -1, "progress unknown")

    // Item serialization round-trip with Arabic + tabs in title
    val item = NexoItem(title = "فيلم\tعربي", url = "https://example.com/a.mp4",
        kind = MediaKind.VIDEO, source = "example.com", section = "movies", language = "عربي",\n        coverUrl = "https://example.com/cover.jpg")
    val back = NexoItem.deserialize(item.serialize())
    check(back != null && back.title == item.title && back.kind == MediaKind.VIDEO &&
        back.section == "movies" && back.language == "عربي" &&\n        back.coverUrl == item.coverUrl, "item round trip including cover")

    // RSS podcast parse
    val rss = """<?xml version="1.0"?><rss><channel>
      <item><title>حلقة أولى</title><link>https://pod.example/1</link>
      <enclosure url="https://pod.example/1.mp3" type="audio/mpeg"/>
      <itunes:image href="https://pod.example/cover.jpg"/>
      <description>وصف &amp; تفاصيل</description></item>
      <item><title>Episode 2</title><link>https://pod.example/2</link></item>
      </channel></rss>"""
    val entries = NexoCore.parseFeed(rss)
    check(entries.size == 2, "rss 2 entries")
    check(entries[0].enclosure == "https://pod.example/1.mp3", "rss enclosure")
    check(entries[0].image == "https://pod.example/cover.jpg", "rss image")
    check(entries[0].summary.contains("&"), "rss entity decode")

    // Atom/OPDS book parse
    val opds = """<feed xmlns="http://www.w3.org/2005/Atom">
      <entry><title>Public Domain Book</title>
      <link rel="http://opds-spec.org/acquisition" type="application/epub+zip"
            href="https://books.example/book.epub"/>
      <link rel="alternate" type="text/html" href="https://books.example/book"/></entry></feed>"""
    val books = NexoCore.parseFeed(opds)
    check(books.size == 1 && books[0].enclosure.endsWith(".epub"), "opds acquisition epub")

    check(NexoCore.resolveUrl("https://www.gutenberg.org/ebooks/search.opds/",
        "/ebooks/1342.opds") == "https://www.gutenberg.org/ebooks/1342.opds", "resolve relative opds")

    // Five themes: unique, selectable, accessible contrast
    check(NexoThemes.all.size == 5, "five themes")
    check(NexoThemes.all.map { it.id }.distinct().size == 5, "theme ids unique")
    check(NexoThemes.all.count { it.dark } == 3 && NexoThemes.all.count { !it.dark } == 2,
        "three dark two light themes")
    check(NexoThemes.byId("calm-nile").name == "نيل هادئ", "theme by id")
    check(NexoThemes.byId("missing").id == "nexo-night", "theme fallback")
    for (t in NexoThemes.all) {
        check(NexoThemes.contrast(t.text, t.bg) >= 4.5, "${t.id} text/bg contrast")
        check(NexoThemes.contrast(t.text, t.card) >= 4.5, "${t.id} text/card contrast")
        check(NexoThemes.contrast(t.muted, t.bg) >= 4.5, "${t.id} muted/bg contrast")
        check(NexoThemes.contrast(t.muted, t.card) >= 4.5, "${t.id} muted/card contrast")
        check(NexoThemes.contrast(t.onAccent, t.accent) >= 4.5, "${t.id} onAccent contrast")
        check(NexoThemes.contrast(t.onAccent2, t.accent2) >= 4.5, "${t.id} onAccent2 contrast")
        check(NexoThemes.contrast(t.onDanger, t.danger) >= 4.5, "${t.id} danger contrast")
        check(NexoThemes.contrast(t.overlayAccent, 0xFF000000.toInt()) >= 4.5,
            "${t.id} overlay accent on black")
        check(NexoThemes.contrast(t.accent, t.card) >= 3.0, "${t.id} accent/card visible")
    }

    // Adaptive Source Themes: detection per source
    fun item(url: String, section: String = "inbox", kind: MediaKind = MediaKind.VIDEO,
             source: String = "") = NexoItem(url = url, section = section, kind = kind, source = source)
    check(AdaptiveThemes.detect(item("https://www.tiktok.com/@a/video/1")).id == "vertical-pulse", "detect tiktok-like")
    check(AdaptiveThemes.detect(item("https://www.youtube.com/shorts/abc")).id == "short-screen", "detect youtube shorts")
    check(AdaptiveThemes.detect(item("https://youtu.be/abc")).id == "short-screen", "detect youtu.be")
    check(AdaptiveThemes.detect(item("https://www.facebook.com/reel/1")).id == "social-card", "detect facebook")
    check(AdaptiveThemes.detect(item("https://www.instagram.com/reel/1")).id == "visual-frame", "detect instagram")
    check(AdaptiveThemes.detect(item("https://pod.example/1.mp3", "podcast", MediaKind.AUDIO)).id == "audio-studio", "detect podcast")
    check(AdaptiveThemes.detect(item("https://books.example/a.epub", "books", MediaKind.DOCUMENT)).id == "library-shelf", "detect book")
    check(AdaptiveThemes.detect(item("https://youtube.com/watch?v=x", "movies")).id == "cinema-summary", "movies section wins")
    check(AdaptiveThemes.detect(item("", source = "مكتبة الجهاز")).id == "my-library", "detect local")
    check(AdaptiveThemes.detect(item("https://example.com/a.mp4")).id == "generic", "detect generic")

    // Auto vs manual vs off
    val reel = item("https://www.tiktok.com/@a/video/1")
    check(AdaptiveThemes.resolve(true, "library-shelf", reel).id == "vertical-pulse", "auto follows source")
    check(AdaptiveThemes.resolve(false, "library-shelf", reel).id == "library-shelf", "manual pins layout")
    check(AdaptiveThemes.resolve(false, null, reel).id == "generic", "manual fallback generic")

    // Distinct layouts + readable accents
    check(AdaptiveThemes.all.map { it.id }.distinct().size == AdaptiveThemes.all.size, "adaptive ids unique")
    check(AdaptiveThemes.all.map { it.buttonSide }.distinct().size >= 2, "button sides vary")
    check(AdaptiveThemes.all.map { it.transition }.distinct().size >= 4, "transitions vary")
    for (l in AdaptiveThemes.all) {
        check(NexoThemes.contrast(l.accent, 0xFF000000.toInt()) >= 4.5, "${l.id} accent on black")
        check(NexoThemes.contrast(l.onAccent, l.accent) >= 4.5, "${l.id} onAccent contrast")
    }

    println("ALL TESTS PASSED")
}
