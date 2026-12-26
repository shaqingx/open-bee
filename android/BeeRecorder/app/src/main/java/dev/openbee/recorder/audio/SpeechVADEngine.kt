package dev.openbee.recorder.audio

import android.content.Context
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import ai.onnxruntime.TensorInfo
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.nio.LongBuffer
import kotlin.math.PI
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * Decodes single 16kHz ADTS/AAC frames into mono Float32 PCM purely via Android MediaCodec
 * without touching AudioRecord, AudioFocus, or speaker routes (safe in background service).
 */
class AdtsFrameDecoder {
    private var codec: MediaCodec? = null
    private var currentSampleRate = 0
    private var currentChannels = 0
    private val bufferInfo = MediaCodec.BufferInfo()

    fun reset() {
        release()
    }

    fun release() {
        try {
            codec?.stop()
        } catch (_: Exception) {}
        try {
            codec?.release()
        } catch (_: Exception) {}
        codec = null
        currentSampleRate = 0
        currentChannels = 0
    }

    fun decode(adtsFrame: ByteArray, sampleRate: Int): FloatArray? {
        if (adtsFrame.size <= 7) return null
        if ((adtsFrame[0].toInt() and 0xFF) != 0xFF || (adtsFrame[1].toInt() and 0xF0) != 0xF0) return null

        val protectionAbsent = (adtsFrame[1].toInt() and 0x01) != 0
        val headerLen = if (protectionAbsent) 7 else 9
        if (adtsFrame.size <= headerLen) return null

        val srIdx = (adtsFrame[2].toInt() ushr 2) and 0x0F
        val chRaw = ((adtsFrame[2].toInt() and 0x01) shl 2) or ((adtsFrame[3].toInt() ushr 6) and 0x03)
        val channels = if (chRaw in 1..2) chRaw else 1
        val sr = max(sampleRate, 8000)

        if (codec == null || currentSampleRate != sr || currentChannels != channels) {
            if (!setupCodec(sr, srIdx, channels)) return null
        }
        val mc = codec ?: return null

        val rawPayloadLen = adtsFrame.size - headerLen
        return try {
            val inIdx = mc.dequeueInputBuffer(5_000L)
            if (inIdx >= 0) {
                val inBuf = mc.getInputBuffer(inIdx) ?: return null
                inBuf.clear()
                inBuf.put(adtsFrame, headerLen, rawPayloadLen)
                mc.queueInputBuffer(inIdx, 0, rawPayloadLen, 0L, 0)
            }

            var outSamples: FloatArray? = null
            var attempts = 0
            while (attempts < 4) {
                attempts++
                val outIdx = mc.dequeueOutputBuffer(bufferInfo, 5_000L)
                when {
                    outIdx >= 0 -> {
                        val outBuf = mc.getOutputBuffer(outIdx)
                        if (outBuf != null && bufferInfo.size > 0) {
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            val shortCount = bufferInfo.size / 2
                            val shorts = ShortArray(shortCount)
                            outBuf.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(shorts)
                            outSamples = if (channels == 1) {
                                FloatArray(shortCount) { i -> shorts[i] / 32768.0f }
                            } else {
                                val monoCount = shortCount / 2
                                FloatArray(monoCount) { i ->
                                    ((shorts[i * 2].toInt() + shorts[i * 2 + 1].toInt()) * 0.5f) / 32768.0f
                                }
                            }
                        }
                        mc.releaseOutputBuffer(outIdx, false)
                        if (outSamples != null) break
                    }
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> continue
                    else -> break
                }
            }
            outSamples
        } catch (_: Exception) {
            release()
            null
        }
    }

    private fun setupCodec(sampleRate: Int, srIdx: Int, channels: Int): Boolean {
        release()
        return try {
            val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channels)
            // AudioSpecificConfig (2 bytes): 5 bits objectType (AAC-LC = 2) + 4 bits srIdx + 4 bits channels + 3 bits 0
            val asc0 = ((MediaCodecInfo.CodecProfileLevel.AACObjectLC shl 3) or (srIdx ushr 1)).toByte()
            val asc1 = (((srIdx and 0x01) shl 7) or (channels shl 3)).toByte()
            fmt.setByteBuffer("csd-0", ByteBuffer.wrap(byteArrayOf(asc0, asc1)))
            fmt.setInteger(MediaFormat.KEY_IS_ADTS, 0)
            fmt.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 4096)

            val created = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            created.configure(fmt, null, null, 0)
            created.start()
            codec = created
            currentSampleRate = sampleRate
            currentChannels = channels
            true
        } catch (_: Exception) {
            release()
            false
        }
    }
}

/**
 * Neural human-speech detector backed by Silero VAD ONNX (CPU-only via ONNX Runtime),
 * mirroring iOS `SpeechVADEngine.swift` (120Hz HPF + AGC + Silero 512-sample LSTM + onset/hangover).
 * Automatically adapts to Silero v5 (`state` [2,1,128]) or v4 (`h`/`c`) ONNX signatures,
 * with a conservative RMS fallback if ONNX model is unavailable.
 */
class SpeechVADEngine(context: Context) {
    data class FrameAnalysis(
        val rms: Float,
        val probability: Float,
        val speechActive: Boolean,
        val speechOnsetTriggered: Boolean,
        val isNeuralModelLoaded: Boolean
    )

    private val chunkSize = 512
    private val contextSize = 64
    private val hiddenSize = 128

    private var ortEnv: OrtEnvironment? = null
    private var session: OrtSession? = null
    private var usesCombinedState = true
    private var expectsContextPrefix = false
    private var srIsScalar = true

    private var stateV5 = FloatArray(2 * 1 * hiddenSize)
    private var stateH = FloatArray(2 * 1 * 64)
    private var stateC = FloatArray(2 * 1 * 64)
    private var contextBuffer = FloatArray(contextSize)
    private var subframesSinceStateReset = 0

    // 1st-order high-pass filter (~120Hz @ 16kHz)
    private var hpPrevX = 0f
    private var hpPrevY = 0f

    // Gentle AGC for quiet wearable speech
    private var smoothedGain = 5.0f
    private val targetRMS = 0.085f
    private val minSignalRMSForBoost = 0.0005f
    private val maxAGCGain = 24.0f

    // Sliding window onset & hangover state machine (matches iOS thresholds)
    private val recentProbs = ArrayDeque<Float>(16)
    private val onsetWindowSubframes = 14
    private var isCurrentlyInSpeech = false
    private var quietSubframesSinceSpeech = 0

    private val onsetMidProb = 0.45f
    private val onsetHighProb = 0.68f
    private val sustainProb = 0.28f
    private val hangoverSubframes = 20

    val isNeuralReady: Boolean get() = session != null

    init {
        loadModel(context)
    }

    private fun loadModel(context: Context) {
        try {
            val modelBytes = context.assets.open("silero_vad.onnx").use { it.readBytes() }
            val env = OrtEnvironment.getEnvironment()
            val opts = OrtSession.SessionOptions().apply {
                setIntraOpNumThreads(1)
                setInterOpNumThreads(1)
            }
            val s = env.createSession(modelBytes, opts)
            val inputs = s.inputNames
            usesCombinedState = inputs.contains("state")
            // Silero v5 expects 64-sample context prepended to 512 samples -> 576
            expectsContextPrefix = usesCombinedState
            val srInfo = s.inputInfo["sr"]?.info as? TensorInfo
            srIsScalar = srInfo?.shape?.isEmpty() ?: usesCombinedState
            ortEnv = env
            session = s
        } catch (_: Exception) {
            session = null
        }
    }

    fun reset(preserveNoiseFloor: Boolean = false) {
        hpPrevX = 0f
        hpPrevY = 0f
        contextBuffer.fill(0f)
        recentProbs.clear()
        isCurrentlyInSpeech = false
        quietSubframesSinceSpeech = 0
        subframesSinceStateReset = 0
        if (!preserveNoiseFloor) {
            smoothedGain = 4.0f
        }
        resetStates()
    }

    private fun resetStates() {
        stateV5.fill(0f)
        stateH.fill(0f)
        stateC.fill(0f)
        subframesSinceStateReset = 0
    }

    fun process(pcm: FloatArray, sampleRate: Int): FrameAnalysis {
        val n = pcm.size
        if (n < chunkSize) {
            return FrameAnalysis(0f, 0f, isCurrentlyInSpeech, false, isNeuralReady)
        }

        // 1. 120Hz High-pass filter
        val sr = max(sampleRate, 8000).toFloat()
        val rc = 1.0f / (2.0f * PI.toFloat() * 120.0f)
        val dt = 1.0f / sr
        val alpha = rc / (rc + dt)
        val hp = FloatArray(n)
        var px = hpPrevX
        var py = hpPrevY
        for (i in 0 until n) {
            val x = pcm[i]
            val y = alpha * (py + x - px)
            hp[i] = y
            px = x
            py = y
        }
        hpPrevX = px
        hpPrevY = py

        var peakProb = 0f
        var peakRMS = 0f
        var onsetTriggered = false

        val subCount = n / chunkSize
        val normSub = FloatArray(chunkSize)

        for (s in 0 until subCount) {
            val start = s * chunkSize
            var sumSq = 0f
            for (i in 0 until chunkSize) {
                val v = hp[start + i]
                sumSq += v * v
            }
            val rms = sqrt(sumSq / chunkSize)
            if (rms > peakRMS) peakRMS = rms

            // 2. Gentle AGC
            val desiredGain = if (rms >= minSignalRMSForBoost) {
                min(max(targetRMS / rms, 1.0f), maxAGCGain)
            } else {
                1.0f
            }
            val rate = if (desiredGain < smoothedGain) 0.35f else 0.12f
            smoothedGain = smoothedGain * (1.0f - rate) + desiredGain * rate

            val g = smoothedGain
            for (i in 0 until chunkSize) {
                normSub[i] = (hp[start + i] * g).coerceIn(-1.0f, 1.0f)
            }

            // 3. Silero ONNX inference
            val prob = if (rms < minSignalRMSForBoost * 0.5f) {
                0f
            } else {
                runSileroStep(normSub) ?: if (rms > 0.02f) 0.5f else 0f
            }
            if (prob > peakProb) peakProb = prob

            // 4. Sliding window onset / hangover
            recentProbs.addLast(prob)
            while (recentProbs.size > onsetWindowSubframes) {
                recentProbs.removeFirst()
            }

            if (!isCurrentlyInSpeech) {
                var midHits = 0
                var highHits = 0
                for (p in recentProbs) {
                    if (p >= onsetMidProb) midHits++
                    if (p >= onsetHighProb) highHits++
                }
                if (midHits >= 6 || highHits >= 4) {
                    isCurrentlyInSpeech = true
                    quietSubframesSinceSpeech = 0
                    onsetTriggered = true
                }
            } else {
                if (prob >= sustainProb) {
                    quietSubframesSinceSpeech = 0
                } else {
                    quietSubframesSinceSpeech++
                    if (quietSubframesSinceSpeech >= hangoverSubframes) {
                        isCurrentlyInSpeech = false
                    }
                }
            }

            subframesSinceStateReset++
            if (subframesSinceStateReset >= 937 && !isCurrentlyInSpeech && prob < 0.12f) {
                resetStates()
            }
        }

        return FrameAnalysis(
            rms = peakRMS,
            probability = peakProb,
            speechActive = isCurrentlyInSpeech,
            speechOnsetTriggered = onsetTriggered,
            isNeuralModelLoaded = isNeuralReady
        )
    }

    private fun runSileroStep(samples512: FloatArray): Float? {
        val env = ortEnv ?: return null
        val sess = session ?: return null
        return try {
            if (usesCombinedState) {
                val inputArr = if (expectsContextPrefix) {
                    FloatArray(contextSize + chunkSize).also {
                        System.arraycopy(contextBuffer, 0, it, 0, contextSize)
                        System.arraycopy(samples512, 0, it, contextSize, chunkSize)
                        System.arraycopy(samples512, chunkSize - contextSize, contextBuffer, 0, contextSize)
                    }
                } else {
                    samples512
                }
                val inputTensor = OnnxTensor.createTensor(env, FloatBuffer.wrap(inputArr), longArrayOf(1, inputArr.size.toLong()))
                val stateTensor = OnnxTensor.createTensor(env, FloatBuffer.wrap(stateV5), longArrayOf(2, 1, hiddenSize.toLong()))
                val srTensor = if (srIsScalar) {
                    OnnxTensor.createTensor(env, 16000L)
                } else {
                    OnnxTensor.createTensor(env, LongBuffer.wrap(longArrayOf(16000L)), longArrayOf(1))
                }
                try {
                    sess.run(mapOf("input" to inputTensor, "state" to stateTensor, "sr" to srTensor)).use { result ->
                        val outProb = (result[0].value as Array<FloatArray>)[0][0]
                        val nextState = result[1].value as Array<Array<FloatArray>>
                        var idx = 0
                        for (a in 0 until 2) {
                            for (c in 0 until hiddenSize) {
                                stateV5[idx++] = nextState[a][0][c]
                            }
                        }
                        if (outProb.isFinite()) outProb.coerceIn(0f, 1f) else 0f
                    }
                } finally {
                    inputTensor.close()
                    stateTensor.close()
                    srTensor.close()
                }
            } else {
                val inputTensor = OnnxTensor.createTensor(env, FloatBuffer.wrap(samples512), longArrayOf(1, chunkSize.toLong()))
                val hTensor = OnnxTensor.createTensor(env, FloatBuffer.wrap(stateH), longArrayOf(2, 1, 64))
                val cTensor = OnnxTensor.createTensor(env, FloatBuffer.wrap(stateC), longArrayOf(2, 1, 64))
                val srTensor = OnnxTensor.createTensor(env, LongBuffer.wrap(longArrayOf(16000L)), longArrayOf(1))
                try {
                    sess.run(mapOf("input" to inputTensor, "h" to hTensor, "c" to cTensor, "sr" to srTensor)).use { result ->
                        val outProb = (result[0].value as Array<FloatArray>)[0][0]
                        val nextH = result[1].value as Array<Array<FloatArray>>
                        val nextC = result[2].value as Array<Array<FloatArray>>
                        var idx = 0
                        for (a in 0 until 2) {
                            for (j in 0 until 64) {
                                stateH[idx] = nextH[a][0][j]
                                stateC[idx] = nextC[a][0][j]
                                idx++
                            }
                        }
                        if (outProb.isFinite()) outProb.coerceIn(0f, 1f) else 0f
                    }
                } finally {
                    inputTensor.close()
                    hTensor.close()
                    cTensor.close()
                    srTensor.close()
                }
            }
        } catch (_: Exception) {
            null
        }
    }

    fun release() {
        try { session?.close() } catch (_: Exception) {}
        session = null
    }
}
