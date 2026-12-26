import CommonCrypto
import Foundation

enum BeeCryptoError: Error, LocalizedError {
    case invalidKeyLength
    case invalidNonceLength
    case packetTooShort
    case commonCryptoFailed(CCCryptorStatus)

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "AES-128 密钥长度不是 16 字节"
        case .invalidNonceLength: return "Session Nonce 长度不是 12 字节"
        case .packetTooShort: return "音频蓝牙包长度不足 4 字节"
        case .commonCryptoFailed(let st): return "AES-128-CTR 解密失败 (status=\(st))"
        }
    }
}

enum BeeAudioDecryptor {
    static func decryptPacket(key: Data, sessionNonce: Data, packet: Data) throws -> Data {
        guard key.count == 16 else { throw BeeCryptoError.invalidKeyLength }
        guard sessionNonce.count == 12 else { throw BeeCryptoError.invalidNonceLength }
        guard packet.count >= 4 else { throw BeeCryptoError.packetTooShort }

        var iv = Data(capacity: 16)
        iv.append(sessionNonce)
        iv.append(packet.prefix(4))

        let ciphertext = packet.dropFirst(4)
        if ciphertext.isEmpty { return Data() }

        var cryptorRef: CCCryptorRef?
        let createStatus: CCCryptorStatus = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivBuf.baseAddress,
                    keyBuf.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptorRef
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptor = cryptorRef else {
            throw BeeCryptoError.commonCryptoFailed(createStatus)
        }
        defer { CCCryptorRelease(cryptor) }

        var output = Data(count: ciphertext.count)
        var dataOutMoved = 0
        let updateStatus: CCCryptorStatus = ciphertext.withUnsafeBytes { inBuf in
            output.withUnsafeMutableBytes { outBuf in
                CCCryptorUpdate(
                    cryptor,
                    inBuf.baseAddress,
                    ciphertext.count,
                    outBuf.baseAddress,
                    outBuf.count,
                    &dataOutMoved
                )
            }
        }
        guard updateStatus == kCCSuccess else {
            throw BeeCryptoError.commonCryptoFailed(updateStatus)
        }
        output.count = dataOutMoved
        return output
    }
}

struct AdtsFrame {
    let data: Data

    static let sampleRates = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
        16000, 12000, 11025, 8000, 7350, 0, 0, 0,
    ]

    var sampleRateIndex: Int {
        guard data.count > 2 else { return 8 }
        return Int((data[data.startIndex + 2] >> 2) & 0x0F)
    }

    var sampleRate: Int {
        let idx = sampleRateIndex
        return (0..<Self.sampleRates.count).contains(idx) ? Self.sampleRates[idx] : 16000
    }
}

enum AdtsDurationCalculator {
    private static let lock = NSLock()
    private static var cache: [String: TimeInterval] = [:]

    /// Fast exact ADTS duration parser (scans 7-byte frame headers; <1ms for a 5-min clip).
    static func duration(for url: URL, fileSize: Int64) -> TimeInterval {
        let cacheKey = "\(url.path)|\(fileSize)"
        lock.lock()
        if let cached = cache[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 7 else {
            return 0
        }

        // Zero-copy scan directly over mmap'd bytes (avoids duplicating whole file into `[UInt8]`)
        var frames = 0
        var detectedSR = 16000
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = rawBuf.count
            var i = 0
            while i + 7 <= n {
                if base[i] == 0xFF && (base[i + 1] & 0xF0) == 0xF0 {
                    let frameLen = (Int(base[i + 3] & 0x03) << 11)
                        | (Int(base[i + 4]) << 3)
                        | (Int(base[i + 5] >> 5) & 0x07)
                    if frameLen >= 7 && i + frameLen <= n {
                        if frames == 0 {
                            let srIdx = Int((base[i + 2] >> 2) & 0x0F)
                            if srIdx < AdtsFrame.sampleRates.count && AdtsFrame.sampleRates[srIdx] > 0 {
                                detectedSR = AdtsFrame.sampleRates[srIdx]
                            }
                        }
                        frames += 1
                        i += frameLen
                        continue
                    }
                }
                i += 1
            }
        }

        let secs = Double(frames * 1024) / Double(max(detectedSR, 1))
        let actualKey = "\(url.path)|\(data.count)"
        lock.lock()
        cache[actualKey] = secs
        lock.unlock()
        return secs
    }

    static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

/// Exact port of Python `AdtsReassembler` / Android `AudioMessageDecoder`.
/// Uses `[UInt8]` (guaranteed 0-based indexing after `removeFirst`) instead of `Data` slices.
final class AdtsReassembler {
    private var buffer: [UInt8] = []
    private var warmupRemaining: Int

    init(warmupFrames: Int = 3) {
        self.warmupRemaining = warmupFrames
    }

    func reset(warmupFrames: Int = 3) {
        buffer.removeAll(keepingCapacity: true)
        warmupRemaining = warmupFrames
    }

    func feed(_ decrypted: Data) -> [AdtsFrame] {
        buffer.append(contentsOf: decrypted)
        var frames: [AdtsFrame] = []
        while let frame = tryExtractOne() {
            if warmupRemaining > 0 {
                warmupRemaining -= 1
                continue
            }
            frames.append(frame)
        }
        return frames
    }

    private func tryExtractOne() -> AdtsFrame? {
        let n = buffer.count
        var i = 0
        var found = false
        while i + 7 <= n {
            if buffer[i] == 0xFF && (buffer[i + 1] & 0xF6) == 0xF0 {
                let profile = (buffer[i + 2] >> 6) & 0x03
                let srIdx = (buffer[i + 2] >> 2) & 0x0F
                let ch = ((buffer[i + 2] & 0x01) << 2) | ((buffer[i + 3] >> 6) & 0x03)
                let flen = (Int(buffer[i + 3] & 0x03) << 11)
                    | (Int(buffer[i + 4]) << 3)
                    | (Int(buffer[i + 5] >> 5) & 0x07)
                if profile == 1 && srIdx < 13 && ch >= 1 && ch <= 2 && flen >= 7 && flen <= 2048 {
                    found = true
                    break
                }
            }
            i += 1
        }
        if !found {
            // Keep up to the last 6 bytes in case a valid 7-byte header spans across BLE packets.
            if n > 6 {
                buffer.removeFirst(n - 6)
            }
            return nil
        }

        if i > 0 {
            buffer.removeFirst(i)
        }

        guard buffer.count >= 7 else { return nil }

        let protectionAbsent = (buffer[1] & 0x01) != 0
        let headerLen = protectionAbsent ? 7 : 9
        guard buffer.count >= headerLen else { return nil }

        let frameLength = (Int(buffer[3] & 0x03) << 11)
            | (Int(buffer[4]) << 3)
            | (Int(buffer[5] >> 5) & 0x07)

        if frameLength < headerLen || frameLength > 2048 {
            buffer.removeFirst(1)
            return nil
        }
        if buffer.count < frameLength {
            return nil
        }

        let frameBytes = Data(buffer[0..<frameLength])
        buffer.removeFirst(frameLength)
        return AdtsFrame(data: frameBytes)
    }
}

struct RecordedSegment: Identifiable, Hashable {
    var id: String { fileName }
    let url: URL
    let fileName: String
    let dateFolder: String
    let createdAt: Date
    let fileSizeBytes: Int64
    let durationSeconds: TimeInterval

    var isVoiceMemo: Bool {
        fileName.contains("_memo.")
    }

    var displayTitle: String {
        isVoiceMemo ? "语音备忘" : "录音片段"
    }

    var formattedTimeOfDay: String {
        Self.displayTimeFmt.string(from: createdAt)
    }

    var formattedFullDateTime: String {
        Self.fullDateTimeFmt.string(from: createdAt)
    }

    var formattedDuration: String {
        AdtsDurationCalculator.formatTime(durationSeconds)
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    static let displayTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let fullDateTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func parseTimestamp(fromFileName name: String) -> Date? {
        // Matches bee_YYYYMMDD_HHmmss...
        guard name.hasPrefix("bee_"), name.count >= 19 else { return nil }
        let start = name.index(name.startIndex, offsetBy: 4)
        let end = name.index(start, offsetBy: 15)
        let stamp = String(name[start..<end])
        return fileStampFmt.date(from: stamp)
    }

    private static let fileStampFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()
}

struct TrashedSegment: Identifiable, Hashable {
    let id: URL
    let url: URL
    let fileName: String
    let dateFolder: String
    let createdAt: Date
    let deletedAt: Date
    let fileSizeBytes: Int64
    let durationSeconds: TimeInterval

    var isVoiceMemo: Bool {
        fileName.contains("_memo.")
    }

    var formattedTimeOfDay: String {
        RecordedSegment.displayTimeFmt.string(from: createdAt)
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var formattedDuration: String {
        AdtsDurationCalculator.formatTime(durationSeconds)
    }

    var daysRemaining: Int {
        let elapsedDays = Int(Date().timeIntervalSince(deletedAt) / 86_400.0)
        return max(0, RecordingSegmentWriter.trashRetentionDays - elapsedDays)
    }
}

enum SegmentSealReason: String {
    case speechSilence = "人声静音切段"
    case streamSilence = "断流自动封段"
    case maxDuration = "满10分钟切段"
}

struct SegmentAppendResult {
    var sealedURL: URL?
    var sealedReason: SegmentSealReason?
    var discardedURL: URL?
    var openedURL: URL?
    var writtenFrames: Int = 0
    var writtenBytes: Int64 = 0
}

/// Manages segmented ADTS/AAC files inside `Documents/Recordings/YYYY-MM-DD/`
/// with periodic fsync (every 15s), silence-triggered auto-sealing, pre-buffering
/// (>= 8 frames / 0.51s before touching disk), and voice memos.
final class RecordingSegmentWriter {
    static let maxSegmentDurationSeconds: TimeInterval = 600 // 10 minutes max per segment
    static let periodicFlushIntervalSeconds: TimeInterval = 15 // fsync every 15s to prevent tail loss
    static let trashRetentionDays: Int = 30
    static let minRegularFrames: Int = 40 // 40 * 1024 / 16000 = 2.56s (filters 00:00 / 00:01 / 00:02)
    static let minRegularDurationSeconds: TimeInterval = 2.5
    static let minMemoFrames: Int = 8 // 8 * 1024 / 16000 = 0.512s (keeps >= 00:01 voice memos, blocks 00:00)
    static let minMemoDurationSeconds: TimeInterval = 0.5
    static let ghostCleanupMinAgeSeconds: TimeInterval = 10.0
    static let speechPreRollMaxFrames: Int = 32 // ~2.05s of lossless ADTS pre-roll before speech onset
    static let speechTailKeepFrames: Int = 24 // ~1.54s of natural trailing tail kept after last speech

    static func minValidFrames(isVoiceMemo: Bool) -> Int {
        isVoiceMemo ? minMemoFrames : minRegularFrames
    }

    static func minValidDurationSeconds(forFileName fileName: String) -> TimeInterval {
        fileName.contains("_memo.") ? minMemoDurationSeconds : minRegularDurationSeconds
    }

    static func isValidSegment(fileName: String, fileSizeBytes: Int64, durationSeconds: TimeInterval) -> Bool {
        fileSizeBytes > 0 && durationSeconds >= minValidDurationSeconds(forFileName: fileName)
    }

    private struct BufferedFrame {
        let frame: AdtsFrame
        let timestamp: Date
    }

    let recordingsRoot: URL
    let trashRoot: URL
    private var currentURL: URL?
    private var fileHandle: FileHandle?
    private var segmentOpenedAt: Date?
    private var lastFrameAt: Date?
    private var lastSyncAt: Date?
    private var isCurrentVoiceMemo: Bool = false
    private var diskFramesWritten: Int = 0
    private var diskBytesWritten: Int64 = 0
    private(set) var lastClosedKeptFraction: Double = 1.0

    // Speech-gated silence tracking & clean frame-boundary tail trimming
    private var lastSpeechAt: Date?
    private var tailKeepByteOffset: Int64 = 0
    private var tailKeepFrameCount: Int = 0
    private var trailingFramesSinceSpeech: Int = 0
    private var minProtectedByteOffset: Int64 = 0
    private var preRollFrames: [BufferedFrame] = []
    private var continueAfterMaxDurationRollover: Bool = false

    // In-memory pre-buffer for non-gated mode & voice memos: never create a file on disk until
    // >= minValidFrames arrive, so sudden kills or mute glitches never leave 00:00 files.
    private var pendingFrames: [AdtsFrame] = []
    private var pendingBytes: Int64 = 0
    private var pendingStartedAt: Date?
    private var pendingLastFrameAt: Date?
    private var isPendingVoiceMemo: Bool = false

    init(baseDirectory: URL? = nil) {
        let rawBase = baseDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let base = rawBase.resolvingSymlinksInPath().standardizedFileURL
        self.recordingsRoot = base.appendingPathComponent("Recordings", isDirectory: true)
        self.trashRoot = base.appendingPathComponent("Trash", isDirectory: true)
        try? FileManager.default.createDirectory(at: recordingsRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: trashRoot, withIntermediateDirectories: true)
    }

    var hasOpenSegment: Bool {
        fileHandle != nil && currentURL != nil
    }

    var hasActiveCapture: Bool {
        hasOpenSegment || !pendingFrames.isEmpty || isPendingVoiceMemo
    }

    var currentSegmentFrames: Int {
        diskFramesWritten + pendingFrames.count
    }

    var currentSegmentBytes: Int64 {
        diskBytesWritten + pendingBytes
    }

    var activeURL: URL? {
        currentURL
    }

    var activeFileName: String? {
        currentURL?.lastPathComponent
    }

    /// Seconds elapsed since the last detected human speech while an active regular segment is open.
    func secondsSinceLastSpeech(now: Date = Date()) -> TimeInterval? {
        guard hasOpenSegment, !isCurrentVoiceMemo, let last = lastSpeechAt else { return nil }
        return max(0, now.timeIntervalSince(last))
    }

    /// Prevents trailing-silence trimming from ever cutting before a manually marked bookmark.
    func protectCurrentOffsetForBookmark() {
        guard hasOpenSegment else { return }
        minProtectedByteOffset = max(minProtectedByteOffset, diskBytesWritten)
    }

    /// Keeps silence tracking coherent when the user toggles the silence cutoff setting live.
    func onSilenceThresholdChanged(newThreshold: TimeInterval, now: Date = Date()) {
        if newThreshold > 0 {
            if hasOpenSegment && !isCurrentVoiceMemo {
                lastSpeechAt = now
                tailKeepByteOffset = diskBytesWritten
                tailKeepFrameCount = diskFramesWritten
                trailingFramesSinceSpeech = 0
            }
            if !isPendingVoiceMemo {
                clearPendingBuffer()
            }
        } else {
            preRollFrames.removeAll(keepingCapacity: true)
            continueAfterMaxDurationRollover = false
        }
    }

    func clearPreRollBuffer() {
        preRollFrames.removeAll(keepingCapacity: true)
        continueAfterMaxDurationRollover = false
    }

    private func clearPendingBuffer() {
        pendingFrames.removeAll(keepingCapacity: true)
        pendingBytes = 0
        pendingStartedAt = nil
        pendingLastFrameAt = nil
        isPendingVoiceMemo = false
    }

    /// Seals any ongoing regular segment and arms a pre-buffered `_memo.aac` capture for hold-to-talk.
    @discardableResult
    func beginVoiceMemo(at now: Date = Date()) -> (sealedPrevious: URL?, discardedPrevious: URL?) {
        let prevURL = currentURL
        let sealedPrev = closeCurrentSegment()
        let discardedPrev = (sealedPrev == nil) ? prevURL : nil

        clearPendingBuffer()
        clearPreRollBuffer()
        isPendingVoiceMemo = true
        pendingStartedAt = now
        pendingLastFrameAt = now
        return (sealedPrev, discardedPrev)
    }

    /// Finishes and seals the active voice memo segment (or silently drops it if still < 0.51s).
    @discardableResult
    func finishVoiceMemo() -> (sealedURL: URL?, discardedURL: URL?) {
        if isPendingVoiceMemo && fileHandle == nil {
            clearPendingBuffer()
            return (nil, nil)
        }
        guard isCurrentVoiceMemo else { return (nil, nil) }
        let prevURL = currentURL
        let sealed = closeCurrentSegment()
        return (sealed, sealed == nil ? prevURL : nil)
    }

    @discardableResult
    func append(
        frame: AdtsFrame,
        silenceThreshold: TimeInterval,
        speechDetected: Bool = true,
        speechOnset: Bool = false,
        allowCreateNew: Bool = true,
        now: Date = Date()
    ) -> SegmentAppendResult {
        var result = SegmentAppendResult()
        let useVoiceGate = (silenceThreshold > 0) && !isCurrentVoiceMemo && !isPendingVoiceMemo

        // 1. If a disk file is already open, check rotation & silence-seal rules first.
        if fileHandle != nil && !isCurrentVoiceMemo && allowCreateNew {
            let hitMaxDuration = segmentOpenedAt.map { now.timeIntervalSince($0) >= Self.maxSegmentDurationSeconds } ?? false
            let hitStreamSilence = silenceThreshold > 0 && (lastFrameAt.map { now.timeIntervalSince($0) >= silenceThreshold } ?? false)
            let hitSpeechSilence = useVoiceGate && !speechDetected
                && (lastSpeechAt.map { now.timeIntervalSince($0) >= silenceThreshold } ?? false)

            if hitSpeechSilence || hitStreamSilence || hitMaxDuration {
                let prevURL = currentURL
                let reason: SegmentSealReason
                let trimTail: Bool
                let shouldRolloverImmediately: Bool

                if hitSpeechSilence {
                    reason = .speechSilence
                    trimTail = true
                    shouldRolloverImmediately = false
                } else if hitStreamSilence {
                    reason = .streamSilence
                    trimTail = false
                    shouldRolloverImmediately = false
                } else {
                    reason = .maxDuration
                    trimTail = false
                    // When rotating mid-conversation at 5 min, stay open continuously if speech was recent
                    shouldRolloverImmediately = !useVoiceGate || speechDetected || (lastSpeechAt.map { now.timeIntervalSince($0) < silenceThreshold } ?? false)
                }

                if let sealed = closeCurrentSegment(trimTrailingSilence: trimTail) {
                    result.sealedURL = sealed
                    result.sealedReason = reason
                } else if let prevURL {
                    result.discardedURL = prevURL
                }
                continueAfterMaxDurationRollover = shouldRolloverImmediately && useVoiceGate
            }
        }

        // 2. Append directly to an already-open disk segment.
        if let handle = fileHandle {
            do {
                try handle.write(contentsOf: frame.data)
                diskFramesWritten += 1
                diskBytesWritten += Int64(frame.data.count)
                lastFrameAt = now
                result.writtenFrames += 1
                result.writtenBytes += Int64(frame.data.count)

                if !isCurrentVoiceMemo {
                    if speechDetected {
                        lastSpeechAt = now
                        tailKeepByteOffset = diskBytesWritten
                        tailKeepFrameCount = diskFramesWritten
                        trailingFramesSinceSpeech = 0
                    } else {
                        trailingFramesSinceSpeech += 1
                        if trailingFramesSinceSpeech <= Self.speechTailKeepFrames {
                            tailKeepByteOffset = diskBytesWritten
                            tailKeepFrameCount = diskFramesWritten
                        }
                    }
                }

                if lastSyncAt == nil || now.timeIntervalSince(lastSyncAt!) >= Self.periodicFlushIntervalSeconds {
                    try? handle.synchronize()
                    lastSyncAt = now
                }
            } catch {
                let prevURL = currentURL
                if let sealed = closeCurrentSegment() {
                    result.sealedURL = sealed
                } else if let prevURL {
                    result.discardedURL = prevURL
                }
            }
            return result
        }

        // 3. No disk file open yet.
        guard allowCreateNew || isPendingVoiceMemo else { return result }

        // 3a. Voice-gated standby mode (silenceThreshold > 0 and regular recording):
        // Keep only a ~2s lossless ADTS pre-roll ring in RAM; never touch disk until real human speech begins.
        if useVoiceGate {
            preRollFrames.append(BufferedFrame(frame: frame, timestamp: now))
            if preRollFrames.count > Self.speechPreRollMaxFrames {
                preRollFrames.removeFirst(preRollFrames.count - Self.speechPreRollMaxFrames)
            }

            let shouldWake = speechOnset || continueAfterMaxDurationRollover
            guard shouldWake else {
                return result
            }
            continueAfterMaxDurationRollover = false

            let startAt = preRollFrames.first?.timestamp ?? now
            let framesToFlush = preRollFrames
            preRollFrames.removeAll(keepingCapacity: true)

            openNewSegment(at: startAt, suffix: "")
            guard let handle = fileHandle else { return result }

            var batch = Data()
            var bytesToFlush: Int64 = 0
            for item in framesToFlush {
                bytesToFlush += Int64(item.frame.data.count)
            }
            batch.reserveCapacity(Int(bytesToFlush))
            for item in framesToFlush {
                batch.append(item.frame.data)
            }
            do {
                try handle.write(contentsOf: batch)
                try? handle.synchronize()
                diskFramesWritten = framesToFlush.count
                diskBytesWritten = bytesToFlush
                lastFrameAt = now
                lastSyncAt = now
                lastSpeechAt = now
                tailKeepByteOffset = bytesToFlush
                tailKeepFrameCount = framesToFlush.count
                trailingFramesSinceSpeech = 0
                minProtectedByteOffset = 0
                result.openedURL = currentURL
                result.writtenFrames += framesToFlush.count
                result.writtenBytes += bytesToFlush
            } catch {
                let prevURL = currentURL
                _ = closeCurrentSegment()
                if let prevURL {
                    result.discardedURL = prevURL
                }
            }
            return result
        }

        // 3b. Continuous mode (`silenceThreshold == 0`) or Voice Memo: pre-buffer until >= minValidFrames.
        if pendingStartedAt == nil {
            pendingStartedAt = now
        }
        pendingFrames.append(frame)
        pendingBytes += Int64(frame.data.count)
        pendingLastFrameAt = now

        let requiredFrames = Self.minValidFrames(isVoiceMemo: isPendingVoiceMemo)
        guard pendingFrames.count >= requiredFrames else {
            return result
        }

        let startAt = pendingStartedAt ?? now
        let suffix = isPendingVoiceMemo ? "_memo" : ""
        let framesToFlush = pendingFrames
        let bytesToFlush = pendingBytes
        clearPendingBuffer()

        openNewSegment(at: startAt, suffix: suffix)
        guard let handle = fileHandle else { return result }

        var batch = Data()
        batch.reserveCapacity(Int(bytesToFlush))
        for f in framesToFlush {
            batch.append(f.data)
        }
        do {
            try handle.write(contentsOf: batch)
            try? handle.synchronize()
            diskFramesWritten = framesToFlush.count
            diskBytesWritten = bytesToFlush
            lastFrameAt = now
            lastSyncAt = now
            lastSpeechAt = now
            tailKeepByteOffset = bytesToFlush
            tailKeepFrameCount = framesToFlush.count
            trailingFramesSinceSpeech = 0
            minProtectedByteOffset = 0
            result.openedURL = currentURL
            result.writtenFrames += framesToFlush.count
            result.writtenBytes += bytesToFlush
        } catch {
            let prevURL = currentURL
            _ = closeCurrentSegment()
            if let prevURL {
                result.discardedURL = prevURL
            }
        }
        return result
    }

    func tickMaintenance(silenceThreshold: TimeInterval, now: Date = Date()) -> (sealedURL: URL?, reason: SegmentSealReason?, discardedURL: URL?) {
        guard let handle = fileHandle else {
            // Silently drop stale pre-buffered frames after stream silence timeout
            if !isPendingVoiceMemo && !pendingFrames.isEmpty,
               silenceThreshold > 0,
               let lastPending = pendingLastFrameAt,
               now.timeIntervalSince(lastPending) >= silenceThreshold {
                clearPendingBuffer()
            }
            if !preRollFrames.isEmpty,
               let newest = preRollFrames.last?.timestamp,
               now.timeIntervalSince(newest) >= 5.0 {
                clearPreRollBuffer()
            }
            return (nil, nil, nil)
        }

        if !isCurrentVoiceMemo {
            let hitSpeechSilence = silenceThreshold > 0 && (lastSpeechAt.map { now.timeIntervalSince($0) >= silenceThreshold } ?? false)
            let hitStreamSilence = silenceThreshold > 0 && (lastFrameAt.map { now.timeIntervalSince($0) >= silenceThreshold } ?? false)
            let hitMaxDuration = segmentOpenedAt.map { now.timeIntervalSince($0) >= Self.maxSegmentDurationSeconds } ?? false
            if hitSpeechSilence || hitStreamSilence || hitMaxDuration {
                let prevURL = currentURL
                let reason: SegmentSealReason
                let trimTail: Bool
                if hitSpeechSilence {
                    reason = .speechSilence
                    trimTail = true
                } else if hitStreamSilence {
                    reason = .streamSilence
                    trimTail = false
                } else {
                    reason = .maxDuration
                    trimTail = false
                }
                let sealed = closeCurrentSegment(trimTrailingSilence: trimTail)
                return (sealed, sealed != nil ? reason : nil, sealed == nil ? prevURL : nil)
            }
        }
        if let lastSync = lastSyncAt, now.timeIntervalSince(lastSync) >= Self.periodicFlushIntervalSeconds {
            try? handle.synchronize()
            lastSyncAt = now
        }
        return (nil, nil, nil)
    }

    @discardableResult
    func closeCurrentSegment(trimTrailingSilence: Bool = false) -> URL? {
        clearPendingBuffer()
        let finishedURL = currentURL
        let originalFrames = diskFramesWritten
        var bytesWritten = diskBytesWritten
        var framesWritten = diskFramesWritten
        let wasVoiceMemo = isCurrentVoiceMemo

        if let handle = fileHandle {
            if trimTrailingSilence && !wasVoiceMemo && tailKeepByteOffset > 0 && tailKeepByteOffset < bytesWritten {
                let targetOffset = max(tailKeepByteOffset, minProtectedByteOffset)
                if targetOffset > 0 && targetOffset < bytesWritten && tailKeepFrameCount >= Self.minRegularFrames {
                    try? handle.truncate(atOffset: UInt64(targetOffset))
                    bytesWritten = targetOffset
                    if targetOffset == tailKeepByteOffset {
                        framesWritten = tailKeepFrameCount
                    }
                }
            }
            try? handle.synchronize()
            try? handle.close()
        }
        lastClosedKeptFraction = originalFrames > 0
            ? min(max(Double(framesWritten) / Double(originalFrames), 0.05), 1.0)
            : 1.0
        fileHandle = nil
        currentURL = nil
        segmentOpenedAt = nil
        lastFrameAt = nil
        lastSyncAt = nil
        lastSpeechAt = nil
        tailKeepByteOffset = 0
        tailKeepFrameCount = 0
        trailingFramesSinceSpeech = 0
        minProtectedByteOffset = 0
        isCurrentVoiceMemo = false
        diskFramesWritten = 0
        diskBytesWritten = 0

        let requiredFrames = Self.minValidFrames(isVoiceMemo: wasVoiceMemo)
        if (bytesWritten == 0 || framesWritten < requiredFrames), let url = finishedURL {
            try? FileManager.default.removeItem(at: url)
            return nil
        }

        return finishedURL
    }

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let fileFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    private func openNewSegment(at date: Date, suffix: String) {
        let dayDir = recordingsRoot.appendingPathComponent(Self.dayFmt.string(from: date), isDirectory: true)
        try? FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let baseName = "bee_\(Self.fileFmt.string(from: date))\(suffix)"
        var fileURL = dayDir.appendingPathComponent(baseName).appendingPathExtension("aac")
        var counter = 1
        while FileManager.default.fileExists(atPath: fileURL.path) {
            fileURL = dayDir.appendingPathComponent("\(baseName)_\(counter)").appendingPathExtension("aac")
            counter += 1
        }

        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            self.fileHandle = handle
            self.currentURL = fileURL
            self.segmentOpenedAt = date
            self.lastFrameAt = date
            self.lastSyncAt = date
            self.isCurrentVoiceMemo = (suffix == "_memo")
            self.diskFramesWritten = 0
            self.diskBytesWritten = 0
        }
    }

    /// Fast check across only the 1–2 date folders spanned by `meeting` to verify whether
    /// at least one valid audio slice overlaps the meeting window.
    static func hasAnyOverlappingSegment(
        for meeting: BeeMeeting,
        recordingsRoot: URL,
        activeFileName: String?
    ) -> Bool {
        var dayKeys = Set<String>()
        dayKeys.insert(Self.dayFmt.string(from: meeting.startDate))
        dayKeys.insert(Self.dayFmt.string(from: meeting.endDate))
        for seg in meeting.effectiveSegments {
            dayKeys.insert(Self.dayFmt.string(from: Date(timeIntervalSince1970: Double(seg.startEpochMs) / 1000.0)))
            dayKeys.insert(Self.dayFmt.string(from: Date(timeIntervalSince1970: Double(seg.endEpochMs) / 1000.0)))
        }

        for dayKey in dayKeys {
            let dir = recordingsRoot.appendingPathComponent(dayKey, isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.pathExtension.lowercased() == "aac" {
                guard let seg = Self.buildSegment(at: file) else { continue }
                let isActive = (seg.fileName == activeFileName)
                if !isActive && !Self.isValidSegment(fileName: seg.fileName, fileSizeBytes: seg.fileSizeBytes, durationSeconds: seg.durationSeconds) {
                    continue
                }
                if meeting.overlaps(segment: seg) {
                    return true
                }
            }
        }
        return false
    }

    /// Scans all recordings on disk with NO hard count cap (called off `bleQueue` on a utility queue).
    /// Also auto-purges legacy/crash-orphaned sub-0.5s ghost segments that were never closed cleanly.
    static func scanSegmentsOnDisk(
        recordingsRoot: URL,
        activeFileName: String?,
        now: Date = Date()
    ) -> [RecordedSegment] {
        guard let dayDirs = try? FileManager.default.contentsOfDirectory(
            at: recordingsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var results: [RecordedSegment] = []
        for dir in dayDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files where file.pathExtension.lowercased() == "aac" {
                let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let modDate = (attrs?[.modificationDate] as? Date)
                    ?? (attrs?[.creationDate] as? Date)
                    ?? Date.distantPast
                let isActive = (file.lastPathComponent == activeFileName)
                let dur = size > 0 ? AdtsDurationCalculator.duration(for: file, fileSize: size) : 0

                if !isActive && !Self.isValidSegment(fileName: file.lastPathComponent, fileSizeBytes: size, durationSeconds: dur) {
                    if now.timeIntervalSince(modDate) >= Self.ghostCleanupMinAgeSeconds {
                        try? FileManager.default.removeItem(at: file)
                    }
                    continue
                }

                let canonicalFile = file.resolvingSymlinksInPath().standardizedFileURL
                let created = RecordedSegment.parseTimestamp(fromFileName: canonicalFile.lastPathComponent)
                    ?? (attrs?[.creationDate] as? Date)
                    ?? modDate
                results.append(RecordedSegment(
                    url: canonicalFile,
                    fileName: canonicalFile.lastPathComponent,
                    dateFolder: dir.lastPathComponent,
                    createdAt: created,
                    fileSizeBytes: size,
                    durationSeconds: dur
                ))
            }
        }
        return results.sorted { $0.createdAt > $1.createdAt }
    }

    /// Builds a single `RecordedSegment` metadata entry for incremental catalog updates.
    /// Uses `FileManager.attributesOfItem` (direct `stat()`) instead of `URL.resourceValues`
    /// because Foundation caches `.fileSizeKey` per `URL` instance and returns stale sizes/durations
    /// when the same `URL` is queried again after appending audio frames.
    static func buildSegment(at url: URL) -> RecordedSegment? {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical.path) else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let created = RecordedSegment.parseTimestamp(fromFileName: canonical.lastPathComponent)
            ?? (attrs[.creationDate] as? Date)
            ?? (attrs[.modificationDate] as? Date)
            ?? Date()
        let dur = size > 0 ? AdtsDurationCalculator.duration(for: canonical, fileSize: size) : 0
        return RecordedSegment(
            url: canonical,
            fileName: canonical.lastPathComponent,
            dateFolder: canonical.deletingLastPathComponent().lastPathComponent,
            createdAt: created,
            fileSizeBytes: size,
            durationSeconds: dur
        )
    }

    /// Moves a recording into `Documents/Trash/<dateFolder>/` (30-day retention) instead of hard-deleting.
    @discardableResult
    func moveToTrash(_ segment: RecordedSegment, now: Date = Date()) -> URL? {
        if segment.fileName == currentURL?.lastPathComponent {
            closeCurrentSegment()
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: segment.url.path) else { return nil }
        let dayTrashDir = trashRoot.appendingPathComponent(segment.dateFolder, isDirectory: true)
        try? fm.createDirectory(at: dayTrashDir, withIntermediateDirectories: true)

        var dest = dayTrashDir.appendingPathComponent(segment.fileName)
        if fm.fileExists(atPath: dest.path) {
            let base = dest.deletingPathExtension().lastPathComponent
            let ext = dest.pathExtension
            var idx = 1
            while fm.fileExists(atPath: dest.path) {
                dest = dayTrashDir.appendingPathComponent("\(base)_del\(idx)").appendingPathExtension(ext)
                idx += 1
            }
        }
        do {
            try fm.moveItem(at: segment.url, to: dest)
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: dest.path)
            return dest
        } catch {
            return nil
        }
    }

    /// Scans `Documents/Trash/`, auto-purging files older than `trashRetentionDays`.
    static func scanTrashedSegmentsOnDisk(trashRoot: URL, now: Date = Date()) -> [TrashedSegment] {
        let fm = FileManager.default
        guard let dayDirs = try? fm.contentsOfDirectory(
            at: trashRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let maxAge = TimeInterval(trashRetentionDays) * 86_400.0
        var results: [TrashedSegment] = []

        for dir in dayDirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            var remainingInDir = 0
            for file in files where file.pathExtension.lowercased() == "aac" {
                let vals = try? file.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .fileSizeKey])
                let deletedAt = vals?.contentModificationDate ?? vals?.creationDate ?? now
                if now.timeIntervalSince(deletedAt) > maxAge {
                    try? fm.removeItem(at: file)
                    continue
                }
                remainingInDir += 1
                let size = Int64(vals?.fileSize ?? 0)
                let created = RecordedSegment.parseTimestamp(fromFileName: file.lastPathComponent)
                    ?? vals?.creationDate
                    ?? deletedAt
                let dur = size > 0 ? AdtsDurationCalculator.duration(for: file, fileSize: size) : 0
                results.append(TrashedSegment(
                    id: file,
                    url: file,
                    fileName: file.lastPathComponent,
                    dateFolder: dir.lastPathComponent,
                    createdAt: created,
                    deletedAt: deletedAt,
                    fileSizeBytes: size,
                    durationSeconds: dur
                ))
            }
            if remainingInDir == 0 {
                try? fm.removeItem(at: dir)
            }
        }
        return results.sorted { $0.deletedAt > $1.deletedAt }
    }

    @discardableResult
    static func restoreTrashedSegment(_ item: TrashedSegment, recordingsRoot: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.url.path) else { return nil }
        let dayDir = recordingsRoot.appendingPathComponent(item.dateFolder, isDirectory: true)
        try? fm.createDirectory(at: dayDir, withIntermediateDirectories: true)

        // Strip any `_delN` collision suffix if present
        let cleanName = item.fileName.replacingOccurrences(
            of: #"_del\d+(?=\.aac$)"#,
            with: "",
            options: .regularExpression
        )
        var dest = dayDir.appendingPathComponent(cleanName)
        if fm.fileExists(atPath: dest.path) {
            let base = dest.deletingPathExtension().lastPathComponent
            var idx = 1
            while fm.fileExists(atPath: dest.path) {
                dest = dayDir.appendingPathComponent("\(base)_\(idx)").appendingPathExtension("aac")
                idx += 1
            }
        }
        do {
            try fm.moveItem(at: item.url, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static func permanentlyDeleteTrashed(_ item: TrashedSegment) {
        try? FileManager.default.removeItem(at: item.url)
    }

    static func emptyTrash(trashRoot: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: trashRoot, includingPropertiesForKeys: nil) else { return }
        for item in items {
            try? fm.removeItem(at: item)
        }
    }
}

// MARK: - Timestamp-Only Highlight Bookmarks (`bookmarks.jsonl`)

struct BeeBookmark: Codable, Identifiable, Hashable {
    let ts: String
    let epochMs: Int64
    let source: String
    let activeFile: String?
    let audioOffsetSeconds: Double?

    var id: Int64 { epochMs }

    enum CodingKeys: String, CodingKey {
        case ts
        case epochMs = "epoch_ms"
        case source
        case activeFile = "active_file"
        case audioOffsetSeconds = "audio_offset_s"
    }

    static func make(source: String, activeFile: String?, audioOffsetSeconds: Double?, now: Date = Date()) -> BeeBookmark {
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        iso.formatOptions = [.withInternetDateTime]
        return BeeBookmark(
            ts: iso.string(from: now),
            epochMs: Int64((now.timeIntervalSince1970 * 1000.0).rounded()),
            source: source,
            activeFile: activeFile,
            audioOffsetSeconds: audioOffsetSeconds.map { ($0 * 100).rounded() / 100 }
        )
    }
}

private struct BookmarkTombstone: Codable {
    let epochMs: Int64
    let deleted: Bool
    let deletedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case epochMs = "epoch_ms"
        case deleted
        case deletedAtMs = "deleted_at_ms"
    }
}

final class BookmarkStore {
    let fileURL: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.fileURL = docs.appendingPathComponent("bookmarks.jsonl")
    }

    @discardableResult
    func append(source: String, activeFile: String?, audioOffsetSeconds: Double?, now: Date = Date()) -> BeeBookmark {
        let bm = BeeBookmark.make(source: source, activeFile: activeFile, audioOffsetSeconds: audioOffsetSeconds, now: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let json = try? encoder.encode(bm), var line = String(data: json, encoding: .utf8) {
            line.append("\n")
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: fileURL.path),
                   let handle = try? FileHandle(forWritingTo: fileURL) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                    try? handle.synchronize()
                    try? handle.close()
                } else {
                    try? data.write(to: fileURL)
                }
            }
        }
        return bm
    }

    private func loadState() -> (active: [BeeBookmark], tombstones: [Int64: Int64]) {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return ([], [:]) }
        let decoder = JSONDecoder()
        var activeByMs: [Int64: BeeBookmark] = [:]
        var tombstones: [Int64: Int64] = [:]
        for line in content.split(separator: "\n") {
            guard let data = line.data(using: .utf8) else { continue }
            if let tomb = try? decoder.decode(BookmarkTombstone.self, from: data), tomb.deleted {
                tombstones[tomb.epochMs] = max(tombstones[tomb.epochMs] ?? 0, tomb.deletedAtMs)
                activeByMs.removeValue(forKey: tomb.epochMs)
                continue
            }
            if let bm = try? decoder.decode(BeeBookmark.self, from: data) {
                if tombstones[bm.epochMs] == nil {
                    activeByMs[bm.epochMs] = bm
                }
            }
        }
        let sorted = activeByMs.values.sorted { $0.epochMs < $1.epochMs }
        return (sorted, tombstones)
    }

    func loadAll() -> [BeeBookmark] {
        loadState().active
    }

    @discardableResult
    func delete(epochMs: Int64) -> BeeBookmark? {
        var (all, tombstones) = loadState()
        guard let idx = all.firstIndex(where: { $0.epochMs == epochMs }) else { return nil }
        let removed = all.remove(at: idx)
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        tombstones[epochMs] = max(nowMs, epochMs)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        lines.reserveCapacity(all.count + tombstones.count)
        for bm in all {
            if let json = try? encoder.encode(bm), let str = String(data: json, encoding: .utf8) {
                lines.append(str)
            }
        }
        for (ms, delAt) in tombstones.sorted(by: { $0.key < $1.key }) {
            let tomb = BookmarkTombstone(epochMs: ms, deleted: true, deletedAtMs: delAt)
            if let json = try? encoder.encode(tomb), let str = String(data: json, encoding: .utf8) {
                lines.append(str)
            }
        }
        let content = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        if let data = content.data(using: .utf8) {
            try? data.write(to: fileURL, options: .atomic)
        }
        return removed
    }

    func todayCount() -> Int {
        let todayPrefix = Self.todayFmt.string(from: Date())
        return loadAll().filter { $0.ts.hasPrefix(todayPrefix) }.count
    }

    private static let todayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

// MARK: - Meeting Interval Markers (`meetings.jsonl`)

struct BeeMeetingSegment: Codable, Hashable {
    let startEpochMs: Int64
    let endEpochMs: Int64

    enum CodingKeys: String, CodingKey {
        case startEpochMs = "start_epoch_ms"
        case endEpochMs = "end_epoch_ms"
    }

    var durationSeconds: TimeInterval {
        max(0, Double(endEpochMs - startEpochMs) / 1000.0)
    }
}

struct ActiveMeetingDraft: Codable, Equatable {
    let startedAtEpochMs: Int64
    var completedSegments: [BeeMeetingSegment]
    var currentSegmentStartEpochMs: Int64?
    let source: String

    var isPaused: Bool {
        currentSegmentStartEpochMs == nil
    }

    var isActivelyRecording: Bool {
        currentSegmentStartEpochMs != nil
    }

    var completedDurationSeconds: TimeInterval {
        completedSegments.reduce(0) { $0 + $1.durationSeconds }
    }

    func elapsedDuration(at now: Date) -> TimeInterval {
        var total = completedDurationSeconds
        if let curStartMs = currentSegmentStartEpochMs {
            let nowMs = now.timeIntervalSince1970 * 1000.0
            total += max(0, (nowMs - Double(curStartMs)) / 1000.0)
        }
        return total
    }
}

struct BeeMeeting: Codable, Identifiable, Hashable {
    let id: String
    let startTs: String
    let startEpochMs: Int64
    let endTs: String
    let endEpochMs: Int64
    let segments: [BeeMeetingSegment]?
    let source: String
    let updatedAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case id
        case startTs = "start_ts"
        case startEpochMs = "start_epoch_ms"
        case endTs = "end_ts"
        case endEpochMs = "end_epoch_ms"
        case segments
        case source
        case updatedAtMs = "updated_at_ms"
    }

    var effectiveUpdatedMs: Int64 {
        updatedAtMs ?? endEpochMs
    }

    func withUpdatedTimestamp(_ ms: Int64) -> BeeMeeting {
        BeeMeeting(
            id: id,
            startTs: startTs,
            startEpochMs: startEpochMs,
            endTs: endTs,
            endEpochMs: endEpochMs,
            segments: segments,
            source: source,
            updatedAtMs: ms
        )
    }

    var effectiveSegments: [BeeMeetingSegment] {
        if let segs = segments, !segs.isEmpty {
            return segs
        }
        return [BeeMeetingSegment(startEpochMs: startEpochMs, endEpochMs: endEpochMs)]
    }

    var pauseCount: Int {
        max(0, effectiveSegments.count - 1)
    }

    var startDate: Date {
        Date(timeIntervalSince1970: Double(startEpochMs) / 1000.0)
    }

    var endDate: Date {
        Date(timeIntervalSince1970: Double(endEpochMs) / 1000.0)
    }

    var durationSeconds: TimeInterval {
        effectiveSegments.reduce(0) { $0 + $1.durationSeconds }
    }

    var dateFolder: String {
        Self.dayFmt.string(from: startDate)
    }

    var formattedStartTime: String {
        Self.timeFmt.string(from: startDate)
    }

    var formattedEndTime: String {
        Self.timeFmt.string(from: endDate)
    }

    var formattedDuration: String {
        AdtsDurationCalculator.formatTime(durationSeconds)
    }

    func overlaps(createdAtMs: Int64, durationSeconds: TimeInterval) -> Bool {
        let segDurMs = Int64((max(durationSeconds, 1.0) * 1000.0).rounded())
        let segEndMs = createdAtMs + segDurMs
        let minOverlapMs = min(Int64(3500), max(Int64(1000), segDurMs / 2))
        for s in effectiveSegments {
            let overlap = min(segEndMs, s.endEpochMs) - max(createdAtMs, s.startEpochMs)
            if overlap >= minOverlapMs {
                return true
            }
        }
        return false
    }

    func overlaps(segment: RecordedSegment) -> Bool {
        let startMs = Int64((segment.createdAt.timeIntervalSince1970 * 1000.0).rounded())
        return overlaps(createdAtMs: startMs, durationSeconds: segment.durationSeconds)
    }

    func overlaps(trashed: TrashedSegment) -> Bool {
        let startMs = Int64((trashed.createdAt.timeIntervalSince1970 * 1000.0).rounded())
        return overlaps(createdAtMs: startMs, durationSeconds: trashed.durationSeconds)
    }

    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func make(segments: [BeeMeetingSegment], source: String) -> BeeMeeting {
        let valid = segments.filter { $0.endEpochMs > $0.startEpochMs }.sorted { $0.startEpochMs < $1.startEpochMs }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let finalSegs = valid.isEmpty ? [BeeMeetingSegment(startEpochMs: nowMs, endEpochMs: nowMs + 1000)] : valid
        let firstMs = finalSegs.first!.startEpochMs
        let lastMs = finalSegs.last!.endEpochMs
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        iso.formatOptions = [.withInternetDateTime]
        return BeeMeeting(
            id: UUID().uuidString.lowercased(),
            startTs: iso.string(from: Date(timeIntervalSince1970: Double(firstMs) / 1000.0)),
            startEpochMs: firstMs,
            endTs: iso.string(from: Date(timeIntervalSince1970: Double(lastMs) / 1000.0)),
            endEpochMs: lastMs,
            segments: finalSegs,
            source: source,
            updatedAtMs: nil
        )
    }
}

struct TrashedMeetingRecord: Codable {
    let meeting: BeeMeeting
    let deletedAtEpochMs: Int64

    enum CodingKeys: String, CodingKey {
        case meeting
        case deletedAtEpochMs = "deleted_at_epoch_ms"
    }
}

private struct MeetingTombstone: Codable {
    let id: String
    let deleted: Bool
    let deletedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case deleted
        case deletedAtMs = "deleted_at_ms"
    }
}

final class MeetingStore {
    let fileURL: URL
    let trashFileURL: URL
    private let lock = NSLock()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .resolvingSymlinksInPath()
            .standardizedFileURL
        self.fileURL = docs.appendingPathComponent("meetings.jsonl")
        self.trashFileURL = docs.appendingPathComponent("trashed_meetings.jsonl")
    }

    @discardableResult
    func append(segments: [BeeMeetingSegment], source: String) -> BeeMeeting {
        let item = BeeMeeting.make(segments: segments, source: source)
        append(item)
        return item
    }

    func append(_ item: BeeMeeting) {
        lock.lock()
        defer { lock.unlock() }
        var (all, tombstones) = loadStateUnlocked()
        tombstones.removeValue(forKey: item.id)
        if !all.contains(where: { $0.id == item.id }) {
            all.append(item)
            all.sort { $0.startEpochMs < $1.startEpochMs }
            writeStateUnlocked(all, tombstones: tombstones)
        }
    }

    func loadAll() -> [BeeMeeting] {
        lock.lock()
        defer { lock.unlock() }
        return loadStateUnlocked().active
    }

    @discardableResult
    func delete(id: String) -> BeeMeeting? {
        delete(ids: [id]).first
    }

    @discardableResult
    func delete(ids: Set<String>) -> [BeeMeeting] {
        guard !ids.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var (all, tombstones) = loadStateUnlocked()
        var removed: [BeeMeeting] = []
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        all.removeAll { m in
            if ids.contains(m.id) {
                removed.append(m)
                tombstones[m.id] = max(nowMs, m.effectiveUpdatedMs + 1)
                return true
            }
            return false
        }
        if !removed.isEmpty {
            writeStateUnlocked(all, tombstones: tombstones)
        }
        return removed
    }

    /// Moves finished meetings whose slices were all trashed into `trashed_meetings.jsonl` (30-day retention)
    /// so restoring any slice from Trash automatically restores the meeting group.
    @discardableResult
    func moveToTrash(ids: Set<String>, now: Date = Date()) -> [BeeMeeting] {
        guard !ids.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var (all, tombstones) = loadStateUnlocked()
        var moved: [BeeMeeting] = []
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        all.removeAll { m in
            if ids.contains(m.id) {
                moved.append(m)
                tombstones[m.id] = max(nowMs, m.effectiveUpdatedMs + 1)
                return true
            }
            return false
        }
        guard !moved.isEmpty else { return [] }
        writeStateUnlocked(all, tombstones: tombstones)

        var trashed = loadTrashedUnlocked(now: now)
        let existingIDs = Set(trashed.map { $0.meeting.id })
        for m in moved where !existingIDs.contains(m.id) {
            trashed.append(TrashedMeetingRecord(meeting: m, deletedAtEpochMs: nowMs))
        }
        writeTrashedUnlocked(trashed)
        return moved
    }

    /// Restores any trashed meetings that overlap the restored audio slice back into `meetings.jsonl`.
    @discardableResult
    func restoreMatching(segment: RecordedSegment, now: Date = Date()) -> [BeeMeeting] {
        lock.lock()
        defer { lock.unlock() }
        var trashed = loadTrashedUnlocked(now: now)
        guard !trashed.isEmpty else { return [] }

        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        var restored: [BeeMeeting] = []
        trashed.removeAll { rec in
            if rec.meeting.overlaps(segment: segment) {
                let bumpMs = max(nowMs, max(rec.deletedAtEpochMs, rec.meeting.effectiveUpdatedMs) + 1)
                restored.append(rec.meeting.withUpdatedTimestamp(bumpMs))
                return true
            }
            return false
        }
        guard !restored.isEmpty else { return [] }

        writeTrashedUnlocked(trashed)
        var (all, tombstones) = loadStateUnlocked()
        let activeIDs = Set(all.map(\.id))
        for m in restored {
            tombstones.removeValue(forKey: m.id)
            if !activeIDs.contains(m.id) {
                all.append(m)
            }
        }
        all.sort { $0.startEpochMs < $1.startEpochMs }
        writeStateUnlocked(all, tombstones: tombstones)
        return restored
    }

    /// Purges expired (>30d) or orphaned trashed meetings that no longer match any trashed or active slice.
    func pruneTrashedMeetings(remainingTrashed: [TrashedSegment], activeSegments: [RecordedSegment], now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        let original = loadTrashedUnlocked(now: now)
        let kept = original.filter { rec in
            remainingTrashed.contains { rec.meeting.overlaps(trashed: $0) }
                || activeSegments.contains { rec.meeting.overlaps(segment: $0) }
        }
        if kept.count != original.count {
            writeTrashedUnlocked(kept)
        }
    }

    func emptyTrash() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: trashFileURL)
    }

    private func loadStateUnlocked() -> (active: [BeeMeeting], tombstones: [String: Int64]) {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return ([], [:]) }
        let decoder = JSONDecoder()
        var activeByID: [String: BeeMeeting] = [:]
        var tombstones: [String: Int64] = [:]
        for line in content.split(separator: "\n") {
            guard let data = line.data(using: .utf8) else { continue }
            if let tomb = try? decoder.decode(MeetingTombstone.self, from: data), tomb.deleted {
                tombstones[tomb.id] = max(tombstones[tomb.id] ?? 0, tomb.deletedAtMs)
                if let existing = activeByID[tomb.id], tomb.deletedAtMs >= existing.effectiveUpdatedMs {
                    activeByID.removeValue(forKey: tomb.id)
                }
                continue
            }
            if let m = try? decoder.decode(BeeMeeting.self, from: data) {
                if let delAt = tombstones[m.id], delAt >= m.effectiveUpdatedMs {
                    continue
                }
                if let delAt = tombstones[m.id], m.effectiveUpdatedMs > delAt {
                    tombstones.removeValue(forKey: m.id)
                }
                if let prev = activeByID[m.id], prev.effectiveUpdatedMs > m.effectiveUpdatedMs {
                    continue
                }
                activeByID[m.id] = m
            }
        }
        let sorted = activeByID.values.sorted { $0.startEpochMs < $1.startEpochMs }
        return (sorted, tombstones)
    }

    private func writeStateUnlocked(_ all: [BeeMeeting], tombstones: [String: Int64]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        lines.reserveCapacity(all.count + tombstones.count)
        for m in all {
            if let json = try? encoder.encode(m), let str = String(data: json, encoding: .utf8) {
                lines.append(str)
            }
        }
        for (id, delAt) in tombstones.sorted(by: { $0.key < $1.key }) {
            let tomb = MeetingTombstone(id: id, deleted: true, deletedAtMs: delAt)
            if let json = try? encoder.encode(tomb), let str = String(data: json, encoding: .utf8) {
                lines.append(str)
            }
        }
        let content = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        if let data = content.data(using: .utf8) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func loadTrashedUnlocked(now: Date) -> [TrashedMeetingRecord] {
        guard let content = try? String(contentsOf: trashFileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        let cutoffMs = Int64(((now.timeIntervalSince1970 - TimeInterval(RecordingSegmentWriter.trashRetentionDays) * 86_400.0) * 1000.0).rounded())
        var results: [TrashedMeetingRecord] = []
        var droppedExpired = false
        for line in content.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let rec = try? decoder.decode(TrashedMeetingRecord.self, from: data) else {
                continue
            }
            if rec.deletedAtEpochMs < cutoffMs {
                droppedExpired = true
                continue
            }
            results.append(rec)
        }
        if droppedExpired {
            writeTrashedUnlocked(results)
        }
        return results
    }

    private func writeTrashedUnlocked(_ items: [TrashedMeetingRecord]) {
        if items.isEmpty {
            try? FileManager.default.removeItem(at: trashFileURL)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        lines.reserveCapacity(items.count)
        for rec in items {
            if let json = try? encoder.encode(rec), let str = String(data: json, encoding: .utf8) {
                lines.append(str)
            }
        }
        let content = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        if let data = content.data(using: .utf8) {
            try? data.write(to: trashFileURL, options: .atomic)
        }
    }
}

// MARK: - Speech-Calibrated Waveform Extractor & Persistent 64-Bin Disk Cache

final class AudioWaveformCache {
    static let shared = AudioWaveformCache()
    static let defaultBinCount: Int = 128

    private let lock = NSLock()
    private var memoryCache: [String: [Float]] = [:]
    private var latestByFileName: [String: [Float]] = [:]
    private var downsampledCache: [String: [Float]] = [:]
    private var pendingCallbacks: [String: [([Float]) -> Void]] = [:]
    private let cacheDir: URL
    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "dev.openbee.waveform"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()
    private let prewarmQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "dev.openbee.waveform.prewarm"
        q.qualityOfService = .utility
        q.maxConcurrentOperationCount = 2
        return q
    }()

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let legacyV1 = base.appendingPathComponent("BeeWaveforms_v1", isDirectory: true)
        let legacyV2 = base.appendingPathComponent("BeeWaveforms_v2", isDirectory: true)
        let dir = base.appendingPathComponent("BeeWaveforms_v3", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheDir = dir
        workQueue.addOperation {
            try? FileManager.default.removeItem(at: legacyV1)
            try? FileManager.default.removeItem(at: legacyV2)
        }
    }

    private func cacheKey(url: URL, fileSize: Int64) -> String {
        "\(url.lastPathComponent)_\(fileSize)"
    }

    private func diskURL(for key: String) -> URL {
        cacheDir.appendingPathComponent("\(key).wf128")
    }

    /// Directly stores a pre-computed waveform (built live while recording!) into RAM + `.wf128` disk cache.
    func store(bins: [Float], for url: URL, fileSize: Int64) {
        guard fileSize >= 16, bins.count == Self.defaultBinCount else { return }
        let key = cacheKey(url: url, fileSize: fileSize)
        let fname = url.lastPathComponent
        let bytes = Data(bins.map { UInt8(min(max(Int(($0 * 255.0).rounded()), 0), 255)) })

        lock.lock()
        memoryCache[key] = bins
        latestByFileName[fname] = bins
        let callbacks = pendingCallbacks.removeValue(forKey: key) ?? []
        lock.unlock()

        try? bytes.write(to: diskURL(for: key), options: .atomic)

        if !callbacks.isEmpty {
            DispatchQueue.main.async {
                for cb in callbacks { cb(bins) }
            }
        }
    }

    /// Updates the in-memory live preview for an actively recording file so tapping it in the player is 0ms instant.
    func updateLivePreview(bins: [Float], forFileName fileName: String) {
        guard !bins.isEmpty else { return }
        lock.lock()
        latestByFileName[fileName] = bins
        lock.unlock()
    }

    /// Background eager pre-warmer for historical files recorded before this build (skips anything already cached).
    func prewarm(segments: [RecordedSegment], excludingActiveFileName: String?, maxCount: Int = 80) {
        let targets = segments
            .filter { $0.fileName != excludingActiveFileName && $0.fileSizeBytes >= 16 }
            .prefix(maxCount)
        for seg in targets {
            let key = cacheKey(url: seg.url, fileSize: seg.fileSizeBytes)
            lock.lock()
            let hasMem = memoryCache[key] != nil
            lock.unlock()
            if hasMem || FileManager.default.fileExists(atPath: diskURL(for: key).path) {
                continue
            }
            prewarmQueue.addOperation { [weak self] in
                guard let self else { return }
                if FileManager.default.fileExists(atPath: self.diskURL(for: key).path) { return }
                let bins = Self.extractSpeechBins(from: seg.url, binCount: Self.defaultBinCount)
                self.store(bins: bins, for: seg.url, fileSize: seg.fileSizeBytes)
            }
        }
    }

    /// Synchronous fast path: exact in-memory cache -> 128-byte disk cache -> live/latest fallback by fileName.
    func cached(for url: URL, fileSize: Int64) -> [Float]? {
        guard fileSize >= 16 else { return nil }
        let key = cacheKey(url: url, fileSize: fileSize)
        let fname = url.lastPathComponent
        lock.lock()
        if let mem = memoryCache[key] {
            lock.unlock()
            return mem
        }
        lock.unlock()

        let dURL = diskURL(for: key)
        if let raw = try? Data(contentsOf: dURL), raw.count == Self.defaultBinCount {
            let bins = raw.map { Float($0) / 255.0 }
            lock.lock()
            memoryCache[key] = bins
            latestByFileName[fname] = bins
            lock.unlock()
            return bins
        }

        lock.lock()
        let fallback = latestByFileName[fname]
        lock.unlock()
        return fallback
    }

    /// Synchronous fast path for compact row strips (e.g. 44 bars): O(1) memory hit or 64-byte disk cache hit.
    func cachedDownsampled(for url: URL, fileSize: Int64, barCount: Int) -> [Float]? {
        guard fileSize >= 16, barCount > 0 else { return nil }
        let key = cacheKey(url: url, fileSize: fileSize)
        let dsKey = "\(key)#\(barCount)"
        lock.lock()
        if let hit = downsampledCache[dsKey] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        guard let full = cached(for: url, fileSize: fileSize) else { return nil }
        let ds = Self.downsample(full, to: barCount)
        lock.lock()
        downsampledCache[dsKey] = ds
        lock.unlock()
        return ds
    }

    /// Asynchronous load: returns immediately if exact-size cached, otherwise decodes off-main-thread and caches to disk.
    func load(for url: URL, fileSize: Int64, completion: @escaping ([Float]) -> Void) {
        if fileSize < 16 {
            completion([Float](repeating: 0, count: Self.defaultBinCount))
            return
        }
        let key = cacheKey(url: url, fileSize: fileSize)
        let fname = url.lastPathComponent
        lock.lock()
        if let mem = memoryCache[key] {
            lock.unlock()
            completion(mem)
            return
        }
        lock.unlock()
        if let raw = try? Data(contentsOf: diskURL(for: key)), raw.count == Self.defaultBinCount {
            let bins = raw.map { Float($0) / 255.0 }
            lock.lock()
            memoryCache[key] = bins
            latestByFileName[fname] = bins
            lock.unlock()
            completion(bins)
            return
        }
        lock.lock()
        if pendingCallbacks[key] != nil {
            pendingCallbacks[key]?.append(completion)
            lock.unlock()
            return
        }
        pendingCallbacks[key] = [completion]
        lock.unlock()

        workQueue.addOperation { [weak self] in
            guard let self else { return }
            let bins = Self.extractSpeechBins(from: url, binCount: Self.defaultBinCount)
            self.store(bins: bins, for: url, fileSize: fileSize)
        }
    }

    /// Smooth C1-continuous resampler (cosine interpolation when upsampling, peak-preserving blend when downsampling).
    static func resampleSmooth(_ bins: [Float], to targetCount: Int) -> [Float] {
        guard !bins.isEmpty, targetCount > 0 else { return [] }
        if bins.count == targetCount { return bins }
        if targetCount == 1 { return [bins.max() ?? 0] }
        let n = bins.count
        if targetCount > n {
            var out = [Float](repeating: 0, count: targetCount)
            let scale = Float(n - 1) / Float(targetCount - 1)
            for i in 0..<targetCount {
                let pos = Float(i) * scale
                let lo = min(max(Int(pos.rounded(.down)), 0), n - 1)
                let hi = min(lo + 1, n - 1)
                let frac = 0.5 - 0.5 * cosf(Float.pi * (pos - Float(lo)))
                out[i] = bins[lo] * (1.0 - frac) + bins[hi] * frac
            }
            return out
        }
        return downsample(bins, to: targetCount)
    }

    /// Downsamples `bins` to `targetCount` while preserving speech contour fullness.
    static func downsample(_ bins: [Float], to targetCount: Int) -> [Float] {
        guard !bins.isEmpty, targetCount > 0 else { return [] }
        if bins.count == targetCount { return bins }
        var out = [Float](repeating: 0, count: targetCount)
        let n = Float(bins.count)
        let m = Float(targetCount)
        for i in 0..<targetCount {
            let startF = (Float(i) * n) / m
            let endF = (Float(i + 1) * n) / m
            let lo = min(max(Int(startF.rounded(.down)), 0), bins.count - 1)
            let hi = min(max(Int(endF.rounded(.up)), lo + 1), bins.count)
            var peak: Float = 0
            var sum: Float = 0
            var cnt: Float = 0
            for idx in lo..<hi {
                let v = bins[idx]
                if v > peak { peak = v }
                sum += v
                cnt += 1
            }
            let mean = cnt > 0 ? (sum / cnt) : peak
            out[i] = 0.72 * peak + 0.28 * mean
        }
        return smoothSpeechContour(out)
    }

    /// Bridges 1–2 bin intra-sentence consonant dips and applies a raised-cosine contour filter
    /// so speech regions look full, continuous, and sculpted while silence/white-noise stays strictly `0.0`.
    static func smoothSpeechContour(_ raw: [Float]) -> [Float] {
        let count = raw.count
        guard count >= 3 else { return raw }

        var filled = raw
        for i in 0..<count {
            var leftMax: Float = 0
            if i >= 1 { leftMax = max(leftMax, raw[i - 1]) }
            if i >= 2 { leftMax = max(leftMax, raw[i - 2]) }
            var rightMax: Float = 0
            if i + 1 < count { rightMax = max(rightMax, raw[i + 1]) }
            if i + 2 < count { rightMax = max(rightMax, raw[i + 2]) }
            let bridge = min(leftMax, rightMax)
            if bridge > 0.16 && filled[i] < bridge * 0.64 {
                filled[i] = bridge * 0.64
            }
        }

        var smoothed = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let l2 = filled[max(0, i - 2)]
            let l1 = filled[max(0, i - 1)]
            let c  = filled[i]
            let r1 = filled[min(count - 1, i + 1)]
            let r2 = filled[min(count - 1, i + 2)]
            let avg = 0.11 * l2 + 0.24 * l1 + 0.30 * c + 0.24 * r1 + 0.11 * r2
            let val = 0.58 * avg + 0.42 * max(avg, c)
            smoothed[i] = val < 0.075 ? 0 : min(1.0, val)
        }
        return smoothed
    }

    struct LiveVocalSubStats {
        let subDbs: [Float]
    }

    /// Extracts 280Hz–3400Hz vocal-band 32ms sub-block dBFS readings from a single PCM frame.
    static func vocalSubBlockDbs(pcm: [Float], sampleRate: Int) -> [Float] {
        let n = pcm.count
        guard n > 0 else { return [] }
        let sr = Float(max(sampleRate, 8000))
        let dt: Float = 1.0 / sr
        let rcHp: Float = 1.0 / (2.0 * Float.pi * 280.0)
        let alphaHp: Float = rcHp / (rcHp + dt)
        let rcLp: Float = 1.0 / (2.0 * Float.pi * 3400.0)
        let alphaLp: Float = dt / (rcLp + dt)

        var prevX: Float = pcm[0]
        var prevHp: Float = 0
        var prevLp: Float = 0
        let subLen = min(512, n)
        var out: [Float] = []
        out.reserveCapacity((n + subLen - 1) / subLen)

        var idx = 0
        while idx < n {
            let end = min(idx + subLen, n)
            var sumSq: Float = 0
            for j in idx..<end {
                let x = pcm[j]
                prevHp = alphaHp * (prevHp + x - prevX)
                prevX = x
                prevLp = prevLp + alphaLp * (prevHp - prevLp)
                sumSq += prevLp * prevLp
            }
            let r = sqrtf(sumSq / Float(max(end - idx, 1)))
            out.append(20.0 * log10f(max(r, 1e-5)))
            idx = end
        }
        return out
    }

    /// Summarizes a multi-frame bucket's sub-block dBFS readings into `(levelDb, modDb)`.
    static func summarizeBucket(subDbs: [Float]) -> (levelDb: Float, modDb: Float) {
        guard !subDbs.isEmpty else { return (-70.0, 0) }
        let sorted = subDbs.sorted()
        let pk = sorted.last ?? -70.0
        let p75 = sorted[min(sorted.count - 1, Int(Float(sorted.count) * 0.75))]
        let p15 = sorted[min(sorted.count - 1, Int(Float(sorted.count) * 0.15))]
        return (0.84 * pk + 0.16 * p75, max(0, pk - p15))
    }

    /// Finalizes live-captured `(levelDb, modDb)` buckets into exact `targetBinCount` (128) bins in <0.15ms
    /// with ZERO re-decoding of the `.aac` file from disk.
    static func finalizeLiveBuckets(
        levelDbs: [Float],
        modDbs: [Float],
        keptFraction: Double = 1.0,
        targetBinCount: Int = defaultBinCount
    ) -> [Float] {
        guard !levelDbs.isEmpty, levelDbs.count == modDbs.count, targetBinCount > 0 else {
            return [Float](repeating: 0, count: targetBinCount)
        }
        let clampedFrac = min(max(keptFraction, 0.05), 1.0)
        let keepCount = max(1, min(levelDbs.count, Int((Double(levelDbs.count) * clampedFrac).rounded())))
        let lvls = keepCount < levelDbs.count ? Array(levelDbs.prefix(keepCount)) : levelDbs
        let mods = keepCount < modDbs.count ? Array(modDbs.prefix(keepCount)) : modDbs
        let n = lvls.count

        var binLvls = [Float](repeating: -70.0, count: targetBinCount)
        var binMods = [Float](repeating: 0, count: targetBinCount)

        if n < targetBinCount {
            for b in 0..<targetBinCount {
                let pos = (Float(b) * Float(max(n - 1, 0))) / Float(max(targetBinCount - 1, 1))
                let lo = min(max(Int(pos.rounded(.down)), 0), n - 1)
                let hi = min(lo + 1, n - 1)
                let frac = pos - Float(lo)
                binLvls[b] = lvls[lo] * (1.0 - frac) + lvls[hi] * frac
                binMods[b] = max(mods[lo], mods[hi])
            }
        } else {
            for b in 0..<targetBinCount {
                let s0 = (b * n) / targetBinCount
                let s1 = max(s0 + 1, ((b + 1) * n) / targetBinCount)
                var slice = Array(lvls[s0..<s1])
                slice.sort()
                let pk = slice.last ?? -70.0
                let p70 = slice[min(slice.count - 1, Int(Float(slice.count) * 0.70))]
                var maxMod: Float = 0
                for idx in s0..<s1 {
                    if mods[idx] > maxMod { maxMod = mods[idx] }
                }
                binLvls[b] = 0.82 * pk + 0.18 * p70
                binMods[b] = maxMod
            }
        }

        // Each live bucket = 4 frames (~0.256s), so < 40 buckets (~10.2s) is a short clip / voice memo
        return normalizeVocalBuckets(
            levelDbs: binLvls,
            modDbs: binMods,
            isShortOrLiveStart: n < 40
        )
    }

    /// Converts `(levelDb, modDb)` buckets into high-contrast [0, 1] bars where steady white noise / fan / sleep
    /// collapses to `0.0` while modulated human speech expands to tall, crisp visual amplitude.
    static func normalizeVocalBuckets(
        levelDbs: [Float],
        modDbs: [Float],
        isShortOrLiveStart: Bool
    ) -> [Float] {
        let count = levelDbs.count
        guard count > 0, modDbs.count == count else { return [] }

        if count < 8 {
            // Very early live frames (< 2s): gate against vocal floor -44.0 dB with strong speech expansion
            let gate: Float = -44.0
            let span: Float = 19.0
            let raw = levelDbs.map { db -> Float in
                guard db > gate else { return 0 }
                let norm = min(max((db - gate) / span, 0), 1)
                return powf(norm, 0.58)
            }
            return smoothSpeechContour(raw)
        }

        let sortedDb = levelDbs.sorted()
        let sortedMod = modDbs.sorted()
        let p18 = sortedDb[min(count - 1, Int(Float(count) * 0.18))]
        let p50 = sortedDb[count / 2]
        let p90 = sortedDb[min(count - 1, Int(Float(count) * 0.90))]
        let peakDb = sortedDb.last ?? -70.0
        let medMod = sortedMod[count / 2]

        let ambient: Float
        if (p90 - p18) < 5.0 && medMod < 5.5 {
            // Stationary white noise / AC / fan / sleep hum -> crush completely flat
            ambient = p50
        } else if isShortOrLiveStart || (p18 > -43.0 && medMod >= 6.0) {
            // Short voice memo or continuous non-stop talking
            ambient = min(p18, -46.5)
        } else {
            ambient = min(max(p18, -51.5), -34.0)
        }

        let baseGate = max(-44.0, ambient + 4.5)
        let spanDb = min(max(peakDb - baseGate + 2.0, 15.0), 24.0)
        let applyModPenalty = !isShortOrLiveStart && count >= 24

        var raw = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let gate = baseGate + ((applyModPenalty && modDbs[i] < 3.8) ? 4.2 : 0.0)
            let db = levelDbs[i]
            if db <= gate {
                raw[i] = 0
            } else {
                let norm = min(max((db - gate) / spanDb, 0), 1)
                raw[i] = powf(norm, 0.58)
            }
        }
        return smoothSpeechContour(raw)
    }

    // MARK: - Core 280Hz–3400Hz Vocal Formant Speech Envelope Extraction

    static func extractSpeechBins(from url: URL, binCount: Int = defaultBinCount) -> [Float] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 16 else {
            return [Float](repeating: 0, count: binCount)
        }
        let bytes = [UInt8](data)
        let totalBytes = bytes.count
        var frameSlices: [(offset: Int, length: Int, sr: Int)] = []
        frameSlices.reserveCapacity(min(totalBytes / 180, 6000))

        var i = 0
        while i + 7 <= totalBytes {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xF6) == 0xF0 {
                let flen = (Int(bytes[i + 3] & 0x03) << 11)
                    | (Int(bytes[i + 4]) << 3)
                    | (Int(bytes[i + 5] >> 5) & 0x07)
                if flen >= 7 && flen <= 2048 && (i + flen) <= totalBytes {
                    let srIdx = Int((bytes[i + 2] >> 2) & 0x0F)
                    let sr = (srIdx < AdtsFrame.sampleRates.count && AdtsFrame.sampleRates[srIdx] > 0)
                        ? AdtsFrame.sampleRates[srIdx]
                        : 16000
                    frameSlices.append((i, flen, sr))
                    i += flen
                    continue
                }
            }
            i += 1
        }

        let totalFrames = frameSlices.count
        guard totalFrames > 0 else {
            return [Float](repeating: 0, count: binCount)
        }

        let decoder = AdtsFrameDecoder()
        var lastDecodedIdx = -2
        var levelDbs = [Float](repeating: -70.0, count: binCount)
        var modDbs = [Float](repeating: 0, count: binCount)
        let maxSamplesPerBin = 8

        func decodeFrameSubDbs(at fIdx: Int) -> [Float] {
            if fIdx > lastDecodedIdx + 1 && fIdx > 0 {
                let warm = frameSlices[fIdx - 1]
                let warmData = Data(bytes[warm.offset..<(warm.offset + warm.length)])
                _ = decoder.decode(adtsFrame: warmData, sampleRate: warm.sr)
            }
            let slice = frameSlices[fIdx]
            let frameData = Data(bytes[slice.offset..<(slice.offset + slice.length)])
            lastDecodedIdx = fIdx
            guard let pcm = decoder.decode(adtsFrame: frameData, sampleRate: slice.sr), !pcm.isEmpty else {
                return []
            }
            return vocalSubBlockDbs(pcm: pcm, sampleRate: slice.sr)
        }

        if totalFrames < binCount {
            var perFrameLvl = [Float](repeating: -70.0, count: totalFrames)
            var perFrameMod = [Float](repeating: 0, count: totalFrames)
            for f in 0..<totalFrames {
                let subs = decodeFrameSubDbs(at: f)
                let summary = summarizeBucket(subDbs: subs)
                perFrameLvl[f] = summary.levelDb
                perFrameMod[f] = summary.modDb
            }
            for b in 0..<binCount {
                let pos = (Float(b) * Float(max(totalFrames - 1, 0))) / Float(max(binCount - 1, 1))
                let lo = min(max(Int(pos.rounded(.down)), 0), totalFrames - 1)
                let hi = min(lo + 1, totalFrames - 1)
                let frac = pos - Float(lo)
                levelDbs[b] = perFrameLvl[lo] * (1.0 - frac) + perFrameLvl[hi] * frac
                modDbs[b] = max(perFrameMod[lo], perFrameMod[hi])
            }
        } else {
            for b in 0..<binCount {
                let fStart = (b * totalFrames) / binCount
                let fEnd = max(fStart + 1, ((b + 1) * totalFrames) / binCount)
                let span = fEnd - fStart
                let picks = min(span, maxSamplesPerBin)
                var subDbs: [Float] = []
                subDbs.reserveCapacity(picks * 2)
                for p in 0..<picks {
                    let fIdx = min(fEnd - 1, fStart + (p * span) / picks)
                    subDbs.append(contentsOf: decodeFrameSubDbs(at: fIdx))
                }
                let summary = summarizeBucket(subDbs: subDbs)
                levelDbs[b] = summary.levelDb
                modDbs[b] = summary.modDb
            }
        }

        return normalizeVocalBuckets(
            levelDbs: levelDbs,
            modDbs: modDbs,
            isShortOrLiveStart: totalFrames < 160
        )
    }
}
