import AudioToolbox
import AVFoundation
import Foundation

/// Isolated 30fps playhead clock so waveform scrubber tracks smoothly while transport buttons & lists stay at 0 Hz re-render.
final class AudioPlaybackClock: ObservableObject {
    @Published var currentTime: TimeInterval = 0
}

/// Single-source-of-truth non-destructive audio player for Bee ADTS/AAC recordings.
/// Backed by `AVAudioEngine` (`PlayerNode -> TimePitch -> 90Hz HPF & +12.5dB EQ -> Apple PeakLimiter`)
/// so quiet wearable speech plays back loud, crisp, and 100% clip-free without ever modifying `.aac` files on disk.
final class AudioPreviewPlayer: NSObject, ObservableObject {
    private static let keyVoiceBoostEnabled = "bee.player.voiceBoostEnabled"
    private static let boostGainDb: Float = 12.5

    let clock = AudioPlaybackClock()

    @Published private(set) var currentSegment: RecordedSegment?
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var voiceBoostEnabled: Bool
    @Published var errorMessage: String?
    var nextSegmentProvider: ((RecordedSegment) -> RecordedSegment?)?

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var eqNode: AVAudioUnitEQ?
    private var limiterNode: AVAudioUnitEffect?
    private var audioFile: AVAudioFile?
    private var tempSanitizedURL: URL?

    private var fileSampleRate: Double = 16000
    private var totalFrames: AVAudioFramePosition = 0
    private var scheduledStartFrame: AVAudioFramePosition = 0
    private var pausedPositionSec: TimeInterval = 0
    private var needsRescheduleOnPlay: Bool = false
    private var scheduleGeneration: Int = 0

    private var progressTimer: Timer?
    private var isScrubbing: Bool = false
    private var wasPlayingBeforeScrub: Bool = false
    private var isAudioSessionActive: Bool = false

    override init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.keyVoiceBoostEnabled) == nil {
            self.voiceBoostEnabled = true
        } else {
            self.voiceBoostEnabled = defaults.bool(forKey: Self.keyVoiceBoostEnabled)
        }
        super.init()

        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        nc.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stopInternal(clearSegment: true)
    }

    var playingURL: URL? {
        isPlaying ? currentSegment?.url : nil
    }

    func toggleVoiceBoost() {
        setVoiceBoost(!voiceBoostEnabled)
    }

    func setVoiceBoost(_ enabled: Bool) {
        voiceBoostEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keyVoiceBoostEnabled)
        applyVoiceBoostChain()
    }

    func togglePlay(segment: RecordedSegment) {
        if currentSegment?.fileName == segment.fileName, audioFile != nil {
            togglePlayPause()
            return
        }
        loadAndPlay(segment: segment)
    }

    func loadAndPlay(segment: RecordedSegment) {
        stopInternal(clearSegment: false)
        errorMessage = nil

        do {
            try activateAudioSession()
            let file = try openPlayableAudioFile(for: segment.url)
            let sr = max(file.processingFormat.sampleRate, 8000)
            let frames = max(file.length, 1)
            let computedDur = Double(frames) / sr

            try setupEngineGraph(format: file.processingFormat)
            self.audioFile = file
            self.fileSampleRate = sr
            self.totalFrames = frames
            self.currentSegment = segment
            self.duration = computedDur > 0.05 ? computedDur : max(segment.durationSeconds, 0.1)
            self.pausedPositionSec = 0
            self.clock.currentTime = 0

            try scheduleAndStart(fromSeconds: 0)
        } catch {
            stopInternal(clearSegment: true)
            errorMessage = "无法播放 \(segment.formattedTimeOfDay)：\(error.localizedDescription)"
        }
    }

    func togglePlayPause() {
        guard audioFile != nil, let pNode = playerNode, let eng = engine else {
            if let seg = currentSegment { loadAndPlay(segment: seg) }
            return
        }
        if isPlaying {
            let cur = currentPlaybackPositionSeconds()
            stopTimer()
            pNode.pause()
            pausedPositionSec = cur
            clock.currentTime = cur
            isPlaying = false
            deactivateAudioSessionIfNeeded()
        } else {
            do {
                try activateAudioSession()
                if !eng.isRunning {
                    try eng.start()
                    needsRescheduleOnPlay = true
                }
                let maxSeek = effectiveMaxSeekTime()
                var resumeSec = pausedPositionSec
                if resumeSec >= maxSeek - 0.12 {
                    resumeSec = 0
                    needsRescheduleOnPlay = true
                }
                if needsRescheduleOnPlay {
                    try scheduleAndStart(fromSeconds: resumeSec)
                } else {
                    timePitchNode?.rate = playbackRate
                    applyVoiceBoostChain()
                    pNode.play()
                    isPlaying = true
                    startTimer()
                }
            } catch {
                errorMessage = "无法恢复音频播放：\(error.localizedDescription)"
            }
        }
    }

    func skip(by delta: TimeInterval) {
        guard audioFile != nil else { return }
        let base = isPlaying ? currentPlaybackPositionSeconds() : clock.currentTime
        seek(to: base + delta, autoPlay: false)
    }

    func seek(to target: TimeInterval, autoPlay: Bool = false) {
        guard audioFile != nil else { return }
        let clamped = min(max(target, 0), effectiveMaxSeekTime())
        let shouldPlay = autoPlay || isPlaying

        pausedPositionSec = clamped
        clock.currentTime = clamped

        if shouldPlay {
            do {
                try activateAudioSession()
                try scheduleAndStart(fromSeconds: clamped)
            } catch {
                errorMessage = "跳转播放失败：\(error.localizedDescription)"
            }
        } else {
            scheduleGeneration &+= 1
            playerNode?.stop()
            needsRescheduleOnPlay = true
        }
    }

    func setScrubbing(_ scrubbing: Bool) {
        if scrubbing {
            if !isScrubbing {
                wasPlayingBeforeScrub = isPlaying
                isScrubbing = true
                stopTimer()
            }
        } else if isScrubbing {
            let shouldResume = wasPlayingBeforeScrub
            isScrubbing = false
            wasPlayingBeforeScrub = false
            let clamped = min(max(clock.currentTime, 0), effectiveMaxSeekTime())
            pausedPositionSec = clamped
            clock.currentTime = clamped
            if shouldResume {
                try? activateAudioSession()
                try? scheduleAndStart(fromSeconds: clamped)
            } else {
                scheduleGeneration &+= 1
                playerNode?.stop()
                needsRescheduleOnPlay = true
            }
        }
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        timePitchNode?.rate = rate
    }

    func stop() {
        stopInternal(clearSegment: true)
    }

    // MARK: - AVAudioEngine Graph & Non-Destructive Voice Boost Chain

    private func setupEngineGraph(format: AVAudioFormat) throws {
        teardownEngine()

        let eng = AVAudioEngine()
        let pNode = AVAudioPlayerNode()
        let tp = AVAudioUnitTimePitch()
        tp.rate = playbackRate
        tp.pitch = 0

        let eq = AVAudioUnitEQ(numberOfBands: 1)
        if let hpBand = eq.bands.first {
            hpBand.filterType = .highPass
            hpBand.frequency = 90.0
            hpBand.bandwidth = 0.7
            hpBand.bypass = false
        }

        let limDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let lim = AVAudioUnitEffect(audioComponentDescription: limDesc)

        eng.attach(pNode)
        eng.attach(tp)
        eng.attach(eq)
        eng.attach(lim)

        eng.connect(pNode, to: tp, format: format)
        eng.connect(tp, to: eq, format: format)
        eng.connect(eq, to: lim, format: format)
        eng.connect(lim, to: eng.mainMixerNode, format: format)

        self.engine = eng
        self.playerNode = pNode
        self.timePitchNode = tp
        self.eqNode = eq
        self.limiterNode = lim

        applyVoiceBoostChain()
        eng.prepare()
        try eng.start()
    }

    private func applyVoiceBoostChain() {
        let boost = voiceBoostEnabled
        if let eq = eqNode {
            eq.globalGain = boost ? Self.boostGainDb : 0.0
            eq.bypass = !boost
        }
        if let lim = limiterNode {
            lim.bypass = !boost
        }
    }

    private func scheduleAndStart(fromSeconds seconds: TimeInterval) throws {
        guard let file = audioFile, let eng = engine, let pNode = playerNode else { return }
        if !eng.isRunning {
            try eng.start()
        }

        scheduleGeneration &+= 1
        let gen = scheduleGeneration
        pNode.stop()

        let clampedSec = min(max(seconds, 0), effectiveMaxSeekTime())
        let startFrame = min(
            max(AVAudioFramePosition((clampedSec * fileSampleRate).rounded()), 0),
            max(totalFrames - 1, 0)
        )
        let remaining = AVAudioFrameCount(max(totalFrames - startFrame, 1))

        scheduledStartFrame = startFrame
        pausedPositionSec = Double(startFrame) / fileSampleRate
        clock.currentTime = pausedPositionSec
        needsRescheduleOnPlay = false

        timePitchNode?.rate = playbackRate
        applyVoiceBoostChain()

        pNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: remaining,
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.scheduleGeneration == gen, self.isPlaying, !self.isScrubbing else {
                    return
                }
                if let finished = self.currentSegment,
                   let next = self.nextSegmentProvider?(finished) {
                    self.loadAndPlay(segment: next)
                    return
                }
                self.stopTimer()
                self.isPlaying = false
                self.pausedPositionSec = self.duration
                self.clock.currentTime = self.duration
                self.needsRescheduleOnPlay = true
                self.deactivateAudioSessionIfNeeded()
            }
        }

        pNode.play()
        isPlaying = true
        startTimer()
    }

    private func currentPlaybackPositionSeconds() -> TimeInterval {
        guard let pNode = playerNode,
              isPlaying,
              let nodeTime = pNode.lastRenderTime,
              let pTime = pNode.playerTime(forNodeTime: nodeTime) else {
            return pausedPositionSec
        }
        let playedFrames = max(AVAudioFramePosition(0), pTime.sampleTime)
        let posSec = Double(scheduledStartFrame + playedFrames) / max(fileSampleRate, 1)
        return min(max(posSec, 0), duration)
    }

    private func effectiveMaxSeekTime() -> TimeInterval {
        duration > 0.1 ? (duration - 0.05) : max(duration, 0)
    }

    // MARK: - Audio Session & Interruptions

    private func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try session.setActive(true)
        isAudioSessionActive = true
    }

    private func deactivateAudioSessionIfNeeded() {
        guard isAudioSessionActive else { return }
        isAudioSessionActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @objc private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if type == .began {
                let cur = self.currentPlaybackPositionSeconds()
                self.stopTimer()
                self.scheduleGeneration &+= 1
                self.playerNode?.pause()
                self.pausedPositionSec = cur
                self.clock.currentTime = cur
                self.needsRescheduleOnPlay = true
                self.isPlaying = false
                self.isAudioSessionActive = false
            }
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal),
              reason == .oldDeviceUnavailable else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPlaying else { return }
            let cur = self.currentPlaybackPositionSeconds()
            self.stopTimer()
            self.playerNode?.pause()
            self.pausedPositionSec = cur
            self.clock.currentTime = cur
            self.isPlaying = false
            self.deactivateAudioSessionIfNeeded()
        }
    }

    private func teardownEngine() {
        scheduleGeneration &+= 1
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        timePitchNode = nil
        eqNode = nil
        limiterNode = nil
        engine = nil
    }

    private func stopInternal(clearSegment: Bool) {
        stopTimer()
        isScrubbing = false
        wasPlayingBeforeScrub = false
        teardownEngine()
        audioFile = nil
        if let tmp = tempSanitizedURL {
            try? FileManager.default.removeItem(at: tmp)
            tempSanitizedURL = nil
        }
        isPlaying = false
        pausedPositionSec = 0
        needsRescheduleOnPlay = false
        clock.currentTime = 0
        deactivateAudioSessionIfNeeded()
        if clearSegment {
            currentSegment = nil
            duration = 0
        }
    }

    private func startTimer() {
        stopTimer()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, self.isPlaying, !self.isScrubbing else { return }
            let cur = self.currentPlaybackPositionSeconds()
            self.pausedPositionSec = cur
            self.clock.currentTime = cur
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func stopTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    // MARK: - Read-Only ADTS File Loader (With Temp Cache Sanitizer Fallback)

    private func openPlayableAudioFile(for url: URL) throws -> AVAudioFile {
        if let direct = try? AVAudioFile(forReading: url), direct.length > 0 {
            return direct
        }

        let rawData = try Data(contentsOf: url)
        let frames = Self.extractValidAdtsFrames(from: rawData)
        guard !frames.isEmpty else {
            throw NSError(
                domain: "BeeAudioPlayer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "文件为空或不包含有效音频帧"]
            )
        }

        var lastError: Error?
        let maxDrop = min(frames.count - 1, 5)
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("bee_preview_clean.aac")
        for drop in 0...maxDrop {
            var cleaned = Data()
            cleaned.reserveCapacity(rawData.count)
            for f in frames[drop...] {
                cleaned.append(f)
            }
            do {
                try cleaned.write(to: tmpURL, options: .atomic)
                let candidate = try AVAudioFile(forReading: tmpURL)
                if candidate.length > 0 {
                    tempSanitizedURL = tmpURL
                    return candidate
                }
            } catch {
                lastError = error
            }
        }

        throw lastError ?? NSError(
            domain: "BeeAudioPlayer",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: "音频格式解析失败"]
        )
    }

    private static func extractValidAdtsFrames(from data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let n = bytes.count
        var frames: [Data] = []
        var i = 0
        while i + 7 <= n {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xF6) == 0xF0 {
                let profile = (bytes[i + 2] >> 6) & 0x03
                let srIdx = (bytes[i + 2] >> 2) & 0x0F
                let ch = ((bytes[i + 2] & 0x01) << 2) | ((bytes[i + 3] >> 6) & 0x03)
                let flen = (Int(bytes[i + 3] & 0x03) << 11)
                    | (Int(bytes[i + 4]) << 3)
                    | (Int(bytes[i + 5] >> 5) & 0x07)
                if profile == 1 && srIdx < 13 && ch >= 1 && ch <= 2 && flen >= 7 && flen <= 2048 && i + flen <= n {
                    frames.append(Data(bytes[i..<(i + flen)]))
                    i += flen
                    continue
                }
            }
            i += 1
        }
        return frames
    }
}
