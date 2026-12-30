package com.nexo.app

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.BitmapFactory
import android.graphics.Typeface
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.*
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.math.abs

class MainActivity : Activity() {
    private val items = mutableListOf<NexoItem>()
    private val sources = mutableListOf<Triple<String, String, String>>() // section, language, url
    private val executor = Executors.newCachedThreadPool()
    private val cancelFlags = ConcurrentHashMap<Long, Boolean>()
    private lateinit var content: FrameLayout
    private lateinit var navBar: LinearLayout
    private var currentTab = "feed"
    private var feedIndex = 0
    private var feedVideos: List<NexoItem> = emptyList()
    private var videoView: VideoView? = null
    private var audioPlayer: MediaPlayer? = null
    private var downY = 0f
    private var feedDirection = 1
    private var adaptiveAuto = true
    private var adaptiveManual = "generic"

    private lateinit var theme: NexoTheme
    private val bg get() = theme.bg
    private val card get() = theme.card
    private val accent get() = theme.accent
    private val accent2 get() = theme.accent2

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.decorView.layoutDirection = View.LAYOUT_DIRECTION_RTL
        val prefs = getSharedPreferences("nexo-settings", MODE_PRIVATE)
        theme = NexoThemes.byId(prefs.getString("theme_id", null))
        adaptiveAuto = prefs.getBoolean("adaptive_auto", true)
        adaptiveManual = prefs.getString("adaptive_manual", "generic") ?: "generic"
        loadItems(); loadSources()
        window.statusBarColor = bg
        window.navigationBarColor = card
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(bg)
        }
        val headerRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(18), dp(12), dp(18), dp(10))
        }
        val brand = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_VERTICAL
        }
        brand.addView(TextView(this).apply {
            text = "NEXO"
            textSize = 25f
            letterSpacing = 0.08f
            setTextColor(theme.text)
            typeface = Typeface.create("sans-serif-black", Typeface.BOLD)
        })
        brand.addView(TextView(this).apply {
            text = "مساحتك للمحتوى"
            textSize = 11f
            setTextColor(theme.muted)
        })
        headerRow.addView(brand, LinearLayout.LayoutParams(0, -2, 1f))
        headerRow.addView(iconAction("⌕", "بحث") { toast("البحث داخل المكتبة قيد التطوير") })
        headerRow.addView(iconAction("◉", "الثيمات") { showTab("themes") })
        content = FrameLayout(this)
        root.addView(headerRow)
        root.addView(content, LinearLayout.LayoutParams(-1, 0, 1f))
        navBar = bottomBar()
        root.addView(navBar)
        setContentView(root)
        handleIntent(intent)
        val savedTab = getSharedPreferences("nexo-settings", MODE_PRIVATE)
            .getString("tab", "feed") ?: "feed"
        showTab(if (intent?.action == Intent.ACTION_MAIN) savedTab else currentTab)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent); setIntent(intent); handleIntent(intent); showTab("inbox")
    }

    override fun onDestroy() {
        videoView?.stopPlayback(); audioPlayer?.release(); super.onDestroy()
    }

    private fun requestMediaPermissions() {
        val perms = if (Build.VERSION.SDK_INT >= 33) arrayOf(
            Manifest.permission.READ_MEDIA_VIDEO, Manifest.permission.READ_MEDIA_AUDIO,
            Manifest.permission.READ_MEDIA_IMAGES
        ) else arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
        val missing = perms.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
        if (missing.isNotEmpty()) requestPermissions(missing.toTypedArray(), 7)
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun rounded(color: Int, radius: Int = 18, stroke: Int = 0): android.graphics.drawable.GradientDrawable =
        android.graphics.drawable.GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radius).toFloat()
            if (stroke != 0) setStroke(dp(1), stroke)
        }

    private fun iconAction(glyph: String, description: String, action: () -> Unit): TextView =
        TextView(this).apply {
            text = glyph
            contentDescription = description
            textSize = 24f
            gravity = Gravity.CENTER
            setTextColor(theme.text)
            background = rounded(card, 16, Color.argb(28, 255, 255, 255))
            layoutParams = LinearLayout.LayoutParams(dp(44), dp(44)).apply {
                marginStart = dp(8)
            }
            setOnClickListener { action() }
        }

    private fun bottomBar(): LinearLayout {
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setBackgroundColor(card)
            setPadding(dp(6), dp(8), dp(6), dp(10))
            elevation = dp(12).toFloat()
        }
        val tabs = listOf(
            Triple("feed", "⌂", "الرئيسية"),
            Triple("inbox", "↓", "الوارد"),
            Triple("movies", "▣", "ملخصات"),
            Triple("podcast", "♫", "صوتيات"),
            Triple("books", "▤", "كتب"),
            Triple("files", "▦", "مكتبتي")
        )
        for ((key, glyph, title) in tabs) {
            val active = currentTab == key
            val item = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
                tag = key
                background = if (active) rounded(Color.argb(34,
                    Color.red(accent), Color.green(accent), Color.blue(accent)), 16) else null
                setPadding(2, dp(5), 2, dp(4))
                setOnClickListener { showTab(key) }
            }
            item.addView(TextView(this).apply {
                text = glyph; textSize = 21f; gravity = Gravity.CENTER
                setTextColor(if (active) accent else theme.muted)
                typeface = Typeface.DEFAULT_BOLD
            })
            item.addView(TextView(this).apply {
                text = title; textSize = 9.5f; gravity = Gravity.CENTER
                setTextColor(if (active) accent else theme.muted)
                typeface = if (active) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
            })
            bar.addView(item, LinearLayout.LayoutParams(0, dp(54), 1f))
        }
        return bar
    }

    private fun refreshNavSelection() {
        if (!::navBar.isInitialized) return
        for (i in 0 until navBar.childCount) {
            val item = navBar.getChildAt(i) as? LinearLayout ?: continue
            val active = item.tag == currentTab
            item.background = if (active) rounded(Color.argb(34,
                Color.red(accent), Color.green(accent), Color.blue(accent)), 16) else null
            (item.getChildAt(0) as? TextView)?.setTextColor(if (active) accent else theme.muted)
            (item.getChildAt(1) as? TextView)?.apply {
                setTextColor(if (active) accent else theme.muted)
                typeface = if (active) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
            }
        }
    }

    private fun showTab(tab: String) {
        currentTab = tab
        if (::navBar.isInitialized) refreshNavSelection()
        getSharedPreferences("nexo-settings", MODE_PRIVATE).edit().putString("tab", tab).apply()
        videoView?.pause(); audioPlayer?.pause()
        content.removeAllViews()
        val view = when (tab) {
            "themes" -> themesView()
            "feed" -> feedView()
            "inbox" -> inboxView()
            "movies" -> sectionView("movies", "ملخصات أفلام",
                "أضف RSS قناة/قائمة تملك حق متابعتها. يوتيوب: https://www.youtube.com/feeds/videos.xml?channel_id=CHANNEL_ID",
                listOf("عربي", "English", "हिन्दी", "日本語", "中文", "أخرى"))
            "podcast" -> sectionView("podcast", "بودكاست",
                "أضف رابط RSS رسمي من الناشر، وستظهر الحلقات مع تحميل المرفق الصوتي من المصدر.",
                listOf("عربي", "English", "أخرى"))
            "books" -> sectionView("books", "كتب إلكترونية",
                "مكتبة من مصادر مشروعة: مجال عام/مرخص/ملفاتك. لا كتب مقرصنة.",
                listOf("عربي", "English", "أخرى"))
            else -> filesView()
        }
        content.addView(view)
    }

    // ---------- storage ----------
    private fun storeFile() = File(filesDir, "nexo-items.tsv")
    private fun sourcesFile() = File(filesDir, "nexo-sources.tsv")
    private fun saveItems() {
        try { storeFile().writeText(items.joinToString("\n") { it.serialize() }) } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "storage or media operation", e) }
    }
    private fun loadItems() {
        items.clear()
        try {
            if (storeFile().exists()) storeFile().readLines()
                .mapNotNull { NexoItem.deserialize(it) }.forEach { items.add(it) }
        } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "storage or media operation", e) }
    }
    private fun saveSources() {
        try {
            sourcesFile().writeText(sources.joinToString("\n") {
                listOf(it.first, it.second, it.third).joinToString("\t") { s ->
                    java.net.URLEncoder.encode(s, "UTF-8")
                }
            })
        } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "storage or media operation", e) }
    }
    private fun loadSources() {
        sources.clear()
        try {
            if (sourcesFile().exists()) sourcesFile().readLines().forEach { line ->
                val p = line.split("\t").map { java.net.URLDecoder.decode(it, "UTF-8") }
                if (p.size >= 3) sources.add(Triple(p[0], p[1], p[2]))
            }
        } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "storage or media operation", e) }
        if (sources.none { it.first == "books" }) {
            sources.add(Triple("books", "English",
                "https://www.gutenberg.org/ebooks/search.opds/?sort_order=downloads"))
        }
    }
    private fun downloadDir(): File {
        val base = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
        return File(base, "NEXO").apply { mkdirs() }
    }

    // ---------- share / intents ----------
    private fun handleIntent(intent: Intent?) {
        if (intent == null) return
        when (intent.action) {
            Intent.ACTION_SEND -> {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT)
                val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)
                val stream: Uri? = if (Build.VERSION.SDK_INT >= 33)
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else @Suppress("DEPRECATION") intent.getParcelableExtra(Intent.EXTRA_STREAM)
                if (stream != null) importUri(stream, subject)
                NexoCore.extractUrls(text).forEach { addUrl(it, subject ?: "", "inbox", prompt = true) }
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val streams: ArrayList<Uri>? = if (Build.VERSION.SDK_INT >= 33)
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else @Suppress("DEPRECATION") intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                streams?.forEach { importUri(it, null) }
                NexoCore.extractUrls(intent.getStringExtra(Intent.EXTRA_TEXT))
                    .forEach { addUrl(it, "", "inbox", prompt = false) }
            }
            Intent.ACTION_VIEW -> intent.dataString?.let {
                if (it.startsWith("http")) addUrl(it, "", "inbox", prompt = true)
            }
        }
    }

    private fun addUrl(url: String, title: String, section: String, prompt: Boolean,
                       enclosure: Boolean = false, language: String = ""): NexoItem {
        items.firstOrNull { it.url == url && it.section == section }?.let { return it }
        val kind = NexoCore.classify(url)
        val item = NexoItem(
            title = title.ifBlank { NexoCore.titleFromUrl(url) }, url = url, kind = kind,
            source = NexoCore.hostOf(url), rights = NexoCore.rightsFor(kind, enclosure),
            language = language, section = section,
            status = if (kind == MediaKind.LINK_ONLY) "محفوظ كرابط" else "جاهز للتحميل"
        )
        items.add(0, item); saveItems()
        if (prompt) showDownloadChoice(item)
        return item
    }

    private fun showDownloadChoice(item: NexoItem) {
        val options = if (item.kind == MediaKind.LINK_ONLY)
            arrayOf("حفظ الرابط", "فتح المصدر")
        else arrayOf("تحميل الآن", "حفظ فقط", "فتح المصدر")
        AlertDialog.Builder(this)
            .setTitle(item.title.take(80))
            .setMessage("${item.source}\n${item.rights}")
            .setItems(options) { _, which ->
                when (options[which]) {
                    "تحميل الآن" -> startDownload(item)
                    "فتح المصدر" -> openUrl(item.url)
                }
                if (currentTab == "inbox") showTab("inbox")
            }
            .setNegativeButton("إغلاق", null).show()
    }

    private fun importUri(uri: Uri, titleHint: String?) {
        executor.execute {
            try {
                var name = titleHint ?: "nexo-shared"
                contentResolver.query(uri, null, null, null, null)?.use { c ->
                    val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0 && c.moveToFirst()) name = c.getString(idx) ?: name
                }
                val dest = File(downloadDir(), NexoCore.sanitizeFilename(name))
                contentResolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(dest).use { input.copyTo(it) }
                } ?: throw Exception("تعذر قراءة الملف")
                val kind = NexoCore.classify(dest.name)
                val item = NexoItem(
                    title = dest.name, localPath = dest.absolutePath, kind = kind,
                    status = "جاهز أوفلاين", source = "ملف شاركه المستخدم",
                    rights = "ملف المستخدم", downloaded = dest.length(), total = dest.length()
                )
                runOnUiThread {
                    items.add(0, item); saveItems(); toast("اتحفظ في NEXO: ${dest.name}")
                    showTab(if (kind == MediaKind.VIDEO) "feed" else "files")
                }
            } catch (e: Exception) {
                NexoDiagnostics.record(this@MainActivity, "shared file import", e)
                runOnUiThread { toast("فشل الاستيراد: ${e.message}") }
            }
        }
    }

    // ---------- download ----------
    private fun startDownload(item: NexoItem) {
        if (item.url.isBlank()) { toast("لا يوجد رابط تحميل"); return }
        if (item.kind == MediaKind.LINK_ONLY) {
            toast("ده رابط صفحة، مش ملف مباشر. اتحفظ كرابط لحفظ المصدر.")
            return
        }
        cancelFlags[item.id] = false
        item.status = "جاري التحميل"; saveItems(); refreshCurrent()
        executor.execute {
            var conn: HttpURLConnection? = null
            try {
                var url = item.url
                var redirects = 0
                while (true) {
                    conn = (URL(url).openConnection() as HttpURLConnection).apply {
                        connectTimeout = 20000; readTimeout = 30000
                        instanceFollowRedirects = false
                        setRequestProperty("User-Agent", "NEXO/1.0 Android")
                    }
                    val part = File(downloadDir(), "nexo-${item.id}.part")
                    val existing = if (part.exists()) part.length() else 0L
                    NexoCore.rangeHeader(existing)?.let { conn.setRequestProperty("Range", it) }
                    val code = conn.responseCode
                    if (code in 301..308) {
                        val loc = conn.getHeaderField("Location") ?: throw Exception("تحويل بلا عنوان")
                        url = URL(URL(url), loc).toString(); conn.disconnect()
                        if (++redirects > 5) throw Exception("تحويلات كثيرة")
                        continue
                    }
                    if (code !in 200..299) throw Exception("المصدر رد $code")
                    val ct = conn.contentType
                    val realKind = NexoCore.classify(url, ct)
                    if (realKind == MediaKind.LINK_ONLY) throw Exception("المصدر لم يرسل ملفًا مباشرًا")
                    item.kind = realKind
                    val fileName = NexoCore.guessFilename(url, conn.getHeaderField("Content-Disposition"), ct)
                    val dest = File(downloadDir(), fileName)
                    if (code == 206 && existing == 0L) {
                        throw Exception("الخادم أرسل استجابة استكمال بدون جزء محفوظ")
                    }
                    val resume = code == 206 && existing > 0L
                    if (resume) {
                        val contentRange = conn.getHeaderField("Content-Range").orEmpty()
                        if (!contentRange.startsWith("bytes $existing-")) {
                            throw Exception("استجابة الاستكمال لا تطابق حجم الجزء المحفوظ")
                        }
                    }
                    var done = if (resume) existing else 0L
                    val length = conn.contentLengthLong
                    item.total = if (length > 0) done + length else -1
                    item.localPath = dest.absolutePath
                    conn.inputStream.use { input ->
                        FileOutputStream(part, resume).use { out ->
                            val buf = ByteArray(64 * 1024)
                            var lastUi = 0L
                            while (true) {
                                if (cancelFlags[item.id] == true) throw InterruptedException("ألغاه المستخدم")
                                val n = input.read(buf); if (n < 0) break
                                out.write(buf, 0, n); done += n
                                item.downloaded = done
                                val now = System.currentTimeMillis()
                                if (now - lastUi > 700) {
                                    lastUi = now
                                    val pct = NexoCore.progressPercent(done, item.total)
                                    item.status = if (pct >= 0) "جاري التحميل $pct%" else
                                        "جاري التحميل ${NexoCore.formatBytes(done)}"
                                    runOnUiThread { refreshCurrent() }
                                }
                            }
                        }
                    }
                    if (dest.exists()) dest.delete()
                    if (!part.renameTo(dest)) { part.copyTo(dest, overwrite = true); part.delete() }
                    item.downloaded = dest.length(); item.total = dest.length()
                    item.status = "جاهز أوفلاين"
                    break
                }
            } catch (e: InterruptedException) {
                item.status = "متوقف — الاستئناف من الجزء المحفوظ"
            } catch (e: Exception) {
                NexoDiagnostics.record(this@MainActivity, "download ${item.url}", e)
                item.status = "فشل: ${e.message ?: "خطأ شبكة"}"
            } finally {
                conn?.disconnect(); saveItems()
                runOnUiThread { refreshCurrent(); toast("${item.title}: ${item.status}") }
            }
        }
    }

    private fun refreshCurrent() {
        if (currentTab in listOf("inbox", "files")) showTab(currentTab)
    }

    // ---------- UI helpers ----------
    private fun toast(msg: String) = Toast.makeText(this, msg, Toast.LENGTH_LONG).show()
    private fun openUrl(url: String) {
        try { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
        catch (e: Exception) { toast("تعذر فتح الرابط") }
    }
    private fun label(text: String, size: Float = 15f, color: Int = theme.text, bold: Boolean = false) =
        TextView(this).apply {
            this.text = text; textSize = size; setTextColor(color)
            if (bold) typeface = Typeface.DEFAULT_BOLD
            setPadding(12, 6, 12, 6)
        }
    private fun btn(text: String, bgColor: Int = accent, fg: Int = theme.onAccent, action: () -> Unit) =
        Button(this).apply {
            this.text = text
            background = rounded(bgColor, 16)
            setTextColor(fg)
            textSize = 12f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            isAllCaps = false
            elevation = dp(2).toFloat()
            setPadding(dp(12), dp(8), dp(12), dp(8))
            setOnClickListener { action() }
        }
    private fun cardView(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        background = rounded(card, 20, Color.argb(24, 255, 255, 255))
        setPadding(dp(14), dp(12), dp(14), dp(12))
        layoutParams = LinearLayout.LayoutParams(-1, -2).apply {
            setMargins(dp(10), dp(7), dp(10), dp(7))
        }
        elevation = dp(2).toFloat()
    }
    private fun scrollList(build: (LinearLayout) -> Unit): ScrollView {
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(8, 8, 8, 24) }
        build(col)
        return ScrollView(this).apply { addView(col) }
    }
    private fun itemCard(item: NexoItem, showSection: Boolean = false): LinearLayout {
        val c = cardView().apply {
            background = rounded(card, 22, Color.argb(32, 255, 255, 255))
            setPadding(dp(16), dp(14), dp(16), dp(14))
            elevation = dp(3).toFloat()
        }
        val cover = FrameLayout(this).apply {
            background = rounded(AdaptiveThemes.detect(item).accent, 16)
            layoutParams = LinearLayout.LayoutParams(-1, dp(112)).apply {
                bottomMargin = dp(12)
            }
        }
        val symbol = when (item.kind) {
            MediaKind.VIDEO -> "▶"
            MediaKind.AUDIO -> "♫"
            MediaKind.DOCUMENT -> "▤"
            else -> "↗"
        }
        val coverImage = ImageView(this).apply {
            scaleType = ImageView.ScaleType.CENTER_CROP
            background = rounded(AdaptiveThemes.detect(item).accent, 16)
            contentDescription = "غلاف ${item.title}"
        }
        cover.addView(coverImage, FrameLayout.LayoutParams(-1, -1))
        cover.addView(TextView(this).apply {
            text = symbol; textSize = 42f; gravity = Gravity.CENTER
            setTextColor(AdaptiveThemes.detect(item).onAccent)
            typeface = Typeface.DEFAULT_BOLD
            alpha = if (item.coverUrl.isBlank()) 1f else 0.16f
        }, FrameLayout.LayoutParams(-1, -1))
        if (item.coverUrl.startsWith("https://")) {
            executor.execute {
                try {
                    val connection = URL(item.coverUrl).openConnection().apply {
                        connectTimeout = 10000
                        readTimeout = 12000
                        setRequestProperty("User-Agent", "NEXO/1.1 Android")
                    }
                    val options = BitmapFactory.Options().apply { inSampleSize = 2 }
                    val bitmap = connection.getInputStream().use {
                        BitmapFactory.decodeStream(it, null, options)
                    }
                    if (bitmap != null) runOnUiThread {
                        if (coverImage.parent != null) coverImage.setImageBitmap(bitmap)
                    }
                } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "cover image load", e) }
            }
        }
        cover.addView(TextView(this).apply {
            text = "NEXO  •  ${AdaptiveThemes.detect(item).name}"
            textSize = 10f; setTextColor(AdaptiveThemes.detect(item).onAccent)
            setPadding(dp(10), dp(6), dp(10), dp(6))
            background = rounded(Color.argb(48, 0, 0, 0), 12)
        }, FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.END).apply {
            setMargins(0, 0, dp(8), dp(8))
        })
        c.addView(cover)
        c.addView(label(item.title, 16f, theme.text, true))
        val meta = buildString {
            append(item.kind.name); append("  ·  "); append(item.status)
            if (item.total > 0) append("  ·  ").append(NexoCore.formatBytes(item.total))
            if (item.language.isNotBlank()) append("  ·  ").append(item.language)
            if (showSection) append("  ·  ").append(item.section)
        }
        c.addView(label(meta, 11f, accent))
        if (item.source.isNotBlank()) c.addView(label("المصدر: ${item.source}", 11f, theme.muted))
        c.addView(label(item.rights, 10f, theme.muted))
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        val local = item.localPath.takeIf { it.isNotBlank() && File(it).exists() }
        if (local != null) row.addView(btn("تشغيل") { openLocal(item) })
        if (item.kind != MediaKind.LINK_ONLY && item.url.isNotBlank() &&
            !item.status.startsWith("جاري")) row.addView(btn("تحميل") { startDownload(item) })
        if (item.status.startsWith("جاري")) row.addView(btn("إلغاء", accent2) {
            cancelFlags[item.id] = true; toast("هيقف ويحتفظ بالجزء للاستئناف")
        })
        if (item.url.isNotBlank()) row.addView(btn("المصدر", card, theme.text) { openUrl(item.url) })
        row.addView(btn("حذف", theme.danger, theme.onDanger) {
            items.remove(item); saveItems(); refreshCurrent()
        })
        c.addView(row)
        return c
    }
    private fun openLocal(item: NexoItem) {
        val f = File(item.localPath)
        if (!f.exists()) { toast("الملف غير موجود"); return }
        when (item.kind) {
            MediaKind.VIDEO, MediaKind.AUDIO -> playScreen(item)
            else -> {
                val mime = when (f.extension.lowercase()) {
                    "pdf" -> "application/pdf"; "epub" -> "application/epub+zip"
                    "jpg", "jpeg" -> "image/jpeg"; "png" -> "image/png"; else -> "*/*"
                }
                try {
                    val uri = androidxFileUri(f)
                    startActivity(Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, mime); addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    })
                } catch (e: Exception) { toast("لا يوجد قارئ مناسب لهذا النوع على الجهاز") }
            }
        }
    }
    private fun androidxFileUri(f: File): Uri =
        Uri.parse("content://com.nexo.app.files/" + Uri.encode(f.absolutePath))


    // ---------- Themes / settings ----------
    private fun themesView(): View = scrollList { col ->
        col.addView(label("ثيمات NEXO", 20f, theme.text, true))
        col.addView(label("اختر شكلك. الاختيار بيتحفظ ويتطبق على الخلاصة والوارد والأقسام وملفاتي فورًا.", 13f, theme.muted))
        val adaptiveCard = cardView()
        adaptiveCard.addView(label("ثيمات متكيفة مع المصدر", 17f, theme.text, true))
        adaptiveCard.addView(label("كل مقطع ياخد تخطيطًا مناسبًا لمصدره داخل هوية NEXO، من غير شعارات منصات. التبديل بيحصل بين المقاطع، مش فجأة أثناء المشاهدة.", 12f, theme.muted))
        val autoSwitch = Switch(this).apply {
            text = "التكيف التلقائي مع المصدر"; isChecked = adaptiveAuto
            setTextColor(theme.text); textSize = 15f
            setOnCheckedChangeListener { _, checked ->
                adaptiveAuto = checked
                getSharedPreferences("nexo-settings", MODE_PRIVATE).edit()
                    .putBoolean("adaptive_auto", checked).apply()
                toast(if (checked) "التكيف التلقائي شغال" else "التكيف التلقائي مقفول — اختر تخطيطًا يدويًا")
                showTab("themes")
            }
        }
        adaptiveCard.addView(autoSwitch)
        adaptiveCard.addView(label(
            if (adaptiveAuto) "الوضع الحالي: تلقائي حسب مصدر كل مقطع"
            else "الوضع الحالي: يدوي — ${AdaptiveThemes.byId(adaptiveManual).name}",
            13f, accent))
        AdaptiveThemes.all.forEach { layout ->
            val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            r.addView(label("${layout.name} — ${layout.description}", 12f, theme.text),
                LinearLayout.LayoutParams(0, -2, 1f))
            r.addView(Button(this).apply {
                text = if (!adaptiveAuto && adaptiveManual == layout.id) "✓ يدوي" else "يدوي"
                setBackgroundColor(layout.accent); setTextColor(layout.onAccent); textSize = 12f
                setOnClickListener {
                    adaptiveAuto = false; adaptiveManual = layout.id
                    getSharedPreferences("nexo-settings", MODE_PRIVATE).edit()
                        .putBoolean("adaptive_auto", false)
                        .putString("adaptive_manual", layout.id).apply()
                    toast("تخطيط يدوي: ${layout.name}")
                    showTab("themes")
                }
            })
            adaptiveCard.addView(r)
        }
        col.addView(adaptiveCard)
        NexoThemes.all.forEach { t ->
            val c = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL; setBackgroundColor(t.card)
                setPadding(16, 14, 16, 14)
                layoutParams = LinearLayout.LayoutParams(-1, -2).apply { setMargins(12, 8, 12, 8) }
            }
            val titleRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            titleRow.addView(TextView(this).apply {
                text = (if (t.id == theme.id) "✓ " else "") + t.name
                textSize = 18f; setTextColor(t.text); typeface = Typeface.DEFAULT_BOLD
                setPadding(8, 6, 8, 6)
            }, LinearLayout.LayoutParams(0, -2, 1f))
            titleRow.addView(TextView(this).apply {
                text = if (t.dark) "داكن" else "فاتح"; textSize = 12f
                setTextColor(t.onAccent); setBackgroundColor(t.accent); setPadding(14, 6, 14, 6)
            })
            c.addView(titleRow)
            c.addView(TextView(this).apply {
                text = t.description; textSize = 13f; setTextColor(t.muted); setPadding(8, 4, 8, 8)
            })
            val swatches = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            listOf(t.bg, t.card, t.accent, t.accent2, t.text).forEach { color ->
                swatches.addView(View(this).apply { setBackgroundColor(color) },
                    LinearLayout.LayoutParams(0, 36, 1f).apply { setMargins(3, 4, 3, 8) })
            }
            c.addView(swatches)
            c.addView(Button(this).apply {
                text = if (t.id == theme.id) "الثيم الحالي" else "تطبيق ${t.name}"
                setBackgroundColor(t.accent); setTextColor(t.onAccent); textSize = 14f
                isEnabled = t.id != theme.id
                setOnClickListener {
                    getSharedPreferences("nexo-settings", MODE_PRIVATE).edit()
                        .putString("theme_id", t.id).putString("tab", "themes").apply()
                    toast("اتطبق ثيم ${t.name}")
                    recreate()
                }
            })
            col.addView(c)
        }
        col.addView(btn("مشاركة تقرير الأخطاء", card, theme.text) {
            val share = NexoDiagnostics.shareIntent(this@MainActivity)
            startActivity(Intent.createChooser(share, "مشاركة تقرير أخطاء NEXO"))
        })
        col.addView(label("التقرير محفوظ محليًا فقط، ولا يُرسل إلا لما تختار مشاركته.", 11f, theme.muted))
    }

    // ---------- Feed ----------
    private fun collectFeedVideos(): List<NexoItem> {
        val out = mutableListOf<NexoItem>()
        items.filter { it.kind == MediaKind.VIDEO && it.localPath.isNotBlank() && File(it.localPath).exists() }
            .forEach { out.add(it) }
        try {
            val uri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
            val proj = arrayOf(MediaStore.Video.Media._ID, MediaStore.Video.Media.DISPLAY_NAME,
                MediaStore.Video.Media.DATA, MediaStore.Video.Media.SIZE)
            contentResolver.query(uri, proj, null, null,
                MediaStore.Video.Media.DATE_MODIFIED + " DESC")?.use { c ->
                var n = 0
                while (c.moveToNext() && n < 100) {
                    val path = c.getString(2) ?: continue
                    if (out.any { it.localPath == path }) continue
                    out.add(NexoItem(title = c.getString(1) ?: File(path).name, localPath = path,
                        kind = MediaKind.VIDEO, status = "على الجهاز", source = "مكتبة الجهاز",
                        rights = "ملف على جهاز المستخدم", total = c.getLong(3)))
                    n++
                }
            }
        } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "storage or media operation", e) }
        return out
    }

    private fun feedView(): View {
        feedVideos = collectFeedVideos()
        val frame = FrameLayout(this).apply { setBackgroundColor(if (feedVideos.isEmpty()) bg else Color.BLACK) }
        if (feedVideos.isEmpty()) {
            val canvas = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
                setPadding(dp(24), dp(12), dp(24), dp(18))
            }
            val artwork = FrameLayout(this).apply {
                background = rounded(Color.rgb(20, 34, 54), 34)
                layoutParams = LinearLayout.LayoutParams(-1, dp(238)).apply {
                    setMargins(dp(2), dp(8), dp(2), dp(22))
                }
            }
            val halo = TextView(this).apply {
                text = "✦"
                textSize = 112f
                gravity = Gravity.CENTER
                setTextColor(0xFF65DDF5.toInt())
                alpha = 0.92f
            }
            artwork.addView(halo, FrameLayout.LayoutParams(-1, -1))
            val orbit = TextView(this).apply {
                text = "▶"
                textSize = 34f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
                background = rounded(0xFF147D91.toInt(), 28)
                elevation = dp(12).toFloat()
            }
            artwork.addView(orbit, FrameLayout.LayoutParams(dp(72), dp(72), Gravity.CENTER))
            artwork.addView(TextView(this).apply {
                text = "YOUR WORLD • OFFLINE"
                textSize = 10f
                letterSpacing = 0.16f
                typeface = Typeface.DEFAULT_BOLD
                setTextColor(0xFF9CEBFA.toInt())
                gravity = Gravity.CENTER
            }, FrameLayout.LayoutParams(-1, dp(28), Gravity.BOTTOM))
            canvas.addView(artwork)
            canvas.addView(label("كل اللي بتحبه… في مكان واحد", 23f, theme.text, true).apply {
                gravity = Gravity.CENTER
                setPadding(dp(8), dp(4), dp(8), dp(8))
            })
            canvas.addView(label(
                "ابدأ بمشاركة فيديو أو حفظ ملف أو إضافة مصدر. محتواك الجاهز هيتجمع هنا في خلاصة عمودية تقدر تتصفحها حتى من غير إنترنت.",
                14f, theme.muted).apply { gravity = Gravity.CENTER; setPadding(dp(8), 0, dp(8), dp(16)) })
            val primary = btn("＋  أضف أول محتوى") { showTab("inbox") }.apply {
                textSize = 15f
                background = rounded(accent, 18)
                setPadding(dp(16), dp(10), dp(16), dp(10))
            }
            canvas.addView(primary, LinearLayout.LayoutParams(-1, dp(54)).apply {
                setMargins(dp(4), dp(4), dp(4), dp(10))
            })
            val secondary = btn("استيراد من الجهاز", card, theme.text) { showTab("files") }.apply {
                background = rounded(card, 18, Color.argb(40, 255, 255, 255))
                setPadding(dp(12), dp(8), dp(12), dp(8))
            }
            canvas.addView(secondary, LinearLayout.LayoutParams(-1, dp(50)).apply {
                setMargins(dp(4), 0, dp(4), dp(12))
            })
            val hint = TextView(this).apply {
                text = "مشاركة  •  تحميل مشروع  •  مكتبة أوفلاين"
                textSize = 11f
                gravity = Gravity.CENTER
                setTextColor(theme.muted)
            }
            canvas.addView(hint)
            frame.addView(canvas, FrameLayout.LayoutParams(-1, -1))
            return frame
        }
        if (feedIndex >= feedVideos.size) feedIndex = 0
        val item = feedVideos[feedIndex]
        // Layout resolves once per clip entry; never moves buttons mid-playback.
        val layout = AdaptiveThemes.resolve(adaptiveAuto, adaptiveManual, item)
        val vv = VideoView(this)
        videoView = vv
        vv.setVideoPath(item.localPath)
        vv.setOnPreparedListener { it.isLooping = true; vv.start() }
        vv.setOnErrorListener { _, _, _ -> toast("تعذر تشغيل هذا الفيديو"); true }
        frame.addView(vv, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))

        // NEXO badge: identity stays ours, source is factual text only.
        val badge = TextView(this).apply {
            text = "NEXO • ${layout.name}" + if (adaptiveAuto) " • تلقائي" else " • يدوي"
            textSize = 12f; typeface = Typeface.DEFAULT_BOLD
            setTextColor(layout.onAccent); setBackgroundColor(layout.accent)
            setPadding(18, 8, 18, 8)
        }
        frame.addView(badge, FrameLayout.LayoutParams(-2, -2,
            Gravity.TOP or Gravity.CENTER_HORIZONTAL).apply { topMargin = 14 })

        fun goNext() { feedDirection = 1; feedIndex = (feedIndex + 1) % feedVideos.size; showTab("feed") }
        fun goPrev() {
            feedDirection = -1
            feedIndex = if (feedIndex == 0) feedVideos.size - 1 else feedIndex - 1; showTab("feed")
        }
        fun sideButton(text: String, action: () -> Unit) = Button(this).apply {
            this.text = text
            textSize = 10f
            isAllCaps = false
            background = rounded(Color.argb(205, 15, 22, 34), 16,
                Color.argb(70, 255, 255, 255))
            setTextColor(Color.WHITE)
            setPadding(dp(4), dp(4), dp(4), dp(4))
            setOnClickListener { action() }
            layoutParams = LinearLayout.LayoutParams(dp(68), dp(58)).apply {
                setMargins(dp(4), dp(5), dp(4), dp(5))
            }
        }

        if (layout.buttonSide != ButtonSide.BOTTOM) {
            val rail = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER
                setPadding(6, 6, 6, 6)
            }
            rail.addView(sideButton("التالي ↓") { goNext() })
            rail.addView(sideButton("السابق ↑") { goPrev() })
            rail.addView(sideButton("تشغيل ⏯") { if (vv.isPlaying) vv.pause() else vv.start() })
            if (item.url.isNotBlank()) rail.addView(sideButton("المصدر ↗") { openUrl(item.url) })
            val gravity = Gravity.CENTER_VERTICAL or
                if (layout.buttonSide == ButtonSide.END) Gravity.RIGHT else Gravity.LEFT
            frame.addView(rail, FrameLayout.LayoutParams(-2, -2, gravity))
        }

        val overlay = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL; setPadding(20, 16, 20, 16)
            setBackgroundColor(Color.argb(150, 0, 0, 0))
        }
        overlay.addView(label("${feedIndex + 1}/${feedVideos.size}  •  ${item.title}", 16f, Color.WHITE, true))
        overlay.addView(label("المصدر: ${item.source} • ${item.rights}", 12f, layout.accent))
        if (layout.buttonSide == ButtonSide.BOTTOM) {
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            row.addView(btn("التالي ↓", layout.accent, layout.onAccent) { goNext() })
            row.addView(btn("السابق ↑", card, theme.text) { goPrev() })
            row.addView(btn("تشغيل/إيقاف", accent2) { if (vv.isPlaying) vv.pause() else vv.start() })
            if (item.url.isNotBlank()) row.addView(btn("المصدر", card, theme.text) { openUrl(item.url) })
            overlay.addView(row)
        } else {
            // Play/pause also stays in the safe bottom zone on side-rail layouts.
            overlay.addView(btn("تشغيل/إيقاف", layout.accent, layout.onAccent) {
                if (vv.isPlaying) vv.pause() else vv.start()
            })
        }
        val overlayGravity = if (layout.infoPosition == InfoPosition.TOP)
            Gravity.TOP else Gravity.BOTTOM
        frame.addView(overlay, FrameLayout.LayoutParams(-1, -2, overlayGravity).apply {
            if (layout.infoPosition == InfoPosition.TOP) topMargin = 64
        })

        // Transition between clips according to source layout.
        vv.alpha = 0f
        when (layout.transition) {
            NexoTransition.SLIDE_VERTICAL -> {
                vv.translationY = 260f * feedDirection
                vv.animate().alpha(1f).translationY(0f).setDuration(layout.transitionMs).start()
            }
            NexoTransition.FADE ->
                vv.animate().alpha(1f).setDuration(layout.transitionMs).start()
            NexoTransition.SCALE -> {
                vv.scaleX = 0.92f; vv.scaleY = 0.92f
                vv.animate().alpha(1f).scaleX(1f).scaleY(1f).setDuration(layout.transitionMs).start()
            }
            NexoTransition.PAGE -> {
                vv.translationX = 320f * feedDirection
                vv.animate().alpha(1f).translationX(0f).setDuration(layout.transitionMs).start()
            }
        }

        frame.setOnTouchListener { _, e ->
            when (e.action) {
                MotionEvent.ACTION_DOWN -> downY = e.y
                MotionEvent.ACTION_UP -> {
                    val dy = e.y - downY
                    if (abs(dy) > 120) { if (dy < 0) goNext() else goPrev() }
                }
            }
            true
        }
        return frame
    }

    // ---------- Inbox ----------
    private fun inboxView(): View = scrollList { col ->
        col.addView(label("صندوق الوارد والتحميل", 20f, theme.text, true))
        col.addView(label("الصق رابط ملف مباشر (فيديو/صوت/مستند) أو شاركه إلى NEXO من أي برنامج. روابط صفحات يوتيوب وإنستجرام وفيسبوك تتحفظ كمصدر فقط في V1.0.", 13f, theme.muted))
        val input = EditText(this).apply {
            hint = "https://example.com/video.mp4"; setTextColor(theme.text)
            setHintTextColor(theme.muted); setBackgroundColor(card); setPadding(16, 16, 16, 16)
        }
        col.addView(input)
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        row.addView(btn("إضافة وتحميل") {
            val urls = NexoCore.extractUrls(input.text.toString())
            if (urls.isEmpty()) toast("الصق رابطًا صحيحًا يبدأ بـ http")
            urls.forEach { val item = addUrl(it, "", "inbox", prompt = false); startDownload(item) }
            showTab("inbox")
        })
        row.addView(btn("حفظ رابط فقط", accent2) {
            NexoCore.extractUrls(input.text.toString()).forEach { addUrl(it, "", "inbox", prompt = false) }
            showTab("inbox")
        })
        col.addView(row)
        if (items.isEmpty()) col.addView(label("مفيش عناصر لسه. شارك أول رابط إلى NEXO.", 15f, theme.muted))
        items.forEach { col.addView(itemCard(it, showSection = true)) }
    }

    // ---------- Sections: movies / podcast / books ----------
    private fun sectionView(section: String, title: String, help: String, languages: List<String>): View =
        scrollList { col ->
            col.addView(label(title, 20f, theme.text, true))
            col.addView(label(help, 13f, theme.muted))
            val sectionLayout = AdaptiveThemes.detect("", "", section,
                if (section == "podcast") MediaKind.AUDIO else if (section == "books") MediaKind.DOCUMENT else MediaKind.VIDEO)
            col.addView(TextView(this).apply {
                text = "NEXO • ${sectionLayout.name} — ${sectionLayout.description}"
                textSize = 13f; setTextColor(sectionLayout.onAccent)
                setBackgroundColor(sectionLayout.accent); setPadding(16, 12, 16, 12)
            })
            val langSpinner = Spinner(this).apply {
                adapter = ArrayAdapter(this@MainActivity, android.R.layout.simple_spinner_dropdown_item, languages)
                setBackgroundColor(card)
            }
            col.addView(langSpinner)
            val input = EditText(this).apply {
                hint = "رابط RSS / OPDS / قناة"; setTextColor(theme.text)
                setHintTextColor(theme.muted); setBackgroundColor(card); setPadding(16, 16, 16, 16)
            }
            col.addView(input)
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            row.addView(btn("إضافة مصدر وجلب") {
                val url = input.text.toString().trim()
                if (!url.startsWith("http")) { toast("أدخل رابط مصدر صحيح"); return@btn }
                val lang = langSpinner.selectedItem.toString()
                if (sources.none { it.first == section && it.third == url }) {
                    sources.add(Triple(section, lang, url)); saveSources()
                }
                fetchSource(section, lang, url)
            })
            if (section == "books") row.addView(btn("Project Gutenberg", accent2) {
                fetchSource(section, "English",
                    "https://www.gutenberg.org/ebooks/search.opds/?sort_order=downloads")
            })
            col.addView(row)
            val mySources = sources.filter { it.first == section }
            if (mySources.isNotEmpty()) {
                col.addView(label("مصادرك (${mySources.size})", 16f, accent, true))
                mySources.forEach { s ->
                    val r = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
                    r.addView(label("${s.second} • ${NexoCore.hostOf(s.third)}", 12f, theme.muted),
                        LinearLayout.LayoutParams(0, -2, 1f))
                    r.addView(btn("جلب") { fetchSource(s.first, s.second, s.third) })
                    r.addView(btn("حذف", theme.danger, theme.onDanger) {
                        sources.remove(s); saveSources(); showTab(section)
                    })
                    col.addView(r)
                }
            }
            val sectionItems = items.filter { it.section == section }
            if (sectionItems.isEmpty()) col.addView(label("القسم جاهز. أضف مصدرًا مشروعًا واجلبه، وهتظهر البطاقات هنا بأغلفة/أسماء وخيارات تحميل بحسب حق المصدر.", 14f, theme.muted))
            sectionItems.forEach { col.addView(itemCard(it)) }
        }

    private fun fetchSource(section: String, language: String, sourceUrl: String) {
        toast("جاري جلب المصدر...")
        executor.execute {
            try {
                val conn = (URL(sourceUrl).openConnection() as HttpURLConnection).apply {
                    connectTimeout = 20000; readTimeout = 30000
                    setRequestProperty("User-Agent", "NEXO/1.0 Android")
                    setRequestProperty("Accept", "application/rss+xml, application/atom+xml, application/xml, text/xml")
                }
                val code = conn.responseCode
                if (code !in 200..299) throw Exception("المصدر رد $code")
                val xml = conn.inputStream.bufferedReader(Charsets.UTF_8).readText()
                conn.disconnect()
                val entries = NexoCore.parseFeed(xml, 100)
                if (entries.isEmpty()) throw Exception("لم أجد عناصر RSS/OPDS في هذا الرابط")
                runOnUiThread {
                    var added = 0
                    entries.forEach { e ->
                        val downloadUrl = NexoCore.resolveUrl(sourceUrl, e.enclosure)
                        val pageUrl = NexoCore.resolveUrl(sourceUrl, e.link.ifBlank { downloadUrl })
                        val kind = if (downloadUrl.isNotBlank()) NexoCore.classify(downloadUrl)
                        else NexoCore.classify(pageUrl)
                        val url = downloadUrl.ifBlank { pageUrl }
                        if (items.none { it.url == url && it.section == section }) {
                            items.add(NexoItem(
                                title = e.title, url = url, kind = kind,
                                status = if (kind == MediaKind.LINK_ONLY) "اكتشاف — افتح المصدر" else "جاهز للتحميل من الناشر",
                                source = NexoCore.hostOf(sourceUrl) + if (pageUrl != url) " • $pageUrl" else "",
                                rights = NexoCore.rightsFor(kind, downloadUrl.isNotBlank()),
                                language = language, section = section,
                                coverUrl = NexoCore.resolveUrl(sourceUrl, e.image)
                            ))
                            added++
                        }
                    }
                    saveItems(); showTab(section)
                    toast("وصل ${entries.size} عنصر، جديد $added")
                }
            } catch (e: Exception) {
                NexoDiagnostics.record(this@MainActivity, "feed fetch ${sourceUrl}", e)
                runOnUiThread { toast("فشل جلب المصدر: ${e.message}") }
            }
        }
    }

    // ---------- Files / library ----------
    private fun filesView(): View = scrollList { col ->
        col.addView(label("ملفاتي ومكتبة NEXO", 20f, theme.text, true))
        col.addView(label("مكان الحفظ: ${downloadDir().absolutePath}", 11f, theme.muted))
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        row.addView(btn("استورد ملفًا") {
            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE); type = "*/*"
            }
            try { startActivityForResult(intent, 42) } catch (e: Exception) { toast("تعذر فتح منتقي الملفات") }
        })
        row.addView(btn("صلاحية الوسائط", accent2) { requestMediaPermissions() })
        col.addView(row)
        val files = downloadDir().listFiles()?.sortedByDescending { it.lastModified() } ?: emptyList()
        if (files.isEmpty()) col.addView(label("مفيش ملفات محملة لسه.", 15f, theme.muted))
        files.forEach { f ->
            val item = items.firstOrNull { it.localPath == f.absolutePath } ?: NexoItem(
                title = f.name, localPath = f.absolutePath, kind = NexoCore.classify(f.name),
                status = if (f.name.endsWith(".part")) "جزء تحميل للاستئناف" else "جاهز أوفلاين",
                source = "مكتبة NEXO", rights = "ملف على الجهاز",
                downloaded = f.length(), total = f.length(), section = "files"
            )
            col.addView(itemCard(item))
        }
        col.addView(label("فيديوهات الجهاز تظهر في الخلاصة بعد منح صلاحية الوسائط.", 12f, theme.muted))
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 42 && resultCode == RESULT_OK) data?.data?.let { importUri(it, null) }
    }

    // ---------- Player ----------
    private fun playScreen(item: NexoItem) {
        content.removeAllViews()
        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL; setBackgroundColor(bg); setPadding(16, 16, 16, 16)
        }
        col.addView(label(item.title, 18f, theme.text, true))
        val playLayout = AdaptiveThemes.resolve(adaptiveAuto, adaptiveManual, item)
        col.addView(label("NEXO • ${playLayout.name} • المصدر: ${item.source}", 12f, playLayout.accent))
        if (item.kind == MediaKind.VIDEO) {
            val vv = VideoView(this); videoView = vv
            vv.setVideoPath(item.localPath)
            vv.setMediaController(MediaController(this).apply { setAnchorView(vv) })
            vv.setOnPreparedListener { vv.start() }
            col.addView(vv, LinearLayout.LayoutParams(-1, 0, 1f))
        } else {
            audioPlayer?.release()
            val mp = MediaPlayer(); audioPlayer = mp
            try {
                mp.setDataSource(item.localPath); mp.prepare(); mp.start()
            } catch (e: Exception) { toast("تعذر تشغيل الصوت: ${e.message}") }
            col.addView(label("🎵 جاري تشغيل الصوت", 20f, accent), LinearLayout.LayoutParams(-1, 0, 1f))
            val seek = SeekBar(this)
            col.addView(seek)
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            row.addView(btn("تشغيل/إيقاف") { if (mp.isPlaying) mp.pause() else mp.start() })
            row.addView(btn("-10 ثوانٍ", card, theme.text) { mp.seekTo((mp.currentPosition - 10000).coerceAtLeast(0)) })
            row.addView(btn("+10 ثوانٍ", card, theme.text) { mp.seekTo(mp.currentPosition + 10000) })
            col.addView(row)
            executor.execute {
                while (audioPlayer == mp) {
                    try {
                        if (mp.duration > 0) runOnUiThread {
                            seek.max = mp.duration; seek.progress = mp.currentPosition
                        }
                    } catch (e: Exception) { break }
                    Thread.sleep(700)
                }
            }
            seek.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(s: SeekBar?, p: Int, fromUser: Boolean) {
                    if (fromUser) try { mp.seekTo(p) } catch (e: Exception) { NexoDiagnostics.record(this@MainActivity, "storage or media operation", e) }
                }
                override fun onStartTrackingTouch(s: SeekBar?) {}
                override fun onStopTrackingTouch(s: SeekBar?) {}
            })
        }
        col.addView(btn("رجوع", accent2) { showTab(currentTab) })
        content.addView(col)
    }
}
