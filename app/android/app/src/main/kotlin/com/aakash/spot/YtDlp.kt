package com.aakash.spot

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/** Runs yt-dlp on this phone, because YouTube refuses downloads from cloud servers. */
class YtDlp private constructor(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val downloads = Executors.newSingleThreadExecutor()
    private var ready = false

    /** Returns the path of the finished MP3. */
    fun download(id: String, channel: MethodChannel, result: MethodChannel.Result) =
        run(result) {
            val dir = File(context.cacheDir, "songs").apply { mkdirs() }
            val request = YoutubeDLRequest("https://www.youtube.com/watch?v=$id")
                .addOption("--no-playlist")
                .addOption("--force-overwrites")
                .addOption("-f", "ba/b")
                .addOption("--extract-audio")
                .addOption("--audio-format", "mp3")
                .addOption("--audio-quality", "192K")
                .addOption("-o", "${dir.path}/%(id)s.%(ext)s")
            YoutubeDL.getInstance().execute(request) { percent, _, _ ->
                main.post {
                    channel.invokeMethod("progress", mapOf("id" to id, "percent" to percent))
                }
            }
            val mp3 = File(dir, "$id.mp3")
            check(mp3.isFile) { "yt-dlp did not produce an MP3" }
            mp3.path
        }

    private fun run(result: MethodChannel.Result, work: () -> String) {
        downloads.execute {
            try {
                prepare()
                val value = work()
                main.post { result.success(value) }
            } catch (e: Exception) {
                Log.e("YtDlp", "yt-dlp failed", e)
                main.post { result.error("ytdlp", e.message, null) }
            }
        }
    }

    /** Unpacks yt-dlp, and updates it once a day because YouTube often breaks old versions. */
    private fun prepare() {
        if (ready) return
        YoutubeDL.getInstance().init(context)
        FFmpeg.getInstance().init(context)
        val prefs = context.getSharedPreferences("ytdlp", Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        if (now - prefs.getLong("updated", 0) > 24 * 60 * 60 * 1000L) {
            try {
                YoutubeDL.getInstance().updateYoutubeDL(context, YoutubeDL.UpdateChannel._STABLE)
                prefs.edit().putLong("updated", now).apply()
            } catch (e: Exception) {
                Log.w("YtDlp", "Update failed, using the current version", e)
            }
        }
        Log.i("YtDlp", "yt-dlp ${YoutubeDL.getInstance().version(context)}")
        ready = true
    }

    companion object {
        private var instance: YtDlp? = null

        @Synchronized
        fun get(context: Context) = instance ?: YtDlp(context).also { instance = it }
    }
}
