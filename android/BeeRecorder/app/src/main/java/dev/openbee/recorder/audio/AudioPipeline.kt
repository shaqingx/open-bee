package dev.openbee.recorder.audio

import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.math.PI
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.roundToLong
import kotlin.math.sqrt

object BeeAudioDecryptor {
    /**
     * Exact AES-128-CTR big-endian decryption matching iOS CommonCrypto `kCCModeOptionCTR_BE`
     * and Python `cryptography` AES-CTR. Packet = [4-byte counter][ciphertext].
     */
    fun decryptPacket(key: ByteArray, sessionNonce: ByteArray, packet: ByteArray): ByteArray {
        require(key.size == 16) { "AES-128 密钥长度不是 16 字节" }
        require(sessionNonce.size == 12) { "Session Nonce 长度不是 12 字节" }
        require(packet.size >= 4) { "音频蓝牙包长度不足 4 字节" }
        if (packet.size == 4) return ByteArray(0)

        val iv = ByteArray(16)
        System.arraycopy(sessionNonce, 0, iv, 0, 12)
        System.arraycopy(packet, 0, iv, 12, 4)

        val cipher = Cipher.getInstance("AES/CTR/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
        return cipher.doFinal(packet, 4, packet.size - 4)
    }
}

data class AdtsFrame(val data: ByteArray) {
    val sampleRateIndex: Int
        get() = if (data.size > 2) (data[2].toInt() ushr 2) and 0x0F else 8

    val sampleRate: Int
        get() = SAMPLE_RATES.getOrElse(sampleRateIndex) { 16000 }.let { if (it > 0) it else 16000 }

    companion object {
        val SAMPLE_RATES = intArrayOf(
            96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
            16000, 12000, 11025, 8000, 7350, 0, 0, 0
        )
    }
}

object AdtsDurationCalculator {
    private val cache = ConcurrentHashMap<String, Double>()

    fun duration(file: File, fileSize: Long = file.length()): Double {
        if (fileSize < 7L || !file.exists()) return 0.0
        val key = "${file.absolutePath}|$fileSize"
        cache[key]?.let { return it }

        val bytes = try {
            file.readBytes()
        } catch (_: Exception) {
            return 0.0
        }
        val n = bytes.size
        var i = 0
        var frames = 0
        var detectedSR = 16000
        while (i + 7 <= n) {
            if ((bytes[i].toInt() and 0xFF) == 0xFF && (bytes[i + 1].toInt() and 0xF0) == 0xF0) {
                val frameLen = ((bytes[i + 3].toInt() and 0x03) shl 11) or
                    ((bytes[i + 4].toInt() and 0xFF) shl 3) or
                    ((bytes[i + 5].toInt() ushr 5) and 0x07)
                if (frameLen >= 7 && i + frameLen <= n) {
                    if (frames == 0) {
                        val srIdx = (bytes[i + 2].toInt() ushr 2) and 0x0F
                        val sr = AdtsFrame.SAMPLE_RATES.getOrElse(srIdx) { 16000 }
                        if (sr > 0) detectedSR = sr
                    }
                    frames++
                    i += frameLen
                    continue
                }
            }
            i++
        }
        val secs = (frames * 1024.0) / max(detectedSR, 1)
        cache["${file.absolutePath}|${bytes.size}"] = secs
        return secs
    }

    fun formatTime(seconds: Double): String {
        if (!seconds.isFinite() || seconds < 0) return "00:00"
        val total = seconds.roundToInt()
        val h = total / 3600
        val m = (total % 3600) / 60
        val s = total % 60
        return if (h > 0) String.format(Locale.US, "%d:%02d:%02d", h, m, s)
        else String.format(Locale.US, "%02d:%02d", m, s)
    }

    fun formatSize(bytes: Long): String {
        return when {
            bytes < 1024 -> "$bytes B"
            bytes < 1024 * 1024 -> String.format(Locale.US, "%.0f KB", bytes / 1024.0)
            else -> String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0))
        }
    }
}

class AdtsReassembler(private var warmupRemaining: Int = 3) {
    private var buf = ByteArray(4096)
    private var size = 0

    fun reset(warmupFrames: Int = 3) {
        size = 0
        warmupRemaining = warmupFrames
    }

    fun feed(decrypted: ByteArray): List<AdtsFrame> {
        if (decrypted.isEmpty()) return emptyList()
        ensureCapacity(size + decrypted.size)
        System.arraycopy(decrypted, 0, buf, size, decrypted.size)
        size += decrypted.size

        val out = ArrayList<AdtsFrame>(4)
        while (true) {
            val frame = tryExtractOne() ?: break
            if (warmupRemaining > 0) {
                warmupRemaining--
                continue
            }
            out.add(frame)
        }
        return out
    }

    private fun ensureCapacity(needed: Int) {
        if (needed <= buf.size) return
        var cap = buf.size * 2
        while (cap < needed) cap *= 2
        buf = buf.copyOf(cap)
    }

    private fun removeFirst(count: Int) {
        if (count <= 0) return
        if (count >= size) {
            size = 0
            return
        }
        System.arraycopy(buf, count, buf, 0, size - count)
        size -= count
    }

    private fun tryExtractOne(): AdtsFrame? {
        var i = 0
        var found = false
        while (i + 7 <= size) {
            if ((buf[i].toInt() and 0xFF) == 0xFF && (buf[i + 1].toInt() and 0xF6) == 0xF0) {
                val profile = (buf[i + 2].toInt() ushr 6) and 0x03
                val srIdx = (buf[i + 2].toInt() ushr 2) and 0x0F
                val ch = ((buf[i + 2].toInt() and 0x01) shl 2) or ((buf[i + 3].toInt() ushr 6) and 0x03)
                val flen = ((buf[i + 3].toInt() and 0x03) shl 11) or
                    ((buf[i + 4].toInt() and 0xFF) shl 3) or
                    ((buf[i + 5].toInt() ushr 5) and 0x07)
                if (profile == 1 && srIdx < 13 && ch in 1..2 && flen in 7..2048) {
                    found = true
                    break
                }
            }
            i++
        }
        if (!found) {
            if (size > 6) removeFirst(size - 6)
            return null
        }
        if (i > 0) removeFirst(i)
        if (size < 7) return null

        val protectionAbsent = (buf[1].toInt() and 0x01) != 0
        val headerLen = if (protectionAbsent) 7 else 9
        if (size < headerLen) return null

        val frameLen = ((buf[3].toInt() and 0x03) shl 11) or
            ((buf[4].toInt() and 0xFF) shl 3) or
            ((buf[5].toInt() ushr 5) and 0x07)
        if (frameLen < headerLen || frameLen > 2048) {
            removeFirst(1)
            return null
        }
        if (size < frameLen) return null

        val frameBytes = buf.copyOfRange(0, frameLen)
        removeFirst(frameLen)
        return AdtsFrame(frameBytes)
    }
}

data class RecordedSegment(
    val file: File,
    val fileName: String,
    val dateFolder: String,
    val createdAtMs: Long,
    val fileSizeBytes: Long,
    val durationSeconds: Double
) {
    val id: String get() = file.absolutePath
    val isVoiceMemo: Boolean get() = fileName.contains("_memo.")
    val formattedTimeOfDay: String get() = formatHms(createdAtMs)
    val formattedDuration: String get() = AdtsDurationCalculator.formatTime(durationSeconds)
    val formattedSize: String get() = AdtsDurationCalculator.formatSize(fileSizeBytes)

    companion object {
        fun formatHms(epochMs: Long): String {
            val fmt = SimpleDateFormat("HH:mm:ss", Locale.US)
            return fmt.format(Date(epochMs))
        }

        fun parseTimestampMs(fileName: String): Long? {
            if (!fileName.startsWith("bee_") || fileName.length < 19) return null
            val stamp = fileName.substring(4, 19)
            return try {
                SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).parse(stamp)?.time
            } catch (_: Exception) {
                null
            }
        }
    }
}

data class TrashedSegment(
    val file: File,
    val fileName: String,
    val dateFolder: String,
    val createdAtMs: Long,
    val deletedAtMs: Long,
    val fileSizeBytes: Long,
    val durationSeconds: Double
) {
    val id: String get() = file.absolutePath
    val isVoiceMemo: Boolean get() = fileName.contains("_memo.")
    val formattedTimeOfDay: String get() = RecordedSegment.formatHms(createdAtMs)
    val formattedDuration: String get() = AdtsDurationCalculator.formatTime(durationSeconds)
    val formattedSize: String get() = AdtsDurationCalculator.formatSize(fileSizeBytes)
    val daysRemaining: Int
        get() {
            val elapsed = ((System.currentTimeMillis() - deletedAtMs) / 86_400_000L).toInt()
            return max(0, RecordingSegmentWriter.TRASH_RETENTION_DAYS - elapsed)
        }
}

enum class SegmentSealReason {
    SPEECH_SILENCE,
    STREAM_SILENCE,
    MAX_DURATION
}

data class SegmentAppendResult(
    var openedFile: File? = null,
    var sealedFile: File? = null,
    var sealedReason: SegmentSealReason? = null,
    var discardedFile: File? = null,
    var writtenFrames: Int = 0,
    var writtenBytes: Long = 0L
)

class RecordingSegmentWriter(baseDir: File) {
    val recordingsRoot = File(baseDir, "Recordings").apply { mkdirs() }
    val trashRoot = File(baseDir, "Trash").apply { mkdirs() }

    private data class BufferedFrame(val frame: AdtsFrame, val timestampMs: Long)

    private var currentFile: File? = null
    private var raf: RandomAccessFile? = null
    private var segmentOpenedAtMs: Long = 0L
    private var lastFrameAtMs: Long = 0L
    private var lastSyncAtMs: Long = 0L
    private var isCurrentVoiceMemo = false
    private var diskFramesWritten = 0
    private var diskBytesWritten = 0L
    var lastClosedKeptFraction: Double = 1.0
        private set

    // Speech-gated silence tracking & clean frame-boundary tail trimming
    private var lastSpeechAtMs: Long = 0L
    private var tailKeepByteOffset = 0L
    private var tailKeepFrameCount = 0
    private var trailingFramesSinceSpeech = 0
    private var minProtectedByteOffset = 0L
    private val preRollFrames = ArrayDeque<BufferedFrame>(SPEECH_PRE_ROLL_MAX_FRAMES + 4)
    private var continueAfterMaxDurationRollover = false

    // In-memory pre-buffer for non-gated mode & voice memos (eliminates 00:00 ghost files!)
    private val pendingFrames = ArrayList<AdtsFrame>(16)
    private var pendingBytes = 0L
    private var pendingStartedAtMs = 0L
    private var pendingLastFrameAtMs = 0L
    private var isPendingVoiceMemo = false

    val hasOpenSegment: Boolean get() = raf != null && currentFile != null
    val hasActiveCapture: Boolean get() = hasOpenSegment || pendingFrames.isNotEmpty() || isPendingVoiceMemo
    val currentSegmentFrames: Int get() = diskFramesWritten + pendingFrames.size
    val currentSegmentBytes: Long get() = diskBytesWritten + pendingBytes
    val activeFile: File? get() = currentFile
    val activeFileName: String? get() = currentFile?.name

    fun secondsSinceLastSpeech(nowMs: Long = System.currentTimeMillis()): Double? {
        if (!hasOpenSegment || isCurrentVoiceMemo || lastSpeechAtMs <= 0L) return null
        return max(0.0, (nowMs - lastSpeechAtMs) / 1000.0)
    }

    fun protectCurrentOffsetForBookmark() {
        if (hasOpenSegment) {
            minProtectedByteOffset = max(minProtectedByteOffset, diskBytesWritten)
        }
    }

    fun onSilenceThresholdChanged(newThresholdSec: Double, nowMs: Long = System.currentTimeMillis()) {
        if (newThresholdSec > 0) {
            if (hasOpenSegment && !isCurrentVoiceMemo) {
                lastSpeechAtMs = nowMs
                tailKeepByteOffset = diskBytesWritten
                tailKeepFrameCount = diskFramesWritten
                trailingFramesSinceSpeech = 0
            }
            if (!isPendingVoiceMemo) clearPendingBuffer()
        } else {
            preRollFrames.clear()
            continueAfterMaxDurationRollover = false
        }
    }

    fun clearPreRollBuffer() {
        preRollFrames.clear()
        continueAfterMaxDurationRollover = false
    }

    private fun clearPendingBuffer() {
        pendingFrames.clear()
        pendingBytes = 0L
        pendingStartedAtMs = 0L
        pendingLastFrameAtMs = 0L
        isPendingVoiceMemo = false
    }

    fun beginVoiceMemo(nowMs: Long = System.currentTimeMillis()): Pair<File?, File?> {
        val prev = currentFile
        val sealed = closeCurrentSegment()
        val discarded = if (sealed == null) prev else null
        clearPendingBuffer()
        clearPreRollBuffer()
        isPendingVoiceMemo = true
        pendingStartedAtMs = nowMs
        pendingLastFrameAtMs = nowMs
        return sealed to discarded
    }

    fun finishVoiceMemo(): Pair<File?, File?> {
        if (isPendingVoiceMemo && raf == null) {
            clearPendingBuffer()
            return null to null
        }
        if (!isCurrentVoiceMemo) return null to null
        val prev = currentFile
        val sealed = closeCurrentSegment()
        return sealed to (if (sealed == null) prev else null)
    }

    fun append(
        frame: AdtsFrame,
        silenceThresholdSec: Double,
        speechDetected: Boolean = true,
        speechOnset: Boolean = false,
        allowCreateNew: Boolean = true,
        nowMs: Long = System.currentTimeMillis()
    ): SegmentAppendResult {
        val result = SegmentAppendResult()
        val useVoiceGate = silenceThresholdSec > 0 && !isCurrentVoiceMemo && !isPendingVoiceMemo

        // 1. Check rotation & silence-seal rules on open file
        if (raf != null && !isCurrentVoiceMemo && allowCreateNew) {
            val hitMaxDur = segmentOpenedAtMs > 0 && (nowMs - segmentOpenedAtMs) >= MAX_SEGMENT_DURATION_MS
            val hitStreamSilence = silenceThresholdSec > 0 && lastFrameAtMs > 0 && (nowMs - lastFrameAtMs) >= (silenceThresholdSec * 1000).toLong()
            val hitSpeechSilence = useVoiceGate && !speechDetected && lastSpeechAtMs > 0 && (nowMs - lastSpeechAtMs) >= (silenceThresholdSec * 1000).toLong()

            if (hitSpeechSilence || hitStreamSilence || hitMaxDur) {
                val prev = currentFile
                val reason: SegmentSealReason
                val trimTail: Boolean
                val rollover: Boolean
                when {
                    hitSpeechSilence -> {
                        reason = SegmentSealReason.SPEECH_SILENCE
                        trimTail = true
                        rollover = false
                    }
                    hitStreamSilence -> {
                        reason = SegmentSealReason.STREAM_SILENCE
                        trimTail = false
                        rollover = false
                    }
                    else -> {
                        reason = SegmentSealReason.MAX_DURATION
                        trimTail = false
                        rollover = !useVoiceGate || speechDetected || (lastSpeechAtMs > 0 && (nowMs - lastSpeechAtMs) < (silenceThresholdSec * 1000).toLong())
                    }
                }
                val sealed = closeCurrentSegment(trimTrailingSilence = trimTail)
                if (sealed != null) {
                    result.sealedFile = sealed
                    result.sealedReason = reason
                } else if (prev != null) {
                    result.discardedFile = prev
                }
                continueAfterMaxDurationRollover = rollover && useVoiceGate
            }
        }

        // 2. Append to already-open segment
        val activeRaf = raf
        if (activeRaf != null) {
            try {
                activeRaf.write(frame.data)
                diskFramesWritten++
                diskBytesWritten += frame.data.size
                lastFrameAtMs = nowMs
                result.writtenFrames += 1
                result.writtenBytes += frame.data.size

                if (!isCurrentVoiceMemo) {
                    if (speechDetected) {
                        lastSpeechAtMs = nowMs
                        tailKeepByteOffset = diskBytesWritten
                        tailKeepFrameCount = diskFramesWritten
                        trailingFramesSinceSpeech = 0
                    } else {
                        trailingFramesSinceSpeech++
                        if (trailingFramesSinceSpeech <= SPEECH_TAIL_KEEP_FRAMES) {
                            tailKeepByteOffset = diskBytesWritten
                            tailKeepFrameCount = diskFramesWritten
                        }
                    }
                }
                if (lastSyncAtMs == 0L || (nowMs - lastSyncAtMs) >= PERIODIC_FLUSH_INTERVAL_MS) {
                    try { activeRaf.fd.sync() } catch (_: Exception) {}
                    lastSyncAtMs = nowMs
                }
            } catch (_: Exception) {
                val prev = currentFile
                val sealed = closeCurrentSegment()
                if (sealed != null) result.sealedFile = sealed
                else if (prev != null) result.discardedFile = prev
            }
            return result
        }

        // 3. No disk file open yet
        if (!allowCreateNew && !isPendingVoiceMemo) return result

        // 3a. Voice-gated standby mode (pre-roll ring in RAM, zero disk writes during silence)
        if (useVoiceGate) {
            preRollFrames.addLast(BufferedFrame(frame, nowMs))
            while (preRollFrames.size > SPEECH_PRE_ROLL_MAX_FRAMES) {
                preRollFrames.removeFirst()
            }
            val shouldWake = speechOnset || continueAfterMaxDurationRollover
            if (!shouldWake) return result
            continueAfterMaxDurationRollover = false

            val startAt = preRollFrames.firstOrNull()?.timestampMs ?: nowMs
            val toFlush = preRollFrames.toList()
            preRollFrames.clear()

            openNewSegment(startAt, suffix = "")
            val handle = raf ?: return result
            try {
                var totalBytes = 0L
                for (item in toFlush) {
                    handle.write(item.frame.data)
                    totalBytes += item.frame.data.size
                }
                try { handle.fd.sync() } catch (_: Exception) {}
                diskFramesWritten = toFlush.size
                diskBytesWritten = totalBytes
                lastFrameAtMs = nowMs
                lastSyncAtMs = nowMs
                lastSpeechAtMs = nowMs
                tailKeepByteOffset = totalBytes
                tailKeepFrameCount = toFlush.size
                trailingFramesSinceSpeech = 0
                minProtectedByteOffset = 0L
                result.openedFile = currentFile
                result.writtenFrames += toFlush.size
                result.writtenBytes += totalBytes
            } catch (_: Exception) {
                val prev = currentFile
                closeCurrentSegment()
                if (prev != null) result.discardedFile = prev
            }
            return result
        }

        // 3b. Continuous mode or Voice Memo: pre-buffer until min valid frames
        if (pendingStartedAtMs == 0L) pendingStartedAtMs = nowMs
        pendingFrames.add(frame)
        pendingBytes += frame.data.size
        pendingLastFrameAtMs = nowMs

        val reqFrames = if (isPendingVoiceMemo) MIN_VALID_MEMO_FRAMES else MIN_VALID_FRAMES
        if (pendingFrames.size < reqFrames) return result

        val startAt = if (pendingStartedAtMs > 0L) pendingStartedAtMs else nowMs
        val suffix = if (isPendingVoiceMemo) "_memo" else ""
        val toFlush = pendingFrames.toList()
        val totalBytes = pendingBytes
        clearPendingBuffer()

        openNewSegment(startAt, suffix = suffix)
        val handle = raf ?: return result
        try {
            for (f in toFlush) handle.write(f.data)
            try { handle.fd.sync() } catch (_: Exception) {}
            diskFramesWritten = toFlush.size
            diskBytesWritten = totalBytes
            lastFrameAtMs = nowMs
            lastSyncAtMs = nowMs
            lastSpeechAtMs = nowMs
            tailKeepByteOffset = totalBytes
            tailKeepFrameCount = toFlush.size
            trailingFramesSinceSpeech = 0
            minProtectedByteOffset = 0L
            result.openedFile = currentFile
            result.writtenFrames += toFlush.size
            result.writtenBytes += totalBytes
        } catch (_: Exception) {
            val prev = currentFile
            closeCurrentSegment()
            if (prev != null) result.discardedFile = prev
        }
        return result
    }

    fun tickMaintenance(silenceThresholdSec: Double, nowMs: Long = System.currentTimeMillis()): Triple<File?, SegmentSealReason?, File?> {
        val handle = raf
        if (handle == null) {
            if (!isPendingVoiceMemo && pendingFrames.isNotEmpty() && silenceThresholdSec > 0 &&
                pendingLastFrameAtMs > 0 && (nowMs - pendingLastFrameAtMs) >= (silenceThresholdSec * 1000).toLong()
            ) {
                clearPendingBuffer()
            }
            if (preRollFrames.isNotEmpty()) {
                val newest = preRollFrames.last().timestampMs
                if (nowMs - newest >= 5_000L) clearPreRollBuffer()
            }
            return Triple(null, null, null)
        }

        if (!isCurrentVoiceMemo) {
            val hitSpeechSilence = silenceThresholdSec > 0 && lastSpeechAtMs > 0 && (nowMs - lastSpeechAtMs) >= (silenceThresholdSec * 1000).toLong()
            val hitStreamSilence = silenceThresholdSec > 0 && lastFrameAtMs > 0 && (nowMs - lastFrameAtMs) >= (silenceThresholdSec * 1000).toLong()
            val hitMaxDur = segmentOpenedAtMs > 0 && (nowMs - segmentOpenedAtMs) >= MAX_SEGMENT_DURATION_MS
            if (hitSpeechSilence || hitStreamSilence || hitMaxDur) {
                val prev = currentFile
                val (reason, trim) = when {
                    hitSpeechSilence -> SegmentSealReason.SPEECH_SILENCE to true
                    hitStreamSilence -> SegmentSealReason.STREAM_SILENCE to false
                    else -> SegmentSealReason.MAX_DURATION to false
                }
                val sealed = closeCurrentSegment(trimTrailingSilence = trim)
                return Triple(sealed, if (sealed != null) reason else null, if (sealed == null) prev else null)
            }
        }
        if (lastSyncAtMs > 0 && (nowMs - lastSyncAtMs) >= PERIODIC_FLUSH_INTERVAL_MS) {
            try { handle.fd.sync() } catch (_: Exception) {}
            lastSyncAtMs = nowMs
        }
        return Triple(null, null, null)
    }

    fun closeCurrentSegment(trimTrailingSilence: Boolean = false): File? {
        val finished = currentFile
        val originalFrames = diskFramesWritten
        var framesWritten = diskFramesWritten
        var bytesWritten = diskBytesWritten
        val wasMemo = isCurrentVoiceMemo
        val keepOffset = max(tailKeepByteOffset, minProtectedByteOffset)
        val keepFrames = tailKeepFrameCount

        val handle = raf
        if (handle != null) {
            if (trimTrailingSilence && !wasMemo && keepOffset in 1 until bytesWritten) {
                try {
                    handle.setLength(keepOffset)
                    bytesWritten = keepOffset
                    if (keepOffset == tailKeepByteOffset) framesWritten = keepFrames
                } catch (_: Exception) {}
            }
            try { handle.fd.sync() } catch (_: Exception) {}
            try { handle.close() } catch (_: Exception) {}
        }
        lastClosedKeptFraction = if (originalFrames > 0) {
            (framesWritten.toDouble() / originalFrames.toDouble()).coerceIn(0.05, 1.0)
        } else 1.0

        raf = null
        currentFile = null
        segmentOpenedAtMs = 0L
        lastFrameAtMs = 0L
        lastSyncAtMs = 0L
        lastSpeechAtMs = 0L
        tailKeepByteOffset = 0L
        tailKeepFrameCount = 0
        trailingFramesSinceSpeech = 0
        minProtectedByteOffset = 0L
        isCurrentVoiceMemo = false
        diskFramesWritten = 0
        diskBytesWritten = 0L

        val minFrames = if (wasMemo) MIN_VALID_MEMO_FRAMES else MIN_VALID_FRAMES
        if (finished != null && (bytesWritten == 0L || framesWritten < minFrames)) {
            finished.delete()
            return null
        }
        return finished
    }

    private fun openNewSegment(dateMs: Long, suffix: String) {
        val dayStr = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(dateMs))
        val dayDir = File(recordingsRoot, dayStr).apply { mkdirs() }
        val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date(dateMs))
        val base = "bee_${stamp}$suffix"
        var file = File(dayDir, "$base.aac")
        var counter = 1
        while (file.exists()) {
            file = File(dayDir, "${base}_$counter.aac")
            counter++
        }
        try {
            val handle = RandomAccessFile(file, "rw")
            raf = handle
            currentFile = file
            segmentOpenedAtMs = dateMs
            lastFrameAtMs = dateMs
            lastSyncAtMs = dateMs
            lastSpeechAtMs = dateMs
            isCurrentVoiceMemo = (suffix == "_memo")
            diskFramesWritten = 0
            diskBytesWritten = 0L
            tailKeepByteOffset = 0L
            tailKeepFrameCount = 0
            trailingFramesSinceSpeech = 0
            minProtectedByteOffset = 0L
        } catch (_: Exception) {
            raf = null
            currentFile = null
        }
    }

    fun moveToTrash(segment: RecordedSegment, nowMs: Long = System.currentTimeMillis()): File? {
        if (segment.fileName == currentFile?.name) {
            closeCurrentSegment()
        }
        if (!segment.file.exists()) return null
        val dayTrashDir = File(trashRoot, segment.dateFolder).apply { mkdirs() }
        var dest = File(dayTrashDir, segment.fileName)
        var idx = 1
        while (dest.exists()) {
            val base = segment.fileName.removeSuffix(".aac")
            dest = File(dayTrashDir, "${base}_del$idx.aac")
            idx++
        }
        return if (segment.file.renameTo(dest)) {
            dest.setLastModified(nowMs)
            dest
        } else {
            try {
                segment.file.copyTo(dest, overwrite = true)
                segment.file.delete()
                dest.setLastModified(nowMs)
                dest
            } catch (_: Exception) {
                null
            }
        }
    }

    companion object {
        const val MAX_SEGMENT_DURATION_MS = 600_000L
        const val PERIODIC_FLUSH_INTERVAL_MS = 15_000L
        const val SPEECH_PRE_ROLL_MAX_FRAMES = 32   // ~2.05s @ 16kHz
        const val SPEECH_TAIL_KEEP_FRAMES = 24      // ~1.54s trailing tail
        const val MIN_VALID_FRAMES = 8              // ~0.51s
        const val MIN_VALID_MEMO_FRAMES = 8
        const val TRASH_RETENTION_DAYS = 30

        fun buildSegment(file: File): RecordedSegment? {
            if (!file.exists()) return null
            val size = file.length()
            val created = RecordedSegment.parseTimestampMs(file.name) ?: file.lastModified()
            val dur = if (size > 0L) AdtsDurationCalculator.duration(file, size) else 0.0
            return RecordedSegment(
                file = file,
                fileName = file.name,
                dateFolder = file.parentFile?.name ?: "",
                createdAtMs = created,
                fileSizeBytes = size,
                durationSeconds = dur
            )
        }

        fun hasAnyOverlappingSegment(meeting: BeeMeeting, recordingsRoot: File, activeFileName: String?): Boolean {
            val sdf = SimpleDateFormat("yyyy-MM-dd", Locale.US)
            val dayKeys = HashSet<String>()
            dayKeys.add(sdf.format(Date(meeting.startEpochMs)))
            dayKeys.add(sdf.format(Date(meeting.endEpochMs)))
            for (s in meeting.effectiveSegments) {
                dayKeys.add(sdf.format(Date(s.startEpochMs)))
                dayKeys.add(sdf.format(Date(s.endEpochMs)))
            }
            for (dayKey in dayKeys) {
                val dir = File(recordingsRoot, dayKey)
                val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".aac", ignoreCase = true) } ?: continue
                for (f in files) {
                    val seg = buildSegment(f) ?: continue
                    if (seg.fileSizeBytes <= 0L && seg.fileName != activeFileName) continue
                    if (meeting.overlaps(seg)) return true
                }
            }
            return false
        }

        fun scanSegmentsOnDisk(recordingsRoot: File, activeFileName: String?): List<RecordedSegment> {
            val dayDirs = recordingsRoot.listFiles { f -> f.isDirectory && !f.name.startsWith(".") } ?: return emptyList()
            val results = ArrayList<RecordedSegment>()
            for (dir in dayDirs) {
                val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".aac", ignoreCase = true) } ?: continue
                for (f in files) {
                    val size = f.length()
                    if (size == 0L && f.name != activeFileName) continue
                    val created = RecordedSegment.parseTimestampMs(f.name) ?: f.lastModified()
                    val dur = if (size > 0L) AdtsDurationCalculator.duration(f, size) else 0.0
                    results.add(
                        RecordedSegment(
                            file = f,
                            fileName = f.name,
                            dateFolder = dir.name,
                            createdAtMs = created,
                            fileSizeBytes = size,
                            durationSeconds = dur
                        )
                    )
                }
            }
            return results.sortedByDescending { it.createdAtMs }
        }

        fun scanTrashedSegmentsOnDisk(trashRoot: File, nowMs: Long = System.currentTimeMillis()): List<TrashedSegment> {
            val dayDirs = trashRoot.listFiles { f -> f.isDirectory && !f.name.startsWith(".") } ?: return emptyList()
            val maxAgeMs = TRASH_RETENTION_DAYS * 86_400_000L
            val results = ArrayList<TrashedSegment>()
            for (dir in dayDirs) {
                val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".aac", ignoreCase = true) } ?: continue
                var remaining = 0
                for (f in files) {
                    val deletedAt = f.lastModified()
                    if (nowMs - deletedAt > maxAgeMs) {
                        f.delete()
                        continue
                    }
                    remaining++
                    val size = f.length()
                    val created = RecordedSegment.parseTimestampMs(f.name) ?: deletedAt
                    val dur = if (size > 0L) AdtsDurationCalculator.duration(f, size) else 0.0
                    results.add(
                        TrashedSegment(
                            file = f,
                            fileName = f.name,
                            dateFolder = dir.name,
                            createdAtMs = created,
                            deletedAtMs = deletedAt,
                            fileSizeBytes = size,
                            durationSeconds = dur
                        )
                    )
                }
                if (remaining == 0) dir.delete()
            }
            return results.sortedByDescending { it.deletedAtMs }
        }

        fun restoreTrashedSegment(item: TrashedSegment, recordingsRoot: File): File? {
            if (!item.file.exists()) return null
            val dayDir = File(recordingsRoot, item.dateFolder).apply { mkdirs() }
            val cleanName = item.fileName.replace(Regex("_del\\d+(?=\\.aac$)"), "")
            var dest = File(dayDir, cleanName)
            var idx = 1
            while (dest.exists()) {
                val base = cleanName.removeSuffix(".aac")
                dest = File(dayDir, "${base}_$idx.aac")
                idx++
            }
            return if (item.file.renameTo(dest)) dest else try {
                item.file.copyTo(dest, overwrite = true)
                item.file.delete()
                dest
            } catch (_: Exception) {
                null
            }
        }

        fun permanentlyDeleteTrashed(item: TrashedSegment) {
            item.file.delete()
        }

        fun emptyTrash(trashRoot: File) {
            trashRoot.listFiles()?.forEach { it.deleteRecursively() }
        }
    }
}

// MARK: - Bookmarks Store (`bookmarks.jsonl` - exact iOS schema)

data class BeeBookmark(
    val ts: String,
    val epochMs: Long,
    val source: String,
    val activeFile: String?,
    val audioOffsetSeconds: Double?
) {
    val id: Long get() = epochMs

    fun toJsonLine(): String {
        val obj = JSONObject()
        if (activeFile != null) obj.put("active_file", activeFile)
        if (audioOffsetSeconds != null) obj.put("audio_offset_s", (audioOffsetSeconds * 100.0).roundToLong() / 100.0)
        obj.put("epoch_ms", epochMs)
        obj.put("source", source)
        obj.put("ts", ts)
        return obj.toString()
    }

    companion object {
        fun make(source: String, activeFile: String?, audioOffsetSeconds: Double?, nowMs: Long = System.currentTimeMillis()): BeeBookmark {
            return BeeBookmark(
                ts = formatIso8601(nowMs),
                epochMs = nowMs,
                source = source,
                activeFile = activeFile,
                audioOffsetSeconds = audioOffsetSeconds?.let { (it * 100.0).roundToLong() / 100.0 }
            )
        }

        fun fromJsonLine(line: String): BeeBookmark? = try {
            val obj = JSONObject(line)
            BeeBookmark(
                ts = obj.getString("ts"),
                epochMs = obj.getLong("epoch_ms"),
                source = obj.optString("source", "manual_button"),
                activeFile = if (obj.has("active_file") && !obj.isNull("active_file")) obj.getString("active_file") else null,
                audioOffsetSeconds = if (obj.has("audio_offset_s") && !obj.isNull("audio_offset_s")) obj.getDouble("audio_offset_s") else null
            )
        } catch (_: Exception) {
            null
        }
    }
}

class BookmarkStore(baseDir: File) {
    val file = File(baseDir, "bookmarks.jsonl")

    private fun loadState(): Pair<List<BeeBookmark>, MutableMap<Long, Long>> {
        if (!file.exists()) return emptyList<BeeBookmark>() to LinkedHashMap()
        val activeByMs = LinkedHashMap<Long, BeeBookmark>()
        val tombstones = LinkedHashMap<Long, Long>()
        for (raw in file.readLines(Charsets.UTF_8)) {
            val line = raw.trim()
            if (line.isEmpty()) continue
            val obj = runCatching { JSONObject(line) }.getOrNull() ?: continue
            if (obj.optBoolean("deleted", false)) {
                val ms = obj.optLong("epoch_ms", -1L)
                if (ms >= 0L) {
                    val delAt = obj.optLong("deleted_at_ms", ms)
                    tombstones[ms] = max(tombstones[ms] ?: 0L, delAt)
                    activeByMs.remove(ms)
                }
                continue
            }
            val bm = BeeBookmark.fromJsonLine(line) ?: continue
            if (!tombstones.containsKey(bm.epochMs)) {
                activeByMs[bm.epochMs] = bm
            }
        }
        return activeByMs.values.sortedBy { it.epochMs } to tombstones
    }

    @Synchronized
    fun append(source: String, activeFile: String?, audioOffsetSeconds: Double?, nowMs: Long = System.currentTimeMillis()): BeeBookmark {
        val bm = BeeBookmark.make(source, activeFile, audioOffsetSeconds, nowMs)
        file.appendText(bm.toJsonLine() + "\n", Charsets.UTF_8)
        return bm
    }

    @Synchronized
    fun loadAll(): List<BeeBookmark> = loadState().first

    @Synchronized
    fun delete(epochMs: Long): BeeBookmark? {
        val (loaded, tombstones) = loadState()
        val all = loaded.toMutableList()
        val idx = all.indexOfFirst { it.epochMs == epochMs }
        if (idx < 0) return null
        val removed = all.removeAt(idx)
        val nowMs = System.currentTimeMillis()
        tombstones[epochMs] = max(nowMs, epochMs)

        val lines = ArrayList<String>(all.size + tombstones.size)
        for (bm in all) lines.add(bm.toJsonLine())
        for ((ms, delAt) in tombstones.entries.sortedBy { it.key }) {
            lines.add(
                JSONObject()
                    .put("epoch_ms", ms)
                    .put("deleted", true)
                    .put("deleted_at_ms", delAt)
                    .toString()
            )
        }
        val content = if (lines.isEmpty()) "" else lines.joinToString("\n") + "\n"
        file.writeText(content, Charsets.UTF_8)
        return removed
    }

    fun todayCount(nowMs: Long = System.currentTimeMillis()): Int {
        val prefix = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(nowMs))
        return loadAll().count { it.ts.startsWith(prefix) }
    }
}

// MARK: - Meeting Interval Markers (`meetings.jsonl` - exact iOS schema)

data class BeeMeetingSegment(
    val startEpochMs: Long,
    val endEpochMs: Long
) {
    val durationSeconds: Double get() = max(0.0, (endEpochMs - startEpochMs) / 1000.0)
}

data class ActiveMeetingDraft(
    val startedAtEpochMs: Long,
    val completedSegments: List<BeeMeetingSegment>,
    val currentSegmentStartEpochMs: Long?,
    val source: String
) {
    val isPaused: Boolean get() = currentSegmentStartEpochMs == null
    val isActivelyRecording: Boolean get() = currentSegmentStartEpochMs != null
    val completedDurationSeconds: Double get() = completedSegments.sumOf { it.durationSeconds }

    fun elapsedDuration(nowMs: Long = System.currentTimeMillis()): Double {
        var total = completedDurationSeconds
        if (currentSegmentStartEpochMs != null) {
            total += max(0.0, (nowMs - currentSegmentStartEpochMs) / 1000.0)
        }
        return total
    }

    fun toJson(): String {
        val segs = JSONArray()
        for (s in completedSegments) {
            segs.put(JSONObject().put("start_epoch_ms", s.startEpochMs).put("end_epoch_ms", s.endEpochMs))
        }
        val obj = JSONObject()
            .put("started_at_epoch_ms", startedAtEpochMs)
            .put("completed_segments", segs)
            .put("source", source)
        if (currentSegmentStartEpochMs != null) {
            obj.put("current_segment_start_epoch_ms", currentSegmentStartEpochMs)
        }
        return obj.toString()
    }

    companion object {
        fun fromJson(raw: String): ActiveMeetingDraft? = try {
            val obj = JSONObject(raw)
            val arr = obj.optJSONArray("completed_segments") ?: JSONArray()
            val segs = (0 until arr.length()).map { i ->
                val o = arr.getJSONObject(i)
                BeeMeetingSegment(o.getLong("start_epoch_ms"), o.getLong("end_epoch_ms"))
            }
            ActiveMeetingDraft(
                startedAtEpochMs = obj.getLong("started_at_epoch_ms"),
                completedSegments = segs,
                currentSegmentStartEpochMs = if (obj.has("current_segment_start_epoch_ms") && !obj.isNull("current_segment_start_epoch_ms"))
                    obj.getLong("current_segment_start_epoch_ms") else null,
                source = obj.optString("source", "manual_button")
            )
        } catch (_: Exception) {
            null
        }
    }
}

data class BeeMeeting(
    val id: String,
    val startTs: String,
    val startEpochMs: Long,
    val endTs: String,
    val endEpochMs: Long,
    val segments: List<BeeMeetingSegment>,
    val source: String,
    val updatedAtMs: Long? = null
) {
    val effectiveUpdatedMs: Long get() = updatedAtMs ?: endEpochMs
    val effectiveSegments: List<BeeMeetingSegment>
        get() = segments.ifEmpty { listOf(BeeMeetingSegment(startEpochMs, endEpochMs)) }

    val pauseCount: Int
        get() = max(0, effectiveSegments.size - 1)

    val durationSeconds: Double
        get() = effectiveSegments.sumOf { it.durationSeconds }

    val dateFolder: String
        get() = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(startEpochMs))

    val formattedStartTime: String
        get() = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date(startEpochMs))

    val formattedEndTime: String
        get() = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date(endEpochMs))

    val formattedDuration: String
        get() = AdtsDurationCalculator.formatTime(durationSeconds)

    fun overlaps(createdAtMs: Long, durationSeconds: Double): Boolean {
        val segDurMs = (max(durationSeconds, 1.0) * 1000.0).roundToLong()
        val segEndMs = createdAtMs + segDurMs
        val minOverlapMs = min(3500L, max(1000L, segDurMs / 2L))
        return effectiveSegments.any { s ->
            val overlap = min(segEndMs, s.endEpochMs) - max(createdAtMs, s.startEpochMs)
            overlap >= minOverlapMs
        }
    }

    fun overlaps(segment: RecordedSegment): Boolean = overlaps(segment.createdAtMs, segment.durationSeconds)

    fun overlaps(trashed: TrashedSegment): Boolean = overlaps(trashed.createdAtMs, trashed.durationSeconds)

    fun toJsonLine(): String {
        val segArr = JSONArray()
        for (s in segments) {
            segArr.put(JSONObject().put("start_epoch_ms", s.startEpochMs).put("end_epoch_ms", s.endEpochMs))
        }
        val obj = JSONObject()
            .put("id", id)
            .put("start_ts", startTs)
            .put("start_epoch_ms", startEpochMs)
            .put("end_ts", endTs)
            .put("end_epoch_ms", endEpochMs)
            .put("segments", segArr)
            .put("source", source)
        if (updatedAtMs != null) {
            obj.put("updated_at_ms", updatedAtMs)
        }
        return obj.toString()
    }

    companion object {
        fun make(segments: List<BeeMeetingSegment>, source: String): BeeMeeting {
            val valid = segments.filter { it.endEpochMs > it.startEpochMs }.sortedBy { it.startEpochMs }
            val nowMs = System.currentTimeMillis()
            val finalSegs = valid.ifEmpty { listOf(BeeMeetingSegment(nowMs, nowMs + 1000)) }
            val firstMs = finalSegs.first().startEpochMs
            val lastMs = finalSegs.last().endEpochMs
            return BeeMeeting(
                id = UUID.randomUUID().toString().lowercase(Locale.US),
                startTs = formatIso8601(firstMs),
                startEpochMs = firstMs,
                endTs = formatIso8601(lastMs),
                endEpochMs = lastMs,
                segments = finalSegs,
                source = source
            )
        }

        fun fromJsonLine(line: String): BeeMeeting? = try {
            val obj = JSONObject(line)
            val arr = obj.optJSONArray("segments")
            val segs = if (arr != null && arr.length() > 0) {
                (0 until arr.length()).map { i ->
                    val o = arr.getJSONObject(i)
                    BeeMeetingSegment(o.getLong("start_epoch_ms"), o.getLong("end_epoch_ms"))
                }
            } else {
                listOf(BeeMeetingSegment(obj.getLong("start_epoch_ms"), obj.getLong("end_epoch_ms")))
            }
            BeeMeeting(
                id = obj.getString("id"),
                startTs = obj.getString("start_ts"),
                startEpochMs = obj.getLong("start_epoch_ms"),
                endTs = obj.getString("end_ts"),
                endEpochMs = obj.getLong("end_epoch_ms"),
                segments = segs,
                source = obj.optString("source", "manual_button"),
                updatedAtMs = if (obj.has("updated_at_ms") && !obj.isNull("updated_at_ms")) obj.getLong("updated_at_ms") else null
            )
        } catch (_: Exception) {
            null
        }
    }
}

data class TrashedMeetingRecord(
    val meeting: BeeMeeting,
    val deletedAtEpochMs: Long
) {
    fun toJsonLine(): String = JSONObject().apply {
        put("meeting", JSONObject(meeting.toJsonLine()))
        put("deleted_at_epoch_ms", deletedAtEpochMs)
    }.toString()

    companion object {
        fun fromJsonLine(line: String): TrashedMeetingRecord? = try {
            val obj = JSONObject(line)
            val mObj = obj.optJSONObject("meeting") ?: return null
            val meeting = BeeMeeting.fromJsonLine(mObj.toString()) ?: return null
            TrashedMeetingRecord(meeting, obj.getLong("deleted_at_epoch_ms"))
        } catch (_: Exception) {
            null
        }
    }
}

class MeetingStore(baseDir: File) {
    val file = File(baseDir, "meetings.jsonl")
    val trashFile = File(baseDir, "trashed_meetings.jsonl")

    private fun loadState(): Pair<List<BeeMeeting>, MutableMap<String, Long>> {
        if (!file.exists()) return emptyList<BeeMeeting>() to LinkedHashMap()
        val activeById = LinkedHashMap<String, BeeMeeting>()
        val tombstones = LinkedHashMap<String, Long>()
        for (raw in file.readLines(Charsets.UTF_8)) {
            val line = raw.trim()
            if (line.isEmpty()) continue
            val obj = runCatching { JSONObject(line) }.getOrNull() ?: continue
            if (obj.optBoolean("deleted", false)) {
                val id = obj.optString("id", "").trim()
                if (id.isNotEmpty()) {
                    val delAt = obj.optLong("deleted_at_ms", 0L)
                    tombstones[id] = max(tombstones[id] ?: 0L, delAt)
                    val existing = activeById[id]
                    if (existing != null && delAt >= existing.effectiveUpdatedMs) {
                        activeById.remove(id)
                    }
                }
                continue
            }
            val m = BeeMeeting.fromJsonLine(line) ?: continue
            val delAt = tombstones[m.id]
            if (delAt != null && delAt >= m.effectiveUpdatedMs) continue
            if (delAt != null && m.effectiveUpdatedMs > delAt) tombstones.remove(m.id)
            val prev = activeById[m.id]
            if (prev != null && prev.effectiveUpdatedMs > m.effectiveUpdatedMs) continue
            activeById[m.id] = m
        }
        return activeById.values.sortedBy { it.startEpochMs } to tombstones
    }

    @Synchronized
    fun append(segments: List<BeeMeetingSegment>, source: String): BeeMeeting {
        val m = BeeMeeting.make(segments, source)
        append(m)
        return m
    }

    @Synchronized
    fun append(meeting: BeeMeeting) {
        val (loaded, tombstones) = loadState()
        val all = loaded.toMutableList()
        tombstones.remove(meeting.id)
        if (all.none { it.id == meeting.id }) {
            all.add(meeting)
            all.sortBy { it.startEpochMs }
            writeState(all, tombstones)
        }
    }

    @Synchronized
    fun loadAll(): List<BeeMeeting> = loadState().first

    @Synchronized
    fun delete(id: String): BeeMeeting? = delete(setOf(id)).firstOrNull()

    @Synchronized
    fun delete(ids: Set<String>): List<BeeMeeting> {
        if (ids.isEmpty()) return emptyList()
        val (loaded, tombstones) = loadState()
        val all = loaded.toMutableList()
        val removed = ArrayList<BeeMeeting>()
        val nowMs = System.currentTimeMillis()
        val it = all.iterator()
        while (it.hasNext()) {
            val m = it.next()
            if (m.id in ids) {
                removed.add(m)
                tombstones[m.id] = max(nowMs, m.effectiveUpdatedMs + 1L)
                it.remove()
            }
        }
        if (removed.isNotEmpty()) writeState(all, tombstones)
        return removed
    }

    @Synchronized
    fun moveToTrash(ids: Set<String>, nowMs: Long = System.currentTimeMillis()): List<BeeMeeting> {
        if (ids.isEmpty()) return emptyList()
        val (loaded, tombstones) = loadState()
        val all = loaded.toMutableList()
        val moved = ArrayList<BeeMeeting>()
        val it = all.iterator()
        while (it.hasNext()) {
            val m = it.next()
            if (m.id in ids) {
                moved.add(m)
                tombstones[m.id] = max(nowMs, m.effectiveUpdatedMs + 1L)
                it.remove()
            }
        }
        if (moved.isEmpty()) return emptyList()
        writeState(all, tombstones)

        val trashed = loadTrashed(nowMs).toMutableList()
        val existingIds = trashed.mapTo(HashSet()) { it.meeting.id }
        for (m in moved) {
            if (m.id !in existingIds) {
                trashed.add(TrashedMeetingRecord(m, nowMs))
            }
        }
        writeTrashed(trashed)
        return moved
    }

    @Synchronized
    fun restoreMatching(segment: RecordedSegment, nowMs: Long = System.currentTimeMillis()): List<BeeMeeting> {
        val trashed = loadTrashed(nowMs).toMutableList()
        if (trashed.isEmpty()) return emptyList()
        val restored = ArrayList<BeeMeeting>()
        val it = trashed.iterator()
        while (it.hasNext()) {
            val rec = it.next()
            if (rec.meeting.overlaps(segment)) {
                val bumpMs = max(nowMs, max(rec.deletedAtEpochMs, rec.meeting.effectiveUpdatedMs) + 1L)
                restored.add(rec.meeting.copy(updatedAtMs = bumpMs))
                it.remove()
            }
        }
        if (restored.isEmpty()) return emptyList()
        writeTrashed(trashed)

        val (loaded, tombstones) = loadState()
        val all = loaded.toMutableList()
        val activeIds = all.mapTo(HashSet()) { it.id }
        for (m in restored) {
            tombstones.remove(m.id)
            if (m.id !in activeIds) all.add(m)
        }
        all.sortBy { it.startEpochMs }
        writeState(all, tombstones)
        return restored
    }

    @Synchronized
    fun pruneTrashedMeetings(
        remainingTrashed: List<TrashedSegment>,
        activeSegments: List<RecordedSegment>,
        nowMs: Long = System.currentTimeMillis()
    ) {
        val original = loadTrashed(nowMs)
        val kept = original.filter { rec ->
            remainingTrashed.any { rec.meeting.overlaps(it) } || activeSegments.any { rec.meeting.overlaps(it) }
        }
        if (kept.size != original.size) writeTrashed(kept)
    }

    @Synchronized
    fun emptyTrash() {
        if (trashFile.exists()) trashFile.delete()
    }

    private fun writeState(all: List<BeeMeeting>, tombstones: Map<String, Long>) {
        val lines = ArrayList<String>(all.size + tombstones.size)
        for (m in all) lines.add(m.toJsonLine())
        for ((id, delAt) in tombstones.entries.sortedBy { it.key }) {
            lines.add(
                JSONObject()
                    .put("id", id)
                    .put("deleted", true)
                    .put("deleted_at_ms", delAt)
                    .toString()
            )
        }
        val content = if (lines.isEmpty()) "" else lines.joinToString("\n") + "\n"
        file.writeText(content, Charsets.UTF_8)
    }

    private fun loadTrashed(nowMs: Long): List<TrashedMeetingRecord> {
        if (!trashFile.exists()) return emptyList()
        val cutoffMs = nowMs - RecordingSegmentWriter.TRASH_RETENTION_DAYS * 86_400_000L
        var dropped = false
        val out = ArrayList<TrashedMeetingRecord>()
        for (line in trashFile.readLines(Charsets.UTF_8)) {
            val rec = line.trim().takeIf(String::isNotEmpty)?.let(TrashedMeetingRecord::fromJsonLine) ?: continue
            if (rec.deletedAtEpochMs < cutoffMs) {
                dropped = true
            } else {
                out.add(rec)
            }
        }
        if (dropped) writeTrashed(out)
        return out
    }

    private fun writeTrashed(items: List<TrashedMeetingRecord>) {
        if (items.isEmpty()) {
            if (trashFile.exists()) trashFile.delete()
            return
        }
        val content = items.joinToString("\n") { it.toJsonLine() } + "\n"
        trashFile.writeText(content, Charsets.UTF_8)
    }
}

internal fun formatIso8601(epochMs: Long): String {
    val sdf = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssXXX", Locale.US)
    sdf.timeZone = TimeZone.getDefault()
    return sdf.format(Date(epochMs))
}

// MARK: - Speech-Calibrated Waveform Extractor & Persistent 64-Bin Disk Cache (1:1 iOS Parity)

object AudioWaveformCache {
    const val DEFAULT_BIN_COUNT = 128

    private val mainHandler = Handler(Looper.getMainLooper())
    private val memoryCache = ConcurrentHashMap<String, FloatArray>()
    private val latestByFileName = ConcurrentHashMap<String, FloatArray>()
    private val pendingLock = Any()
    private val pendingCallbacks = HashMap<String, MutableList<(FloatArray) -> Unit>>()
    private val executor = Executors.newFixedThreadPool(4) { r ->
        Thread(r, "bee-waveform").apply { priority = Thread.NORM_PRIORITY }
    }
    private val prewarmExecutor = Executors.newFixedThreadPool(2) { r ->
        Thread(r, "bee-waveform-prewarm").apply { priority = Thread.NORM_PRIORITY - 2 }
    }
    @Volatile private var cacheDir: File? = null

    fun init(baseCacheDir: File) {
        val legacyV1 = File(baseCacheDir, "BeeWaveforms_v1")
        val legacyV2 = File(baseCacheDir, "BeeWaveforms_v2")
        val dir = File(baseCacheDir, "BeeWaveforms_v3")
        if (!dir.exists()) dir.mkdirs()
        cacheDir = dir
        executor.execute {
            try { if (legacyV1.exists()) legacyV1.deleteRecursively() } catch (_: Exception) {}
            try { if (legacyV2.exists()) legacyV2.deleteRecursively() } catch (_: Exception) {}
        }
    }

    private fun cacheKey(file: File, fileSize: Long): String = "${file.name}_$fileSize"

    private fun diskFile(key: String): File? = cacheDir?.let { File(it, "$key.wf128") }

    fun store(bins: FloatArray, file: File, fileSize: Long) {
        if (fileSize < 16L || bins.size != DEFAULT_BIN_COUNT) return
        val key = cacheKey(file, fileSize)
        memoryCache[key] = bins
        latestByFileName[file.name] = bins
        diskFile(key)?.let { df ->
            try {
                val bytes = ByteArray(bins.size) { idx ->
                    (bins[idx] * 255.0f).roundToInt().coerceIn(0, 255).toByte()
                }
                df.writeBytes(bytes)
            } catch (_: Exception) {}
        }
        val callbacks: List<(FloatArray) -> Unit> = synchronized(pendingLock) {
            pendingCallbacks.remove(key)?.toList() ?: emptyList()
        }
        if (callbacks.isNotEmpty()) {
            mainHandler.post { callbacks.forEach { it(bins) } }
        }
    }

    fun updateLivePreview(bins: FloatArray, fileName: String) {
        if (bins.isNotEmpty()) {
            latestByFileName[fileName] = bins
        }
    }

    fun prewarm(segments: List<RecordedSegment>, excludingActiveFileName: String?, maxCount: Int = 80) {
        segments.asSequence()
            .filter { it.fileName != excludingActiveFileName && it.fileSizeBytes >= 16L }
            .take(maxCount)
            .forEach { seg ->
                val key = cacheKey(seg.file, seg.fileSizeBytes)
                val df = diskFile(key)
                if (memoryCache.containsKey(key) || (df != null && df.exists())) return@forEach
                prewarmExecutor.execute {
                    if (df != null && df.exists()) return@execute
                    val bins = extractSpeechBins(seg.file, DEFAULT_BIN_COUNT)
                    store(bins, seg.file, seg.fileSizeBytes)
                }
            }
    }

    fun cached(file: File, fileSize: Long): FloatArray? {
        if (fileSize < 16L) return null
        val key = cacheKey(file, fileSize)
        memoryCache[key]?.let { return it }

        val df = diskFile(key)
        if (df != null && df.exists() && df.length() == DEFAULT_BIN_COUNT.toLong()) {
            val raw = try { df.readBytes() } catch (_: Exception) { null }
            if (raw != null && raw.size == DEFAULT_BIN_COUNT) {
                val bins = FloatArray(DEFAULT_BIN_COUNT) { i -> (raw[i].toInt() and 0xFF) / 255.0f }
                memoryCache[key] = bins
                latestByFileName[file.name] = bins
                return bins
            }
        }
        return latestByFileName[file.name]
    }

    fun load(file: File, fileSize: Long, onResult: (FloatArray) -> Unit) {
        if (fileSize < 16L) {
            onResult(FloatArray(DEFAULT_BIN_COUNT))
            return
        }
        val key = cacheKey(file, fileSize)
        memoryCache[key]?.let {
            onResult(it)
            return
        }
        val df = diskFile(key)
        if (df != null && df.exists() && df.length() == DEFAULT_BIN_COUNT.toLong()) {
            val raw = try { df.readBytes() } catch (_: Exception) { null }
            if (raw != null && raw.size == DEFAULT_BIN_COUNT) {
                val bins = FloatArray(DEFAULT_BIN_COUNT) { i -> (raw[i].toInt() and 0xFF) / 255.0f }
                memoryCache[key] = bins
                latestByFileName[file.name] = bins
                onResult(bins)
                return
            }
        }
        synchronized(pendingLock) {
            val existing = pendingCallbacks[key]
            if (existing != null) {
                existing.add(onResult)
                return
            }
            pendingCallbacks[key] = mutableListOf(onResult)
        }

        executor.execute {
            val bins = extractSpeechBins(file, DEFAULT_BIN_COUNT)
            store(bins, file, fileSize)
        }
    }

    fun resampleSmooth(bins: FloatArray, targetCount: Int): FloatArray {
        if (bins.isEmpty() || targetCount <= 0) return FloatArray(0)
        if (bins.size == targetCount) return bins
        if (targetCount == 1) return floatArrayOf(bins.maxOrNull() ?: 0f)
        val n = bins.size
        if (targetCount > n) {
            val out = FloatArray(targetCount)
            val scale = (n - 1).toFloat() / (targetCount - 1).toFloat()
            for (i in 0 until targetCount) {
                val pos = i * scale
                val lo = pos.toInt().coerceIn(0, n - 1)
                val hi = min(lo + 1, n - 1)
                val frac = (0.5f - 0.5f * kotlin.math.cos(PI.toFloat() * (pos - lo)))
                out[i] = bins[lo] * (1f - frac) + bins[hi] * frac
            }
            return out
        }
        return downsample(bins, targetCount)
    }

    fun downsample(bins: FloatArray, targetCount: Int): FloatArray {
        if (bins.isEmpty() || targetCount <= 0) return FloatArray(0)
        if (bins.size == targetCount) return bins
        val out = FloatArray(targetCount)
        val n = bins.size.toFloat()
        val m = targetCount.toFloat()
        for (i in 0 until targetCount) {
            val lo = ((i * n) / m).toInt().coerceIn(0, bins.size - 1)
            val hi = kotlin.math.ceil(((i + 1) * n) / m).toInt().coerceIn(lo + 1, bins.size)
            var peak = 0f
            var sum = 0f
            var cnt = 0
            for (idx in lo until hi) {
                val v = bins[idx]
                if (v > peak) peak = v
                sum += v
                cnt++
            }
            val mean = if (cnt > 0) sum / cnt else peak
            out[i] = 0.72f * peak + 0.28f * mean
        }
        return smoothSpeechContour(out)
    }

    fun smoothSpeechContour(raw: FloatArray): FloatArray {
        val count = raw.size
        if (count < 3) return raw
        val filled = raw.copyOf()
        for (i in 0 until count) {
            var leftMax = 0f
            if (i >= 1) leftMax = max(leftMax, raw[i - 1])
            if (i >= 2) leftMax = max(leftMax, raw[i - 2])
            var rightMax = 0f
            if (i + 1 < count) rightMax = max(rightMax, raw[i + 1])
            if (i + 2 < count) rightMax = max(rightMax, raw[i + 2])
            val bridge = min(leftMax, rightMax)
            if (bridge > 0.16f && filled[i] < bridge * 0.64f) {
                filled[i] = bridge * 0.64f
            }
        }
        val smoothed = FloatArray(count)
        for (i in 0 until count) {
            val l2 = filled[max(0, i - 2)]
            val l1 = filled[max(0, i - 1)]
            val c  = filled[i]
            val r1 = filled[min(count - 1, i + 1)]
            val r2 = filled[min(count - 1, i + 2)]
            val avg = 0.11f * l2 + 0.24f * l1 + 0.30f * c + 0.24f * r1 + 0.11f * r2
            val v = 0.58f * avg + 0.42f * max(avg, c)
            smoothed[i] = if (v < 0.075f) 0f else min(1.0f, v)
        }
        return smoothed
    }

    fun vocalSubBlockDbs(pcm: FloatArray, sampleRate: Int): FloatArray {
        val n = pcm.size
        if (n == 0) return FloatArray(0)
        val sr = max(sampleRate, 8000).toFloat()
        val dt = 1.0f / sr
        val rcHp = 1.0f / (2.0f * PI.toFloat() * 280.0f)
        val alphaHp = rcHp / (rcHp + dt)
        val rcLp = 1.0f / (2.0f * PI.toFloat() * 3400.0f)
        val alphaLp = dt / (rcLp + dt)

        var prevX = pcm[0]
        var prevHp = 0f
        var prevLp = 0f
        val subLen = min(512, n)
        val blocks = (n + subLen - 1) / subLen
        val out = FloatArray(blocks)
        var bIdx = 0
        var idx = 0

        while (idx < n) {
            val end = min(idx + subLen, n)
            var sumSq = 0f
            for (j in idx until end) {
                val x = pcm[j]
                prevHp = alphaHp * (prevHp + x - prevX)
                prevX = x
                prevLp += alphaLp * (prevHp - prevLp)
                sumSq += prevLp * prevLp
            }
            val r = sqrt(sumSq / max(end - idx, 1).toFloat())
            out[bIdx++] = 20.0f * log10(max(r, 1e-5f))
            idx = end
        }
        return if (bIdx == out.size) out else out.copyOf(bIdx)
    }

    fun summarizeBucket(subDbs: List<Float>): Pair<Float, Float> {
        if (subDbs.isEmpty()) return -70f to 0f
        val sorted = subDbs.sorted()
        val pk = sorted.last()
        val p75 = sorted[min(sorted.size - 1, (sorted.size * 0.75f).toInt())]
        val p15 = sorted[min(sorted.size - 1, (sorted.size * 0.15f).toInt())]
        return (0.84f * pk + 0.16f * p75) to max(0f, pk - p15)
    }

    fun finalizeLiveBuckets(
        levelDbs: FloatArray,
        modDbs: FloatArray,
        keptFraction: Double = 1.0,
        targetBinCount: Int = DEFAULT_BIN_COUNT
    ): FloatArray {
        if (levelDbs.isEmpty() || levelDbs.size != modDbs.size || targetBinCount <= 0) {
            return FloatArray(targetBinCount)
        }
        val keepCount = (levelDbs.size * keptFraction.coerceIn(0.05, 1.0)).roundToInt().coerceIn(1, levelDbs.size)
        val n = keepCount
        val binLvls = FloatArray(targetBinCount) { -70f }
        val binMods = FloatArray(targetBinCount)

        if (n < targetBinCount) {
            for (b in 0 until targetBinCount) {
                val pos = (b.toFloat() * max(n - 1, 0)) / max(targetBinCount - 1, 1).toFloat()
                val lo = pos.toInt().coerceIn(0, n - 1)
                val hi = min(lo + 1, n - 1)
                val frac = pos - lo
                binLvls[b] = levelDbs[lo] * (1f - frac) + levelDbs[hi] * frac
                binMods[b] = max(modDbs[lo], modDbs[hi])
            }
        } else {
            for (b in 0 until targetBinCount) {
                val s0 = (b * n) / targetBinCount
                val s1 = max(s0 + 1, ((b + 1) * n) / targetBinCount)
                val slice = FloatArray(s1 - s0) { idx -> levelDbs[s0 + idx] }
                slice.sort()
                val pk = slice.last()
                val p70 = slice[min(slice.size - 1, (slice.size * 0.70f).toInt())]
                var maxMod = 0f
                for (idx in s0 until s1) {
                    if (modDbs[idx] > maxMod) maxMod = modDbs[idx]
                }
                binLvls[b] = 0.82f * pk + 0.18f * p70
                binMods[b] = maxMod
            }
        }
        return normalizeVocalBuckets(binLvls, binMods, isShortOrLiveStart = n < 40)
    }

    fun normalizeVocalBuckets(
        levelDbs: FloatArray,
        modDbs: FloatArray,
        isShortOrLiveStart: Boolean
    ): FloatArray {
        val count = levelDbs.size
        if (count == 0 || modDbs.size != count) return FloatArray(0)
        if (count < 8) {
            val gate = -44.0f
            val span = 19.0f
            val raw = FloatArray(count) { i ->
                if (levelDbs[i] <= gate) 0f
                else (((levelDbs[i] - gate) / span).coerceIn(0f, 1f)).pow(0.58f)
            }
            return smoothSpeechContour(raw)
        }

        val sortedDb = levelDbs.sortedArray()
        val sortedMod = modDbs.sortedArray()
        val p18 = sortedDb[min(count - 1, (count * 0.18f).toInt())]
        val p50 = sortedDb[count / 2]
        val p90 = sortedDb[min(count - 1, (count * 0.90f).toInt())]
        val peakDb = sortedDb.last()
        val medMod = sortedMod[count / 2]

        val ambient = when {
            (p90 - p18) < 5.0f && medMod < 5.5f -> p50
            isShortOrLiveStart || (p18 > -43.0f && medMod >= 6.0f) -> min(p18, -46.5f)
            else -> p18.coerceIn(-51.5f, -34.0f)
        }

        val baseGate = max(-44.0f, ambient + 4.5f)
        val spanDb = (peakDb - baseGate + 2.0f).coerceIn(15.0f, 24.0f)
        val applyModPenalty = !isShortOrLiveStart && count >= 24

        val raw = FloatArray(count) { i ->
            val gate = baseGate + if (applyModPenalty && modDbs[i] < 3.8f) 4.2f else 0f
            val db = levelDbs[i]
            if (db <= gate) 0f
            else (((db - gate) / spanDb).coerceIn(0f, 1f)).pow(0.58f)
        }
        return smoothSpeechContour(raw)
    }

    private data class FrameSlice(val offset: Int, val length: Int, val sr: Int)

    fun extractSpeechBins(file: File, binCount: Int = DEFAULT_BIN_COUNT): FloatArray {
        val bytes = try {
            if (!file.exists() || file.length() < 16L) return FloatArray(binCount)
            file.readBytes()
        } catch (_: Exception) {
            return FloatArray(binCount)
        }
        val totalBytes = bytes.size
        val slices = ArrayList<FrameSlice>(min(totalBytes / 180, 6000))
        var i = 0
        while (i + 7 <= totalBytes) {
            if ((bytes[i].toInt() and 0xFF) == 0xFF && (bytes[i + 1].toInt() and 0xF6) == 0xF0) {
                val flen = ((bytes[i + 3].toInt() and 0x03) shl 11) or
                    ((bytes[i + 4].toInt() and 0xFF) shl 3) or
                    ((bytes[i + 5].toInt() ushr 5) and 0x07)
                if (flen in 7..2048 && i + flen <= totalBytes) {
                    val srIdx = (bytes[i + 2].toInt() ushr 2) and 0x0F
                    val sr = AdtsFrame.SAMPLE_RATES.getOrElse(srIdx) { 16000 }.let { if (it > 0) it else 16000 }
                    slices.add(FrameSlice(i, flen, sr))
                    i += flen
                    continue
                }
            }
            i++
        }

        val totalFrames = slices.size
        if (totalFrames == 0) return FloatArray(binCount)

        val decoder = AdtsFrameDecoder()
        var lastDecodedIdx = -2
        val levelDbs = FloatArray(binCount) { -70f }
        val modDbs = FloatArray(binCount)
        val maxSamplesPerBin = 8

        fun decodeFrameSubDbs(fIdx: Int): FloatArray {
            if (fIdx > lastDecodedIdx + 1 && fIdx > 0) {
                val warm = slices[fIdx - 1]
                decoder.decode(bytes.copyOfRange(warm.offset, warm.offset + warm.length), warm.sr)
            }
            val s = slices[fIdx]
            lastDecodedIdx = fIdx
            val pcm = decoder.decode(bytes.copyOfRange(s.offset, s.offset + s.length), s.sr) ?: return FloatArray(0)
            if (pcm.isEmpty()) return FloatArray(0)
            return vocalSubBlockDbs(pcm, s.sr)
        }

        try {
            if (totalFrames < binCount) {
                val perLvl = FloatArray(totalFrames) { -70f }
                val perMod = FloatArray(totalFrames)
                for (f in 0 until totalFrames) {
                    val subs = decodeFrameSubDbs(f).toList()
                    val (lvl, mod) = summarizeBucket(subs)
                    perLvl[f] = lvl
                    perMod[f] = mod
                }
                for (b in 0 until binCount) {
                    val pos = (b.toFloat() * max(totalFrames - 1, 0)) / max(binCount - 1, 1).toFloat()
                    val lo = pos.toInt().coerceIn(0, totalFrames - 1)
                    val hi = min(lo + 1, totalFrames - 1)
                    val frac = pos - lo
                    levelDbs[b] = perLvl[lo] * (1f - frac) + perLvl[hi] * frac
                    modDbs[b] = max(perMod[lo], perMod[hi])
                }
            } else {
                for (b in 0 until binCount) {
                    val fStart = (b * totalFrames) / binCount
                    val fEnd = max(fStart + 1, ((b + 1) * totalFrames) / binCount)
                    val span = fEnd - fStart
                    val picks = min(span, maxSamplesPerBin)
                    val subList = ArrayList<Float>(picks * 2)
                    for (p in 0 until picks) {
                        val fIdx = min(fEnd - 1, fStart + (p * span) / picks)
                        for (v in decodeFrameSubDbs(fIdx)) subList.add(v)
                    }
                    val (lvl, mod) = summarizeBucket(subList)
                    levelDbs[b] = lvl
                    modDbs[b] = mod
                }
            }
        } finally {
            decoder.release()
        }

        return normalizeVocalBuckets(
            levelDbs = levelDbs,
            modDbs = modDbs,
            isShortOrLiveStart = totalFrames < 160
        )
    }
}
