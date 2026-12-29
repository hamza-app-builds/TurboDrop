package com.nexo.app

import java.net.URLDecoder
import java.net.URLEncoder

enum class MediaKind { VIDEO, AUDIO, DOCUMENT, ARCHIVE, IMAGE, LINK_ONLY }

data class NexoItem(
    var id: Long = System.currentTimeMillis(),
    var title: String = "",
    var url: String = "",
    var localPath: String = "",
    var kind: MediaKind = MediaKind.LINK_ONLY,
    var status: String = "محفوظ كرابط",
    var source: String = "",
    var rights: String = "رابط فقط — لم يثبت حق تحميل مباشر",
    var created: Long = System.currentTimeMillis(),
    var downloaded: Long = 0,
    var total: Long = -1,
    var language: String = "",
    var section: String = "inbox",
    var coverUrl: String = ""
) {
    fun serialize(): String = listOf(
        id.toString(), title, url, localPath, kind.name, status, source, rights,
        created.toString(), downloaded.toString(), total.toString(), language, section, coverUrl
    ).joinToString("\t") { URLEncoder.encode(it, "UTF-8") }

    companion object {
        fun deserialize(line: String): NexoItem? {
            val p = line.split("\t").map { try { URLDecoder.decode(it, "UTF-8") } catch (e: Exception) { it } }
            if (p.size < 13) return null
            return NexoItem(
                p[0].toLongOrNull() ?: 0, p[1], p[2], p[3],
                try { MediaKind.valueOf(p[4]) } catch (e: Exception) { MediaKind.LINK_ONLY },
                p[5], p[6], p[7], p[8].toLongOrNull() ?: 0,
                p[9].toLongOrNull() ?: 0, p[10].toLongOrNull() ?: -1, p[11], p[12],
                if (p.size > 13) p[13] else ""
            )
        }
    }
}

data class FeedEntry(
    val title: String,
    val link: String,
    val enclosure: String = "",
    val image: String = "",
    val summary: String = "",
    val published: String = ""
)

object NexoCore {
    private val urlRegex = Regex("""https?://[^\s<>"']+""", RegexOption.IGNORE_CASE)
    private val platformHosts = listOf(
        "youtube.com", "youtu.be", "instagram.com", "facebook.com", "fb.watch",
        "tiktok.com", "x.com", "twitter.com", "vimeo.com"
    )
    private val videoExt = setOf("mp4", "mkv", "webm", "mov", "avi", "m4v", "3gp")
    private val audioExt = setOf("mp3", "m4a", "aac", "ogg", "opus", "wav", "flac")
    private val docExt = setOf("pdf", "epub", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md")
    private val archiveExt = setOf("zip", "rar", "7z", "tar", "gz")
    private val imageExt = setOf("jpg", "jpeg", "png", "webp", "gif")

    fun extractUrls(text: String?): List<String> {
        if (text.isNullOrBlank()) return emptyList()
        return urlRegex.findAll(text).map { it.value.trimEnd('.', ',', ')', ']', '،') }.distinct().toList()
    }

    fun hostOf(url: String): String = try {
        java.net.URI(url).host?.lowercase()?.removePrefix("www.") ?: ""
    } catch (e: Exception) { "" }

    fun extensionOf(url: String): String {
        val clean = url.substringBefore('?').substringBefore('#')
        val name = clean.substringAfterLast('/')
        return if ('.' in name) name.substringAfterLast('.').lowercase() else ""
    }

    /** Direct-file classification only. Platform watch pages stay link-only in V1.0. */
    fun classify(url: String, contentType: String? = null): MediaKind {
        val ct = contentType?.lowercase()?.substringBefore(';')?.trim().orEmpty()
        when {
            ct.startsWith("video/") -> return MediaKind.VIDEO
            ct.startsWith("audio/") -> return MediaKind.AUDIO
            ct.startsWith("image/") -> return MediaKind.IMAGE
            ct == "application/pdf" || ct == "application/epub+zip" -> return MediaKind.DOCUMENT
            ct.contains("zip") || ct.contains("rar") || ct.contains("7z") -> return MediaKind.ARCHIVE
        }
        val host = hostOf(url)
        if (platformHosts.any { host == it || host.endsWith(".$it") }) return MediaKind.LINK_ONLY
        return when (extensionOf(url)) {
            in videoExt -> MediaKind.VIDEO
            in audioExt -> MediaKind.AUDIO
            in docExt -> MediaKind.DOCUMENT
            in archiveExt -> MediaKind.ARCHIVE
            in imageExt -> MediaKind.IMAGE
            else -> MediaKind.LINK_ONLY
        }
    }

    fun rightsFor(kind: MediaKind, fromRssEnclosure: Boolean = false): String = when {
        fromRssEnclosure -> "ملف مرفق من ناشر RSS/OPDS — تحميل من المصدر"
        kind == MediaKind.LINK_ONLY -> "رابط فقط — لم يثبت حق تحميل مباشر"
        else -> "رابط ملف مباشر شاركه المستخدم — التحميل من المصدر"
    }

    fun sanitizeFilename(name: String, fallback: String = "nexo-file"): String {
        val clean = name.replace(Regex("""[\\/:*?"<>|\u0000-\u001F]"""), "_")
            .trim().trimStart('.', '_', ' ').trimEnd('.').take(120)
        return clean.ifBlank { fallback }
    }

    fun guessFilename(url: String, contentDisposition: String?, contentType: String?): String {
        val cd = contentDisposition.orEmpty()
        val star = Regex("""filename\*=UTF-8''([^;]+)""", RegexOption.IGNORE_CASE).find(cd)?.groupValues?.get(1)
        val plain = Regex("""filename="?([^";]+)"?""", RegexOption.IGNORE_CASE).find(cd)?.groupValues?.get(1)
        val fromHeader = star?.let { try { URLDecoder.decode(it, "UTF-8") } catch (e: Exception) { it } } ?: plain
        if (!fromHeader.isNullOrBlank()) return sanitizeFilename(fromHeader)
        val pathName = url.substringBefore('?').substringBefore('#').substringAfterLast('/')
        val decoded = try { URLDecoder.decode(pathName, "UTF-8") } catch (e: Exception) { pathName }
        if (decoded.isNotBlank() && '.' in decoded) return sanitizeFilename(decoded)
        val ext = when (classify(url, contentType)) {
            MediaKind.VIDEO -> "mp4"; MediaKind.AUDIO -> "mp3"; MediaKind.DOCUMENT -> "pdf"
            MediaKind.ARCHIVE -> "zip"; MediaKind.IMAGE -> "jpg"; MediaKind.LINK_ONLY -> "bin"
        }
        return "nexo-${System.currentTimeMillis()}.$ext"
    }

    fun rangeHeader(existingBytes: Long): String? =
        if (existingBytes > 0) "bytes=$existingBytes-" else null

    fun progressPercent(done: Long, total: Long): Int =
        if (total <= 0) -1 else ((done * 100) / total).toInt().coerceIn(0, 100)

    fun formatBytes(bytes: Long): String {
        if (bytes < 0) return "غير معروف"
        if (bytes < 1024) return "$bytes B"
        val units = listOf("KB", "MB", "GB", "TB")
        var v = bytes.toDouble() / 1024.0
        var i = 0
        while (v >= 1024 && i < units.lastIndex) { v /= 1024; i++ }
        return String.format(java.util.Locale.US, "%.1f %s", v, units[i])
    }

    fun resolveUrl(base: String, rel: String): String {
        if (rel.isBlank() || rel.startsWith("data:")) return rel
        return try { java.net.URL(java.net.URL(base), rel).toString() } catch (e: Exception) { rel }
    }

    fun titleFromUrl(url: String): String {
        val name = url.substringBefore('?').substringBefore('#').substringAfterLast('/')
        val decoded = try { URLDecoder.decode(name, "UTF-8") } catch (e: Exception) { name }
        return decoded.ifBlank { hostOf(url).ifBlank { "عنصر NEXO" } }
    }

    private fun decodeXml(s: String): String = s
        .replace(Regex("""<!\[CDATA\[(.*?)\]\]>""", RegexOption.DOT_MATCHES_ALL), "$1")
        .replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")
        .replace("&quot;", "\"").replace("&apos;", "'").replace("&#39;", "'")
        .replace(Regex("""<[^>]+>"""), " ").replace(Regex("""\s+"""), " ").trim()

    private fun tag(block: String, name: String): String {
        val m = Regex("""<$name(?:\s[^>]*)?>(.*?)</$name>""",
            setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).find(block)
        return m?.groupValues?.get(1)?.let { decodeXml(it) }.orEmpty()
    }

    private fun attr(block: String, tagName: String, attrName: String): String {
        val tags = Regex("""<$tagName\b[^>]*>""", RegexOption.IGNORE_CASE).findAll(block)
        for (t in tags) {
            val m = Regex("""$attrName\s*=\s*["']([^"']+)["']""", RegexOption.IGNORE_CASE).find(t.value)
            if (m != null) return decodeXml(m.groupValues[1])
        }
        return ""
    }

    /** Minimal RSS 2.0 + Atom/OPDS parser. No scraping: only feeds the user/source provides. */
    fun parseFeed(xml: String, limit: Int = 100): List<FeedEntry> {
        val blocks = Regex("""<(item|entry)\b[^>]*>(.*?)</\1>""",
            setOf(RegexOption.IGNORE_CASE, RegexOption.DOT_MATCHES_ALL)).findAll(xml)
        val out = mutableListOf<FeedEntry>()
        for (b in blocks) {
            val block = b.groupValues[2]
            val title = tag(block, "title").ifBlank { "بدون عنوان" }
            var link = tag(block, "link")
            if (link.isBlank()) link = attr(block, "link", "href")
            var enclosure = attr(block, "enclosure", "url")
            if (enclosure.isBlank()) {
                // Atom/OPDS acquisition link
                val links = Regex("""<link\b[^>]*>""", RegexOption.IGNORE_CASE).findAll(block)
                for (l in links) {
                    val rel = Regex("""rel\s*=\s*["']([^"']+)["']""").find(l.value)?.groupValues?.get(1).orEmpty()
                    val type = Regex("""type\s*=\s*["']([^"']+)["']""").find(l.value)?.groupValues?.get(1).orEmpty()
                    val href = Regex("""href\s*=\s*["']([^"']+)["']""").find(l.value)?.groupValues?.get(1).orEmpty()
                    if (href.isNotBlank() && (rel.contains("acquisition") || type.contains("epub") ||
                            type.startsWith("audio/") || type.startsWith("video/"))) { enclosure = decodeXml(href); break }
                }
            }
            var image = attr(block, "media:thumbnail", "url")
            if (image.isBlank()) image = attr(block, "itunes:image", "href")
            if (image.isBlank()) image = attr(block, "media:content", "url")
            val summary = tag(block, "description").ifBlank { tag(block, "summary") }
            val published = tag(block, "pubDate").ifBlank { tag(block, "published") }.ifBlank { tag(block, "updated") }
            if (link.isNotBlank() || enclosure.isNotBlank()) {
                out.add(FeedEntry(title, link, enclosure, image, summary.take(400), published))
            }
            if (out.size >= limit) break
        }
        return out
    }
}
