package dev.openbee.recorder.audio

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.audiofx.DynamicsProcessing
import android.media.audiofx.LoudnessEnhancer
import android.os.Build
import android.os.Handler
import android.os.Looper
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File
import kotlin.math.max
import kotlin.math.min

/**
 * Single-source-of-truth audio preview player matching iOS `AudioPreviewPlayer.swift`:
 * - Isolated 30fps `clockPositionSec` StateFlow so ONLY the scrubber recomposes while playing.
 * - Automatic ADTS recovery fallback (extracts valid ADTS frames & skips cold-start frames if MediaPlayer rejects raw .aac).
 * - Deterministic play/pause, auto-rewind at EOF, ±10s skip, bookmark seek, and 1x/1.25x/1.5x/2x speed.
 */
class AudioPreviewPlayer(private val context: Context) {
    private val prefs = context.getSharedPreferences("bee_recorder_prefs", Context.MODE_PRIVATE)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaPlayer: MediaPlayer? = null
    private var dynamicsProcessing: DynamicsProcessing? = null
    private var loudnessEnhancer: LoudnessEnhancer? = null
    private var tempSanitizedFile: File? = null
    private var isScrubbing = false

    private val _currentSegment = MutableStateFlow<RecordedSegment?>(null)
    val currentSegment: StateFlow<RecordedSegment?> = _currentSegment.asStateFlow()

    private val _isPlaying = MutableStateFlow(false)
    val isPlaying: StateFlow<Boolean> = _isPlaying.asStateFlow()

    private val _duration = MutableStateFlow(0.0)
    val duration: StateFlow<Double> = _duration.asStateFlow()

    private val _playbackRate = MutableStateFlow(1.0f)
    val playbackRate: StateFlow<Float> = _playbackRate.asStateFlow()

    private val _voiceBoostEnabled = MutableStateFlow(prefs.getBoolean(KEY_VOICE_BOOST, true))
    val voiceBoostEnabled: StateFlow<Boolean> = _voiceBoostEnabled.asStateFlow()

    private val _errorMessage = MutableStateFlow<String?>(null)
    val errorMessage: StateFlow<String?> = _errorMessage.asStateFlow()

    var nextSegmentProvider: ((RecordedSegment) -> RecordedSegment?)? = null

    // Isolated 30fps playback position flow
    private val _clockPositionSec = MutableStateFlow(0.0)
    val clockPositionSec: StateFlow<Double> = _clockPositionSec.asStateFlow()

    private val tickRunnable = object : Runnable {
        override fun run() {
            val mp = mediaPlayer
            if (mp != null && _isPlaying.value) {
                if (!isScrubbing) {
                    try {
                        _clockPositionSec.value = mp.currentPosition / 1000.0
                    } catch (_: Exception) {}
                }
                mainHandler.postDelayed(this, 33L)
            }
        }
    }

    fun togglePlay(segment: RecordedSegment) {
        val cur = _currentSegment.value
        if (cur != null && cur.fileName == segment.fileName && mediaPlayer != null) {
            togglePlayPause()
            return
        }
        loadAndPlay(segment)
    }

    fun togglePlayPause() {
        val mp = mediaPlayer ?: run {
            _currentSegment.value?.let { loadAndPlay(it) }
            return
        }
        try {
            if (_isPlaying.value) {
                mp.pause()
                _isPlaying.value = false
                stopClock()
                _clockPositionSec.value = mp.currentPosition / 1000.0
            } else {
                val durSec = max(_duration.value, mp.duration / 1000.0)
                if (durSec > 0.2 && (mp.currentPosition / 1000.0) >= durSec - 0.12) {
                    mp.seekTo(0)
                    _clockPositionSec.value = 0.0
                }
                applyRate(mp, _playbackRate.value)
                mp.start()
                _isPlaying.value = true
                startClock()
            }
        } catch (e: Exception) {
            _errorMessage.value = "播放控制失败：${e.localizedMessage ?: "未知错误"}"
        }
    }

    fun skip(deltaSeconds: Double) {
        val mp = mediaPlayer ?: return
        val dur = max(_duration.value, mp.duration / 1000.0)
        if (dur <= 0.05) return
        val cur = if (isScrubbing) _clockPositionSec.value else (mp.currentPosition / 1000.0)
        val target = (cur + deltaSeconds).coerceIn(0.0, max(0.0, dur - 0.05))
        seek(target, autoPlay = _isPlaying.value)
    }

    fun seek(targetSeconds: Double, autoPlay: Boolean = false) {
        val mp = mediaPlayer ?: return
        val dur = max(_duration.value, mp.duration / 1000.0)
        val clamped = targetSeconds.coerceIn(0.0, max(0.0, dur - 0.05))
        try {
            mp.seekTo((clamped * 1000.0).toInt())
            _clockPositionSec.value = clamped
            if (autoPlay && !_isPlaying.value) {
                applyRate(mp, _playbackRate.value)
                mp.start()
                _isPlaying.value = true
                startClock()
            }
        } catch (_: Exception) {}
    }

    fun onScrubPreview(seconds: Double) {
        isScrubbing = true
        _clockPositionSec.value = seconds.coerceIn(0.0, max(0.1, _duration.value))
    }

    fun onScrubFinished() {
        val target = _clockPositionSec.value
        isScrubbing = false
        seek(target, autoPlay = _isPlaying.value)
    }

    fun setRate(rate: Float) {
        _playbackRate.value = rate
        mediaPlayer?.let { mp ->
            if (_isPlaying.value) applyRate(mp, rate)
        }
    }

    fun toggleVoiceBoost() {
        val next = !_voiceBoostEnabled.value
        _voiceBoostEnabled.value = next
        prefs.edit().putBoolean(KEY_VOICE_BOOST, next).apply()
        applyVoiceBoostState(next)
    }

    fun clearError() {
        _errorMessage.value = null
    }

    fun stop() {
        stopClock()
        isScrubbing = false
        releasePlayer()
        _currentSegment.value = null
        _isPlaying.value = false
        _duration.value = 0.0
        _clockPositionSec.value = 0.0
    }

    private fun loadAndPlay(segment: RecordedSegment) {
        stopClock()
        isScrubbing = false
        releasePlayer()

        if (!segment.file.exists() || segment.file.length() < 16) {
            _errorMessage.value = "音频文件为空或尚未落盘"
            return
        }

        val mp = prepareMediaPlayer(segment.file) ?: prepareWithSanitizedFallback(segment.file)
        if (mp == null) {
            _errorMessage.value = "无法解码该 AAC 音频文件（${segment.fileName}）"
            return
        }

        mediaPlayer = mp
        attachNonDestructiveVoiceBoost(mp.audioSessionId)
        applyVoiceBoostState(_voiceBoostEnabled.value)
        val reportedDur = max(mp.duration / 1000.0, segment.durationSeconds)
        _currentSegment.value = segment
        _duration.value = max(reportedDur, 0.1)
        _clockPositionSec.value = 0.0

        mp.setOnCompletionListener {
            val next = nextSegmentProvider?.invoke(segment)
            if (next != null) {
                loadAndPlay(next)
            } else {
                _isPlaying.value = false
                stopClock()
                _clockPositionSec.value = _duration.value
            }
        }

        try {
            applyRate(mp, _playbackRate.value)
            mp.start()
            _isPlaying.value = true
            startClock()
        } catch (e: Exception) {
            _errorMessage.value = "启动播放失败：${e.localizedMessage ?: "未知错误"}"
            stop()
        }
    }

    private fun prepareMediaPlayer(file: File): MediaPlayer? {
        return try {
            MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                setDataSource(file.absolutePath)
                prepare()
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun prepareWithSanitizedFallback(source: File): MediaPlayer? {
        val raw = try { source.readBytes() } catch (_: Exception) { return null }
        val validFrames = extractValidAdtsFrames(raw)
        if (validFrames.isEmpty()) return null

        for (skip in 0..min(5, validFrames.size - 1)) {
            val tmp = File(context.cacheDir, "bee_preview_clean.aac")
            try {
                tmp.outputStream().use { out ->
                    for (idx in skip until validFrames.size) {
                        out.write(validFrames[idx])
                    }
                }
                val mp = prepareMediaPlayer(tmp)
                if (mp != null) {
                    tempSanitizedFile = tmp
                    return mp
                }
            } catch (_: Exception) {}
        }
        return null
    }

    private fun extractValidAdtsFrames(bytes: ByteArray): List<ByteArray> {
        val out = ArrayList<ByteArray>()
        val n = bytes.size
        var i = 0
        while (i + 7 <= n) {
            if ((bytes[i].toInt() and 0xFF) == 0xFF && (bytes[i + 1].toInt() and 0xF6) == 0xF0) {
                val profile = (bytes[i + 2].toInt() ushr 6) and 0x03
                val srIdx = (bytes[i + 2].toInt() ushr 2) and 0x0F
                val ch = ((bytes[i + 2].toInt() and 0x01) shl 2) or ((bytes[i + 3].toInt() ushr 6) and 0x03)
                val flen = ((bytes[i + 3].toInt() and 0x03) shl 11) or
                    ((bytes[i + 4].toInt() and 0xFF) shl 3) or
                    ((bytes[i + 5].toInt() ushr 5) and 0x07)
                if (profile == 1 && srIdx < 13 && ch in 1..2 && flen in 7..2048 && i + flen <= n) {
                    out.add(bytes.copyOfRange(i, i + flen))
                    i += flen
                    continue
                }
            }
            i++
        }
        return out
    }

    private fun applyRate(mp: MediaPlayer, rate: Float) {
        try {
            val params = mp.playbackParams
            params.speed = rate
            mp.playbackParams = params
        } catch (_: Exception) {}
    }

    private fun startClock() {
        mainHandler.removeCallbacks(tickRunnable)
        mainHandler.post(tickRunnable)
    }

    private fun stopClock() {
        mainHandler.removeCallbacks(tickRunnable)
    }

    private fun releasePlayer() {
        try { dynamicsProcessing?.enabled = false } catch (_: Exception) {}
        try { dynamicsProcessing?.release() } catch (_: Exception) {}
        dynamicsProcessing = null
        try { loudnessEnhancer?.enabled = false } catch (_: Exception) {}
        try { loudnessEnhancer?.release() } catch (_: Exception) {}
        loudnessEnhancer = null
        try { mediaPlayer?.stop() } catch (_: Exception) {}
        try { mediaPlayer?.release() } catch (_: Exception) {}
        mediaPlayer = null
        tempSanitizedFile?.delete()
        tempSanitizedFile = null
    }

    /**
     * Attaches a non-destructive DSP playback chain (`+12.5 dB` gain + 90Hz rumble cut + `-1.0 dB`
     * brickwall post-limiter on Android 9+, or built-in DRC `LoudnessEnhancer` fallback) directly
     * to the `MediaPlayer` audio session — zero bytes modified in the original `.aac` file.
     */
    private fun attachNonDestructiveVoiceBoost(audioSessionId: Int) {
        if (audioSessionId <= 0) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                val cfg = DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                    1,
                    true, 2,
                    false, 0,
                    false, 0,
                    true
                ).build()
                val dp = DynamicsProcessing(0, audioSessionId, cfg)
                dp.setInputGainAllChannelsTo(BOOST_GAIN_DB)
                // Band 0: attenuate < 90Hz low-frequency handling rumble; Band 1: pass speech cleanly
                dp.setPreEqBandAllChannelsTo(0, DynamicsProcessing.EqBand(true, 90f, -14f))
                dp.setPreEqBandAllChannelsTo(1, DynamicsProcessing.EqBand(true, 16000f, 0f))
                // Brickwall soft-knee limiter at -1.0 dBFS so sleeve rubs never clip
                dp.setLimiterAllChannelsTo(
                    DynamicsProcessing.Limiter(true, true, 0, 1.5f, 60f, 20f, -1.0f, 0.0f)
                )
                dynamicsProcessing = dp
                return
            } catch (_: Exception) {
                dynamicsProcessing = null
            }
        }
        try {
            val le = LoudnessEnhancer(audioSessionId)
            le.setTargetGain(1250) // +12.5 dB in millibels (AOSP DRC soft-limited)
            loudnessEnhancer = le
        } catch (_: Exception) {
            loudnessEnhancer = null
        }
    }

    private fun applyVoiceBoostState(enabled: Boolean) {
        try {
            dynamicsProcessing?.let { dp ->
                dp.setInputGainAllChannelsTo(if (enabled) BOOST_GAIN_DB else 0f)
                dp.enabled = enabled
            }
        } catch (_: Exception) {}
        try {
            loudnessEnhancer?.let { le ->
                le.setTargetGain(if (enabled) 1250 else 0)
                le.enabled = enabled
            }
        } catch (_: Exception) {}
    }

    companion object {
        private const val KEY_VOICE_BOOST = "bee.player.voiceBoostEnabled"
        private const val BOOST_GAIN_DB = 12.5f
    }
}
