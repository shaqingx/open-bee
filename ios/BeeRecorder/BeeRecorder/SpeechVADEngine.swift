import Accelerate
import AudioToolbox
import CoreML
import Foundation

/// Decodes single 16kHz (or arbitrary sample rate) ADTS/AAC frames into mono Float32 PCM
/// purely on CPU via `AudioToolbox` `AudioConverter` — safe in iOS `bluetooth-central`
/// background mode without touching `AVAudioSession`, GPU, or ANE.
final class AdtsFrameDecoder {
    private var converter: AudioConverterRef?
    private var currentSampleRate: Double = 0
    private var currentChannels: UInt32 = 0

    private final class InputContext {
        var packetBytes: [UInt8] = []
        var packetDesc = AudioStreamPacketDescription()
        var consumed = false
    }

    private let ctx = InputContext()
    private var pcmScratch = [Float](repeating: 0, count: 2048)

    deinit {
        if let conv = converter {
            AudioConverterDispose(conv)
        }
    }

    func reset() {
        if let conv = converter {
            AudioConverterReset(conv)
        }
    }

    /// Decodes one complete ADTS frame (including its 7- or 9-byte ADTS header) into mono Float32 PCM.
    func decode(adtsFrame: Data, sampleRate: Int) -> [Float]? {
        let bytes = [UInt8](adtsFrame)
        guard bytes.count > 7 else { return nil }
        guard bytes[0] == 0xFF && (bytes[1] & 0xF0) == 0xF0 else { return nil }

        let protectionAbsent = (bytes[1] & 0x01) != 0
        let headerLen = protectionAbsent ? 7 : 9
        guard bytes.count > headerLen else { return nil }

        let chRaw = Int(((bytes[2] & 0x01) << 2) | ((bytes[3] >> 6) & 0x03))
        let channels: UInt32 = (chRaw >= 1 && chRaw <= 2) ? UInt32(chRaw) : 1
        let sr = Double(max(sampleRate, 8000))

        if converter == nil || currentSampleRate != sr || currentChannels != channels {
            guard setupConverter(sampleRate: sr, channels: channels) else { return nil }
        }
        guard let conv = converter else { return nil }

        let rawPayload = Array(bytes[headerLen..<bytes.count])
        ctx.packetBytes = rawPayload
        ctx.packetDesc = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(rawPayload.count)
        )
        ctx.consumed = false

        var ioOutputPackets: UInt32 = 1024
        if pcmScratch.count < Int(ioOutputPackets) {
            pcmScratch = [Float](repeating: 0, count: Int(ioOutputPackets))
        }

        let status: OSStatus = pcmScratch.withUnsafeMutableBufferPointer { bufPtr in
            var outBufList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: ioOutputPackets * UInt32(MemoryLayout<Float>.size),
                    mData: bufPtr.baseAddress
                )
            )
            let userData = Unmanaged.passUnretained(ctx).toOpaque()
            return AudioConverterFillComplexBuffer(
                conv,
                Self.inputDataProc,
                userData,
                &ioOutputPackets,
                &outBufList,
                nil
            )
        }

        guard (status == noErr || status == -1), ioOutputPackets > 0 else {
            return nil
        }
        return Array(pcmScratch[0..<Int(ioOutputPackets)])
    }

    private func setupConverter(sampleRate: Double, channels: UInt32) -> Bool {
        if let old = converter {
            AudioConverterDispose(old)
            converter = nil
        }

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var newConv: AudioConverterRef?
        let st = AudioConverterNew(&inDesc, &outDesc, &newConv)
        guard st == noErr, let created = newConv else {
            return false
        }
        self.converter = created
        self.currentSampleRate = sampleRate
        self.currentChannels = channels
        return true
    }

    private static let inputDataProc: AudioConverterComplexInputDataProc = {
        _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
        guard let inUserData else {
            ioNumberDataPackets.pointee = 0
            return -1
        }
        let ctx = Unmanaged<InputContext>.fromOpaque(inUserData).takeUnretainedValue()
        if ctx.consumed || ctx.packetBytes.isEmpty {
            ioNumberDataPackets.pointee = 0
            return -1
        }
        ctx.consumed = true
        ioNumberDataPackets.pointee = 1
        ctx.packetBytes.withUnsafeMutableBytes { rawBuf in
            ioData.pointee.mNumberBuffers = 1
            ioData.pointee.mBuffers.mNumberChannels = 1
            ioData.pointee.mBuffers.mDataByteSize = UInt32(rawBuf.count)
            ioData.pointee.mBuffers.mData = rawBuf.baseAddress
        }
        if let outDescPtr = outDataPacketDescription {
            withUnsafeMutablePointer(to: &ctx.packetDesc) { descPtr in
                outDescPtr.pointee = descPtr
            }
        }
        return noErr
    }
}

/// Neural human-speech detector backed by Silero VAD v6.2.1 CoreML (`MLComputeUnits.cpuOnly`).
/// Runs 100% on CPU so it is completely safe in iOS `bluetooth-central` locked-screen background mode.
/// Combines:
/// 1. 120Hz high-pass filter (removes wrist bump / cloth handling rumble & DC offset)
/// 2. Gentle speech-band AGC normalization (lifts quiet/distant wearable speech into Silero's sweet spot
///    without amplifying pure electronic silence or blowing up transient knocks)
/// 3. Silero VAD v6.2.1 streaming 32ms (512-sample) LSTM neural network (640KB, ~0.25% CPU)
/// 4. Multi-window onset & hangover state machine (rejects single clicks/friction bursts while catching
///    short quiet utterances cleanly)
final class SpeechVADEngine {
    struct FrameAnalysis {
        let rms: Float
        let probability: Float
        let speechActive: Bool
        let speechOnsetTriggered: Bool
        let isNeuralModelLoaded: Bool
    }

    private let chunkSize = 512       // 32ms @ 16kHz
    private let contextSize = 64      // Silero v6 left context
    private let inputSize = 576       // 64 + 512
    private let hiddenSize = 128

    // CoreML Silero VAD (strictly CPU-only for background safety)
    private var model: MLModel?
    private var audioInputArray: MLMultiArray?
    private var stateH: MLMultiArray?
    private var stateC: MLMultiArray?
    private var contextBuffer = [Float](repeating: 0, count: 64)
    private var subframesSinceStateReset = 0

    // 1st-order high-pass filter (~120Hz @ 16kHz)
    private var hpPrevX: Float = 0
    private var hpPrevY: Float = 0

    // Gentle AGC for quiet wearable speech
    private var smoothedGain: Float = 5.0
    private let targetRMS: Float = 0.085
    private let minSignalRMSForBoost: Float = 0.0005
    private let maxAGCGain: Float = 24.0

    // Sliding window over recent 32ms subframes (14 subframes = 448ms)
    private var recentProbs: [Float] = []
    private let onsetWindowSubframes = 14
    private var isCurrentlyInSpeech = false
    private var quietSubframesSinceSpeech = 0

    // Thresholds tuned specifically against real Bee Frontier recordings
    private let onsetMidProb: Float = 0.45       // sustained moderate confidence (>= 6 of 14 subframes = 192ms)
    private let onsetHighProb: Float = 0.68      // high confidence (>= 4 of 14 subframes = 128ms)
    private let sustainProb: Float = 0.28        // hold threshold while mid-sentence
    private let hangoverSubframes = 20           // ~640ms pause tolerance within a sentence

    var isNeuralReady: Bool { model != nil }

    init(modelURL: URL? = nil) {
        let resolvedURL = modelURL
            ?? Bundle.main.url(forResource: "SileroVAD", withExtension: "mlmodelc")
        if let url = resolvedURL {
            loadModel(at: url)
        }
    }

    private func loadModel(at url: URL) {
        do {
            let cfg = MLModelConfiguration()
            // Critical: never use GPU/ANE in iOS bluetooth-central background execution
            cfg.computeUnits = .cpuOnly
            let loaded = try MLModel(contentsOf: url, configuration: cfg)
            self.model = loaded
            self.audioInputArray = try MLMultiArray(shape: [1, 1, NSNumber(value: inputSize)], dataType: .float16)
            self.stateH = try makeZeroStateArray()
            self.stateC = try makeZeroStateArray()
        } catch {
            self.model = nil
        }
    }

    private func makeZeroStateArray() throws -> MLMultiArray {
        let arr = try MLMultiArray(shape: [1, 1, NSNumber(value: hiddenSize)], dataType: .float16)
        let ptr = arr.dataPointer.assumingMemoryBound(to: UInt16.self)
        ptr.initialize(repeating: 0, count: hiddenSize)
        return arr
    }

    func reset(preserveNoiseFloor: Bool = false) {
        hpPrevX = 0
        hpPrevY = 0
        contextBuffer = [Float](repeating: 0, count: contextSize)
        recentProbs.removeAll(keepingCapacity: true)
        isCurrentlyInSpeech = false
        quietSubframesSinceSpeech = 0
        subframesSinceStateReset = 0
        if !preserveNoiseFloor {
            smoothedGain = 4.0
        }
        resetLSTMStates()
    }

    private func resetLSTMStates() {
        if let h = stateH {
            h.dataPointer.assumingMemoryBound(to: UInt16.self).initialize(repeating: 0, count: hiddenSize)
        }
        if let c = stateC {
            c.dataPointer.assumingMemoryBound(to: UInt16.self).initialize(repeating: 0, count: hiddenSize)
        }
        subframesSinceStateReset = 0
    }

    /// Analyze one decoded PCM frame (1024 samples = 64ms @ 16kHz -> two 512-sample Silero steps).
    func process(pcm: [Float], sampleRate: Int, isRecordingActive: Bool) -> FrameAnalysis {
        let n = pcm.count
        guard n >= chunkSize else {
            return FrameAnalysis(
                rms: 0,
                probability: 0,
                speechActive: isCurrentlyInSpeech,
                speechOnsetTriggered: false,
                isNeuralModelLoaded: model != nil
            )
        }

        // 1. 120Hz high-pass filter to strip low-frequency handling bumps, cloth rubs & DC offset
        let sr = Float(max(sampleRate, 8000))
        let rc = 1.0 / (2.0 * Float.pi * 120.0)
        let dt = 1.0 / sr
        let alpha = rc / (rc + dt)
        var hp = [Float](repeating: 0, count: n)
        var px = hpPrevX
        var py = hpPrevY
        for i in 0..<n {
            let x = pcm[i]
            let y = alpha * (py + x - px)
            hp[i] = y
            px = x
            py = y
        }
        hpPrevX = px
        hpPrevY = py

        var peakProb: Float = 0
        var peakRMS: Float = 0
        var onsetTriggered = false

        let subCount = n / chunkSize
        for s in 0..<subCount {
            let start = s * chunkSize
            let sub = Array(hp[start..<(start + chunkSize)])

            var rms: Float = 0
            vDSP_rmsqv(sub, 1, &rms, vDSP_Length(chunkSize))
            if rms > peakRMS { peakRMS = rms }

            // 2. Gentle speech-sweet-spot AGC (lifts quiet/distant wearable speech up to 16x)
            let desiredGain: Float
            if rms >= minSignalRMSForBoost {
                desiredGain = min(max(targetRMS / rms, 1.0), maxAGCGain)
            } else {
                desiredGain = 1.0
            }
            // Fast gain reduction on loud bursts (avoid clipping), smooth rise on quiet speech
            let rate: Float = desiredGain < smoothedGain ? 0.35 : 0.12
            smoothedGain = smoothedGain * (1.0 - rate) + desiredGain * rate

            var normSub = [Float](repeating: 0, count: chunkSize)
            var g = smoothedGain
            vDSP_vsmul(sub, 1, &g, &normSub, 1, vDSP_Length(chunkSize))
            var lo: Float = -1.0
            var hi: Float = 1.0
            vDSP_vclip(normSub, 1, &lo, &hi, &normSub, 1, vDSP_Length(chunkSize))

            // 3. Run Silero VAD v6.2.1 streaming inference
            let prob: Float
            if rms < minSignalRMSForBoost * 0.5 {
                prob = 0
            } else if let neuralProb = runSileroStep(samples512: normSub) {
                prob = neuralProb
            } else {
                // Safe conservative fallback only if CoreML bundle is missing
                prob = rms > 0.02 ? 0.5 : 0.0
            }
            if prob > peakProb { peakProb = prob }

            // 4. Sliding-window speech onset / hangover state machine
            recentProbs.append(prob)
            if recentProbs.count > onsetWindowSubframes {
                recentProbs.removeFirst(recentProbs.count - onsetWindowSubframes)
            }

            if !isCurrentlyInSpeech {
                let midHits = recentProbs.reduce(0) { $0 + ($1 >= onsetMidProb ? 1 : 0) }
                let highHits = recentProbs.reduce(0) { $0 + ($1 >= onsetHighProb ? 1 : 0) }
                if midHits >= 6 || highHits >= 4 {
                    isCurrentlyInSpeech = true
                    quietSubframesSinceSpeech = 0
                    onsetTriggered = true
                }
            } else {
                if prob >= sustainProb {
                    quietSubframesSinceSpeech = 0
                } else {
                    quietSubframesSinceSpeech += 1
                    if quietSubframesSinceSpeech >= hangoverSubframes {
                        isCurrentlyInSpeech = false
                    }
                }
            }

            // Periodically reset LSTM state during quiet intervals (~every 30s) to prevent multi-hour drift
            subframesSinceStateReset += 1
            if subframesSinceStateReset >= 937 && !isCurrentlyInSpeech && prob < 0.12 {
                resetLSTMStates()
            }
        }

        return FrameAnalysis(
            rms: peakRMS,
            probability: peakProb,
            speechActive: isCurrentlyInSpeech,
            speechOnsetTriggered: onsetTriggered,
            isNeuralModelLoaded: model != nil
        )
    }

    private func runSileroStep(samples512: [Float]) -> Float? {
        guard let model,
              let audioArr = audioInputArray,
              let hArr = stateH,
              let cArr = stateC else {
            return nil
        }

        // Fill Float16 [1, 1, 576] = 64-sample left context + 512 new samples
        let dst = audioArr.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0..<contextSize {
            dst[i] = Float16(contextBuffer[i])
        }
        for i in 0..<chunkSize {
            dst[contextSize + i] = Float16(samples512[i])
        }
        // Save last 64 samples as left context for the next step
        contextBuffer = Array(samples512[(chunkSize - contextSize)..<chunkSize])

        do {
            let provider = try MLDictionaryFeatureProvider(dictionary: [
                "audio": MLFeatureValue(multiArray: audioArr),
                "h": MLFeatureValue(multiArray: hArr),
                "c": MLFeatureValue(multiArray: cArr),
            ])
            let out = try model.prediction(from: provider)
            if let nextH = out.featureValue(for: "h_out")?.multiArrayValue {
                self.stateH = nextH
            }
            if let nextC = out.featureValue(for: "c_out")?.multiArrayValue {
                self.stateC = nextC
            }
            if let probArr = out.featureValue(for: "probability")?.multiArrayValue {
                let p = Float(probArr.dataPointer.assumingMemoryBound(to: Float16.self)[0])
                return p.isFinite ? min(max(p, 0), 1) : 0
            }
        } catch {
            return nil
        }
        return nil
    }
}
