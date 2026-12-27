package com.turbodrop.turbodrop

import android.app.Activity
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.MediaController
import android.widget.TextView
import android.widget.VideoView

/**
 * Built-in Private Vault Video & Audio Player:
 * - Enforces FLAG_SECURE (blocks screenshots & screen recording).
 * - Streams directly from TurboDrop's localhost RAM-decrypted stream URL so
 *   plaintext private videos/audio NEVER touch public storage or system Gallery!
 */
class PrivateMediaActivity : Activity() {
    private var videoView: VideoView? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Block screenshots, screen recording, and Recents thumbnail previews.
        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE
        )

        val streamUrl = intent.getStringExtra("streamUrl") ?: run {
            finish()
            return
        }
        val title = intent.getStringExtra("title") ?: "TurboVault Private Player"
        val isAudio = intent.getBooleanExtra("isAudio", false)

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
                textSize = 64f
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
                text = "🔒 TurboVault Private Audio Player (Anti-Screenshot Active)"
                setTextColor(Color.parseColor("#00F0FF"))
                textSize = 12f
                gravity = Gravity.CENTER
            })
            root.addView(audioBadge)
        }

        // Top overlay bar with title + close button
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#99060B18"))
            setPadding(24, 36, 24, 20)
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
            text = "🔒 $title"
            setTextColor(Color.WHITE)
            textSize = 15f
            setPadding(16, 0, 16, 0)
        }
        topBar.addView(closeBtn)
        topBar.addView(titleView)
        root.addView(topBar)

        setContentView(root)

        val controller = MediaController(this)
        controller.setAnchorView(vv)
        vv.setMediaController(controller)
        vv.setVideoURI(Uri.parse(streamUrl))
        vv.setOnPreparedListener { mp ->
            mp.isLooping = false
            vv.start()
            controller.show(3500)
        }
        vv.setOnErrorListener { _, _, _ ->
            finish()
            true
        }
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
