package com.turbodrop.turbodrop

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.WindowManager
import android.webkit.MimeTypeMap
import android.widget.Button
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.MediaController
import android.widget.TextView
import android.widget.VideoView
import androidx.core.content.FileProvider
import java.io.File

/**
 * TurboDrop Built-in Video & Audio Player:
 * - Supports BOTH:
 *   1) Encrypted TurboVault RAM localhost streams (`secure = true` -> enforces FLAG_SECURE).
 *   2) Transferred/local videos & audio files (`secure = false`, `filePath = ...`) with
 *      full Play/Pause/Seek MediaController and optional "Open in External Player" fallback.
 */
class PrivateMediaActivity : Activity() {
    private var videoView: VideoView? = null
    private var mediaController: MediaController? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val isSecureVault = intent.getBooleanExtra("secure", true)
        if (isSecureVault) {
            // Block screenshots, screen recording, and Recents thumbnail previews for Vault files.
            window.setFlags(
                WindowManager.LayoutParams.FLAG_SECURE,
                WindowManager.LayoutParams.FLAG_SECURE
            )
        }

        val streamUrl = intent.getStringExtra("streamUrl")
        val filePath = intent.getStringExtra("filePath")
        val title = intent.getStringExtra("title")
            ?: if (isSecureVault) "TurboVault Private Player" else "TurboDrop Media Player"
        val isAudio = intent.getBooleanExtra("isAudio", false)

        val playUri: Uri = when {
            !streamUrl.isNullOrBlank() -> Uri.parse(streamUrl)
            !filePath.isNullOrBlank() -> {
                val f = File(filePath)
                if (!f.exists()) {
                    finish()
                    return
                }
                try {
                    FileProvider.getUriForFile(this, "${packageName}.fileprovider", f)
                } catch (_: Throwable) {
                    Uri.fromFile(f)
                }
            }
            else -> {
                finish()
                return
            }
        }

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.parseColor("#050814"))
        }

        val vv = VideoView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
                Gravity.CENTER
            )
        }
        videoView = vv
        root.addView(vv)

        if (isAudio) {
            val audioBadge = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER
                layoutParams = FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                    Gravity.CENTER
                )
            }
            audioBadge.addView(TextView(this).apply {
                text = "🎵"
                textSize = 68f
                gravity = Gravity.CENTER
            })
            audioBadge.addView(TextView(this).apply {
                text = title
                setTextColor(Color.WHITE)
                textSize = 18f
                gravity = Gravity.CENTER
                setPadding(32, 16, 32, 8)
            })
            audioBadge.addView(TextView(this).apply {
                text = if (isSecureVault) {
                    "🔒 TurboVault Private Audio Player (Anti-Screenshot Active)"
                } else {
                    "⚡ مشغّل الصوت المدمج — TurboDrop Built-in Player"
                }
                setTextColor(Color.parseColor("#00F0FF"))
                textSize = 12f
                gravity = Gravity.CENTER
            })
            root.addView(audioBadge)
        }

        // Error fallback overlay (hidden unless codec error occurs)
        val errorBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            visibility = android.view.View.GONE
            setPadding(40, 40, 40, 40)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER
            )
        }
        val errorText = TextView(this).apply {
            text = "⚠️ تعذّر تشغيل هذا الترميز داخل المشغل المدمج"
            setTextColor(Color.WHITE)
            textSize = 15f
            gravity = Gravity.CENTER
        }
        errorBox.addView(errorText)
        if (!isSecureVault && !filePath.isNullOrBlank()) {
            val extBtn = Button(this).apply {
                text = "فتح بتطبيق خارجي (VLC / المعرض)"
                setOnClickListener { openExternalFile(filePath) }
            }
            errorBox.addView(extBtn)
        }
        root.addView(errorBox)

        // Top overlay bar with close button, title, and optional external open button
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#AA060B18"))
            setPadding(20, 42, 20, 18)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP
            )
        }

        val closeBtn = ImageButton(this).apply {
            setImageResource(android.R.drawable.ic_menu_close_clear_cancel)
            setBackgroundColor(Color.TRANSPARENT)
            setColorFilter(Color.WHITE)
            setOnClickListener { finish() }
        }
        val titleView = TextView(this).apply {
            val prefix = if (isSecureVault) "🔒 " else if (isAudio) "🎵 " else "🎬 "
            text = "$prefix$title"
            setTextColor(Color.WHITE)
            textSize = 15f
            maxLines = 1
            setPadding(14, 0, 14, 0)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        topBar.addView(closeBtn)
        topBar.addView(titleView)

        if (!isSecureVault && !filePath.isNullOrBlank()) {
            val openExtIcon = ImageButton(this).apply {
                setImageResource(android.R.drawable.ic_menu_share)
                setBackgroundColor(Color.TRANSPARENT)
                setColorFilter(Color.parseColor("#00F0FF"))
                contentDescription = "Open Externally"
                setOnClickListener { openExternalFile(filePath) }
            }
            topBar.addView(openExtIcon)
        }
        root.addView(topBar)

        setContentView(root)

        val controller = MediaController(this)
        mediaController = controller
        controller.setAnchorView(vv)
        vv.setMediaController(controller)
        vv.setVideoURI(playUri)

        root.setOnClickListener {
            controller.show(3500)
        }

        vv.setOnPreparedListener { mp ->
            mp.isLooping = false
            vv.start()
            controller.show(4000)
        }
        vv.setOnErrorListener { _, _, _ ->
            errorBox.visibility = android.view.View.VISIBLE
            true
        }
    }

    private fun openExternalFile(path: String) {
        try {
            val file = File(path)
            if (!file.exists()) return
            val uri = FileProvider.getUriForFile(this, "${packageName}.fileprovider", file)
            val ext = file.extension.lowercase()
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "video/*"
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(intent, "فتح باستخدام"))
        } catch (_: Throwable) {}
    }

    override fun onPause() {
        super.onPause()
        videoView?.pause()
    }

    override fun onDestroy() {
        videoView?.stopPlayback()
        super.onDestroy()
    }
}
