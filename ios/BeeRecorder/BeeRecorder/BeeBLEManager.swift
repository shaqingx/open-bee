import Combine
import CoreBluetooth
import Foundation
import UIKit
import UserNotifications

enum BeeButtonAction: String, CaseIterable, Identifiable {
    case markHighlight = "mark_highlight"
    case toggleMeeting = "toggle_meeting"
    case voiceMemo = "voice_memo"
    case toggleMute = "toggle_mute"
    case splitSegment = "split_segment"
    case none = "none"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .markHighlight: return "标重点"
        case .toggleMeeting: return "开始 / 结束会议"
        case .voiceMemo: return "语音备忘"
        case .toggleMute: return "开始 / 停止录音"
        case .splitSegment: return "切段保存"
        case .none: return "无"
        }
    }

    var shortTitle: String {
        switch self {
        case .markHighlight: return "标重点"
        case .toggleMeeting: return "开/关会议"
        case .voiceMemo: return "语音备忘"
        case .toggleMute: return "开关录音"
        case .splitSegment: return "切段"
        case .none: return "关闭"
        }
    }

    /// Actions available for double-press (discrete trigger; voiceMemo is hold-only).
    static let doublePressOptions: [BeeButtonAction] = [
        .markHighlight, .toggleMeeting, .toggleMute, .splitSegment, .none,
    ]

    /// Actions available for long-hold (includes hold-to-talk voice memo).
    static let holdOptions: [BeeButtonAction] = [
        .voiceMemo, .toggleMeeting, .markHighlight, .toggleMute, .splitSegment, .none,
    ]
}

struct LogEntry: Identifiable, Hashable {
    let id = UUID()
    let timestamp: Date
    let level: String
    let message: String

    var formattedTime: String {
        Self.timeFmt.string(from: timestamp)
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

enum ConnectionPhase: String {
    case idle = "未绑定"
    case bluetoothUnavailable = "蓝牙未就绪"
    case scanning = "正在扫描 Bee…"
    case waitingReconnect = "等待重连"
    case connecting = "正在连接…"
    case handshaking = "鉴权握手中…"
    case streaming = "录音中"
    case connectedMuted = "未录音"
}

/// High-frequency telemetry store — isolated from `BeeBLEManager` so 0.5s counters
/// NEVER cause Pickers, Menus, Segmented Controls, or Lists to re-render or jitter.
final class BeeLiveTelemetry: ObservableObject {
    @Published var totalPackets: Int = 0
    @Published var totalFrames: Int = 0
    @Published var totalBytes: Int64 = 0
    @Published var currentSegmentFrames: Int = 0
    @Published var currentSegmentBytes: Int64 = 0
    @Published var decryptErrors: Int = 0
    @Published var activeSegmentName: String = "等待语音帧"
    @Published var sampleRate: Int = 16000
    @Published var lastPacketAt: Date?
    @Published var isVoiceGateStandby: Bool = false
    @Published var silenceElapsedSeconds: Int = 0
    @Published var silenceThresholdSeconds: Int = 0
    @Published var liveWaveformBars: [Float] = []

    var estimatedAudioDurationText: String {
        let secs = Double(totalFrames * 1024) / Double(max(sampleRate, 1))
        return AdtsDurationCalculator.formatTime(secs)
    }

    var currentSegmentDurationText: String {
        let secs = Double(currentSegmentFrames * 1024) / Double(max(sampleRate, 1))
        return AdtsDurationCalculator.formatTime(secs)
    }

    var currentSegmentSizeText: String {
        ByteCountFormatter.string(fromByteCount: currentSegmentBytes, countStyle: .file)
    }
}

/// Isolated log store so log appends never trigger re-renders in Recordings or Settings.
final class BeeLogStore: ObservableObject {
    @Published var entries: [LogEntry] = []
}

final class BeeBLEManager: NSObject, ObservableObject {
    static let shared = BeeBLEManager()

    private static let restoreIdentifier = "dev.openbee.central.v1"
    private static let disconnectNotificationID = "bee.disconnect.alert"
    private static let meetingReceiptNotificationID = "bee.meeting.receipt"
    private static let meetingButtonDebounceSeconds: TimeInterval = 3.0

    private static let keyPeripheralUUID = "bee.peripheralUUID"
    private static let keySessionNonceHex = "bee.sessionNonceHex"
    private static let keyDesiredRecording = "bee.desiredRecording"
    private static let keyAutoReconnect = "bee.autoReconnect"
    private static let keySinglePressMuteEnabled = "bee.action.singlePressMuteEnabled"
    private static let keyDoublePressAction = "bee.action.doublePress"
    private static let keyHoldAction = "bee.action.hold"
    private static let keySilenceSealSeconds = "bee.silenceSealSeconds"
    private static let keySilenceSealDefaultOffMigrated = "bee.silenceSealDefaultOffMigrated.v1"
    private static let keyActiveMeetingStartEpochMs = "bee.activeMeetingStartEpochMs"
    private static let keyActiveMeetingDraftJSON = "bee.activeMeetingDraftJSON.v1"
    private static let keyDisconnectAlertMinutes = "bee.disconnectAlertMinutes"
    private static let keyMacManualHost = "bee.macSyncManualHost"
    private static let keyMacManualHostInitialized = "bee.macSyncManualHostInitialized.v1"
    private static let keyPreferredLedBrightness = "bee.preferredLedBrightness"
    private static let keyPreferredAudioBitrate = "bee.preferredAudioBitrate"
    private static let keyNightSleepEnabled = "bee.nightSleep.enabled"
    private static let keyLegacyNightSleepStartMinute = "bee.nightSleep.startMinute"
    private static let keyLegacyNightSleepEndMinute = "bee.nightSleep.endMinute"
    private static let keyRecordScheduleStartMinute = "bee.recordSchedule.startMinute"
    private static let keyRecordScheduleEndMinute = "bee.recordSchedule.endMinute"
    private static let keyNightSleepRecordWeekdays = "bee.nightSleep.recordWeekdays"
    private static let keyNightSleepActiveBySchedule = "bee.nightSleep.activeBySchedule"
    private static let keyNightSleepHandledWindowKey = "bee.nightSleep.handledWindowKey"
    private static let handshakeTimeoutSeconds: TimeInterval = 15.0

    // MARK: - Isolated Sub-Stores (prevents UI jitter!)
    let telemetry = BeeLiveTelemetry()
    let logStore = BeeLogStore()

    // MARK: - Low-Frequency Published State (MainActor)
    @Published var phase: ConnectionPhase = .idle
    @Published var deviceStateText: String = "—"
    @Published var deviceIDText: String = "—"
    @Published var desiredRecording: Bool = true
    @Published var autoReconnect: Bool = true
    @Published var isScanning: Bool = false
    @Published var hasBondedPeripheral: Bool = false
    @Published var secretsLoaded: Bool = false
    @Published var isRecordingVoiceMemo: Bool = false

    // Battery & hardware indicator state
    @Published var batteryPercent: Int?
    @Published var batteryMillivolts: Int?
    @Published var isCharging: Bool = false
    @Published var ledBrightness: Int?
    @Published var audioBitrate: Int?

    // Configurable preferences
    @Published var singlePressMuteEnabled: Bool = true
    @Published var doublePressAction: BeeButtonAction = .markHighlight
    @Published var holdAction: BeeButtonAction = .voiceMemo
    @Published var silenceSealSeconds: Int = 0
    @Published var disconnectAlertMinutes: Int = 3
    @Published var recordScheduleEnabled: Bool = false
    @Published var recordScheduleStartMinute: Int = 9 * 60
    @Published var recordScheduleEndMinute: Int = 23 * 60
    @Published var recordScheduleWeekdays: Set<Int> = Set(1...7)
    @Published var isInNightSleep: Bool = false

    // Low-frequency counters & files
    @Published var disconnectCount: Int = 0
    @Published var backgroundRestoreCount: Int = 0
    @Published var watchdogRecoveryCount: Int = 0
    @Published var todayBookmarkCount: Int = 0
    @Published var bookmarks: [BeeBookmark] = []
    @Published var activeMeeting: ActiveMeetingDraft? = nil
    @Published var meetings: [BeeMeeting] = []

    var isMeetingActivelyRecording: Bool {
        activeMeeting?.isActivelyRecording == true
    }
    @Published var macSyncStatus: MacSyncStatus = .searching
    @Published var macManualSyncFeedback: MacManualSyncFeedback?
    @Published var macManualHost: String = ""
    @Published var activeRecordingFileName: String?
    @Published var segments: [RecordedSegment] = []
    @Published var trashedSegments: [TrashedSegment] = []

    // MARK: - BLE Internal State (bleQueue only)
    private let bleQueue = DispatchQueue(label: "dev.openbee.ble", qos: .userInitiated)
    private let segmentIOQueue = DispatchQueue(label: "dev.openbee.segmentio", qos: .utility)
    private let logIOQueue = DispatchQueue(label: "dev.openbee.logio", qos: .utility)
    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var controlChar: CBCharacteristic?
    private var audioChar: CBCharacteristic?
    private var maintenanceTimer: DispatchSourceTimer?

    private var secrets: BeeSecrets?
    private let writer = RecordingSegmentWriter()
    private let bookmarkStore = BookmarkStore()
    private let meetingStore = MeetingStore()
    private let macSync: MacLanSyncBridge
    private let reassembler = AdtsReassembler(warmupFrames: 3)
    private let adtsDecoder = AdtsFrameDecoder()
    private let speechVAD = SpeechVADEngine()
    private let logFileURL: URL

    // Segment catalog cache keyed by unique `fileName` (prevents `/var` vs `/private/var` symlink duplicates!)
    private var cachedSegmentsByFileName: [String: RecordedSegment] = [:]

    private var sessionNonce: Data?
    private var controlNotifyRetries = 0
    private var handshakeStep: HandshakeStep = .none
    private var handshakeStartedAt: Date?
    private var handshakeTimeoutWorkItem: DispatchWorkItem?

    private var internalDesiredRecording: Bool = true
    private var internalAutoReconnect: Bool = true
    private var internalSinglePressMuteEnabled: Bool = true
    private var internalDoublePressAction: BeeButtonAction = .markHighlight
    private var internalHoldAction: BeeButtonAction = .voiceMemo
    private var internalSilenceSealSeconds: TimeInterval = 0
    private var internalDisconnectAlertMinutes: Int = 3
    private var internalRecordScheduleEnabled: Bool = false
    private var internalRecordScheduleStartMinute: Int = 9 * 60
    private var internalRecordScheduleEndMinute: Int = 23 * 60
    private var internalRecordScheduleWeekdays: Set<Int> = Set(1...7)
    private var internalNightSleepActiveBySchedule: Bool = false
    private var internalNightSleepHandledWindowKey: String = ""
    private var internalActiveMeeting: ActiveMeetingDraft? = nil

    private var internalIsMeetingActivelyRecording: Bool {
        internalActiveMeeting?.isActivelyRecording == true
    }

    // Voice memo state
    private var internalVoiceMemoActive: Bool = false
    private var voiceMemoStartedAt: Date?
    private var voiceMemoWasMutedBefore: Bool = false
    private var voiceMemoFinishWorkItem: DispatchWorkItem?
    private var pendingMuteSealWorkItem: DispatchWorkItem?
    private var clearManualFeedbackWorkItem: DispatchWorkItem?
    private var brightnessSendWorkItem: DispatchWorkItem?
    private var preferredLedBrightness: Int?
    private var preferredAudioBitrate: Int?
    private var lastAppStateWriteAt: Date = .distantPast
    private var lastSinglePressOverrideAt: Date = .distantPast
    private var lastMeetingButtonToggleAt: Date = .distantPast

    private var lastUIStatsFlush: TimeInterval = 0
    private var lastBLEActivityAt: Date = Date()
    private var pendingHeartbeatSentAt: Date?
    private var lastBatteryPollAt: Date = .distantPast
    private var internalIsCharging: Bool = false
    private var lastLoggedBatteryPercent: Int?
    private var lastLoggedBatteryMv: Int?
    private var lastLoggedCharging: Bool?
    private var forceLogNextBatteryReading: Bool = true
    private var sampleRate: Int = 16000

    private var internalPackets: Int = 0
    private var internalFrames: Int = 0
    private var internalBytes: Int64 = 0
    private var internalDecryptErrors: Int = 0
    private var internalDisconnects: Int = 0
    private var internalRestores: Int = 0
    private var internalWatchdogs: Int = 0
    private static let liveDisplayBarCount: Int = 104
    private var internalLiveBucketLevelDbs: [Float] = []
    private var internalLiveBucketModDbs: [Float] = []
    private var liveSubBlockDbAccum: [Float] = []
    private var liveWaveformSubAccumCount: Int = 0
    private var preOpenFrameSubDbs: [[Float]] = []

    private func resetLiveWaveformAccumulatorOnQueue() {
        internalLiveBucketLevelDbs.removeAll(keepingCapacity: true)
        internalLiveBucketModDbs.removeAll(keepingCapacity: true)
        liveSubBlockDbAccum.removeAll(keepingCapacity: true)
        liveWaveformSubAccumCount = 0
    }

    private func appendLiveFrameSubDbsOnQueue(_ subDbs: [Float]) {
        guard !subDbs.isEmpty else { return }
        liveSubBlockDbAccum.append(contentsOf: subDbs)
        liveWaveformSubAccumCount += 1
        if liveWaveformSubAccumCount >= 4 {
            let summary = AudioWaveformCache.summarizeBucket(subDbs: liveSubBlockDbAccum)
            internalLiveBucketLevelDbs.append(summary.levelDb)
            internalLiveBucketModDbs.append(summary.modDb)
            liveSubBlockDbAccum.removeAll(keepingCapacity: true)
            liveWaveformSubAccumCount = 0
        }
    }

    private func seedLiveWaveformFromPreOpenOnQueue(writtenFrames: Int) {
        guard !preOpenFrameSubDbs.isEmpty else { return }
        let take = min(max(writtenFrames, 1), preOpenFrameSubDbs.count)
        let slice = preOpenFrameSubDbs.suffix(take)
        for subs in slice {
            appendLiveFrameSubDbsOnQueue(subs)
        }
        preOpenFrameSubDbs.removeAll(keepingCapacity: true)
    }

    /// Commits the already-captured live vocal buckets straight into `AudioWaveformCache` (<0.15ms, zero AAC re-decode!)
    private func commitLiveWaveformForSealedFileOnQueue(url: URL, keptFraction: Double = 1.0) {
        var lvls = internalLiveBucketLevelDbs
        var mods = internalLiveBucketModDbs
        if liveWaveformSubAccumCount > 0 && !liveSubBlockDbAccum.isEmpty {
            let s = AudioWaveformCache.summarizeBucket(subDbs: liveSubBlockDbAccum)
            lvls.append(s.levelDb)
            mods.append(s.modDb)
        }
        guard !lvls.isEmpty else { return }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= 16 else {
            return
        }
        let bins128 = AudioWaveformCache.finalizeLiveBuckets(
            levelDbs: lvls,
            modDbs: mods,
            keptFraction: keptFraction,
            targetBinCount: AudioWaveformCache.defaultBinCount
        )
        AudioWaveformCache.shared.store(bins: bins128, for: canonical, fileSize: fileSize)
    }

    private func currentLiveDisplayBarsOnQueue() -> [Float] {
        guard writer.hasOpenSegment else { return [] }
        var lvls = internalLiveBucketLevelDbs
        var mods = internalLiveBucketModDbs
        if liveWaveformSubAccumCount > 0 && !liveSubBlockDbAccum.isEmpty {
            let s = AudioWaveformCache.summarizeBucket(subDbs: liveSubBlockDbAccum)
            lvls.append(s.levelDb)
            mods.append(s.modDb)
        }
        guard !lvls.isEmpty else { return [] }
        let normalized = AudioWaveformCache.normalizeVocalBuckets(
            levelDbs: lvls,
            modDbs: mods,
            isShortOrLiveStart: lvls.count < 40
        )
        let n = Self.liveDisplayBarCount
        if normalized.count <= n {
            var padded = [Float](repeating: 0, count: n)
            for (idx, val) in normalized.enumerated() {
                padded[idx] = val
            }
            return padded
        }
        return AudioWaveformCache.downsample(normalized, to: n)
    }

    private enum HandshakeStep: String {
        case none = "none"
        case discovering = "discovering"
        case waitingControlNotify = "waiting_control_notify"
        case waitingEncryptionKeyAck = "waiting_key_ack"
        case waitingSessionNonce = "waiting_nonce"
        case waitingInitialState = "waiting_initial_state"
        case waitingRecordingStateConfirm = "waiting_state_confirm"
        case ready = "ready"
    }

    override private init() {
        let loadedSecrets = BeeSecrets.loadBestAvailable()
        self.secrets = loadedSecrets

        let defaults = UserDefaults.standard
        let savedManualHost = (defaults.string(forKey: Self.keyMacManualHost) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self.macSync = MacLanSyncBridge(
            aesCtrKeyHex: loadedSecrets?.aesCtrKeyHex,
            manualHost: savedManualHost
        )

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let logDir = docs.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        self.logFileURL = logDir.appendingPathComponent("bee_events.log")

        super.init()

        if defaults.object(forKey: Self.keyDesiredRecording) != nil {
            self.internalDesiredRecording = defaults.bool(forKey: Self.keyDesiredRecording)
        }
        if defaults.object(forKey: Self.keyAutoReconnect) != nil {
            self.internalAutoReconnect = defaults.bool(forKey: Self.keyAutoReconnect)
        }
        if defaults.object(forKey: Self.keySinglePressMuteEnabled) != nil {
            self.internalSinglePressMuteEnabled = defaults.bool(forKey: Self.keySinglePressMuteEnabled)
        }
        if let raw = defaults.string(forKey: Self.keyDoublePressAction) {
            if raw == "split_and_star" || raw == "bookmark" {
                self.internalDoublePressAction = .markHighlight
                defaults.set(BeeButtonAction.markHighlight.rawValue, forKey: Self.keyDoublePressAction)
            } else if let act = BeeButtonAction(rawValue: raw),
                      BeeButtonAction.doublePressOptions.contains(act) {
                self.internalDoublePressAction = act
            }
        }
        if let raw = defaults.string(forKey: Self.keyHoldAction) {
            if raw == "split_and_star" || raw == "bookmark" {
                self.internalHoldAction = .markHighlight
                defaults.set(BeeButtonAction.markHighlight.rawValue, forKey: Self.keyHoldAction)
            } else if let act = BeeButtonAction(rawValue: raw),
                      BeeButtonAction.holdOptions.contains(act) {
                self.internalHoldAction = act
            }
        }
        // Legacy software-only silence seal is retired in favor of hardware HW_VAD sleep
        self.internalSilenceSealSeconds = 0
        defaults.set(0, forKey: Self.keySilenceSealSeconds)
        if let draftData = defaults.data(forKey: Self.keyActiveMeetingDraftJSON),
           let decoded = try? JSONDecoder().decode(ActiveMeetingDraft.self, from: draftData) {
            self.internalActiveMeeting = decoded
        } else {
            let savedMeetingStartMs = defaults.double(forKey: Self.keyActiveMeetingStartEpochMs)
            if savedMeetingStartMs > 0 {
                let startMs = Int64(savedMeetingStartMs.rounded())
                self.internalActiveMeeting = ActiveMeetingDraft(
                    startedAtEpochMs: startMs,
                    completedSegments: [],
                    currentSegmentStartEpochMs: startMs,
                    source: "migrated"
                )
                defaults.removeObject(forKey: Self.keyActiveMeetingStartEpochMs)
            }
        }
        if defaults.object(forKey: Self.keyDisconnectAlertMinutes) != nil {
            self.internalDisconnectAlertMinutes = defaults.integer(forKey: Self.keyDisconnectAlertMinutes)
        }
        self.internalRecordScheduleEnabled = defaults.bool(forKey: Self.keyNightSleepEnabled)
        if defaults.object(forKey: Self.keyRecordScheduleStartMinute) != nil ||
            defaults.object(forKey: Self.keyRecordScheduleEndMinute) != nil {
            if defaults.object(forKey: Self.keyRecordScheduleStartMinute) != nil {
                self.internalRecordScheduleStartMinute = min(max(defaults.integer(forKey: Self.keyRecordScheduleStartMinute), 0), 1439)
            }
            if defaults.object(forKey: Self.keyRecordScheduleEndMinute) != nil {
                self.internalRecordScheduleEndMinute = min(max(defaults.integer(forKey: Self.keyRecordScheduleEndMinute), 0), 1439)
            }
        } else if self.internalRecordScheduleEnabled ||
            defaults.object(forKey: Self.keyLegacyNightSleepStartMinute) != nil ||
            defaults.object(forKey: Self.keyLegacyNightSleepEndMinute) != nil {
            // Lossless migration from legacy negative sleep window (sleepStart..sleepEnd) -> positive record window (sleepEnd..sleepStart)
            let legacySleepStart = defaults.object(forKey: Self.keyLegacyNightSleepStartMinute) != nil
                ? min(max(defaults.integer(forKey: Self.keyLegacyNightSleepStartMinute), 0), 1439)
                : 0
            let legacySleepEnd = defaults.object(forKey: Self.keyLegacyNightSleepEndMinute) != nil
                ? min(max(defaults.integer(forKey: Self.keyLegacyNightSleepEndMinute), 0), 1439)
                : 9 * 60
            self.internalRecordScheduleStartMinute = legacySleepEnd
            self.internalRecordScheduleEndMinute = legacySleepStart
            defaults.set(legacySleepEnd, forKey: Self.keyRecordScheduleStartMinute)
            defaults.set(legacySleepStart, forKey: Self.keyRecordScheduleEndMinute)
        }
        if defaults.object(forKey: Self.keyNightSleepRecordWeekdays) != nil {
            self.internalRecordScheduleWeekdays = Self.weekdaysFromBitmask(defaults.integer(forKey: Self.keyNightSleepRecordWeekdays))
        }
        self.internalNightSleepActiveBySchedule = defaults.bool(forKey: Self.keyNightSleepActiveBySchedule)
        self.internalNightSleepHandledWindowKey = defaults.string(forKey: Self.keyNightSleepHandledWindowKey) ?? ""
        defaults.removeObject(forKey: "bee.hwVadSleep.enabled")
        defaults.removeObject(forKey: "bee.hwVadSleep.seconds")
        if defaults.object(forKey: Self.keyPreferredLedBrightness) != nil {
            self.preferredLedBrightness = min(max(defaults.integer(forKey: Self.keyPreferredLedBrightness), 0), 100)
        }
        if defaults.object(forKey: Self.keyPreferredAudioBitrate) != nil {
            self.preferredAudioBitrate = min(max(defaults.integer(forKey: Self.keyPreferredAudioBitrate), 4000), 64000)
        }
        if let nonceHex = defaults.string(forKey: Self.keySessionNonceHex),
           let nonceData = Data(beeHexString: nonceHex),
           nonceData.count == 12 {
            self.sessionNonce = nonceData
        }

        let savedUUID = defaults.string(forKey: Self.keyPeripheralUUID)
        let loaded = self.secrets?.aesCtrKey != nil && self.secrets?.sealedToken != nil
        let initialBookmarksList = self.bookmarkStore.loadAll()
        let initialBookmarks = self.bookmarkStore.todayCount()
        let initialMeetingsList = self.meetingStore.loadAll()
        let initialActiveMeeting = self.internalActiveMeeting

        DispatchQueue.main.async {
            self.desiredRecording = self.internalDesiredRecording
            self.autoReconnect = self.internalAutoReconnect
            self.singlePressMuteEnabled = self.internalSinglePressMuteEnabled
            self.doublePressAction = self.internalDoublePressAction
            self.holdAction = self.internalHoldAction
            self.silenceSealSeconds = Int(self.internalSilenceSealSeconds)
            self.telemetry.silenceThresholdSeconds = Int(self.internalSilenceSealSeconds)
            self.disconnectAlertMinutes = self.internalDisconnectAlertMinutes
            self.recordScheduleEnabled = self.internalRecordScheduleEnabled
            self.recordScheduleStartMinute = self.internalRecordScheduleStartMinute
            self.recordScheduleEndMinute = self.internalRecordScheduleEndMinute
            self.recordScheduleWeekdays = self.internalRecordScheduleWeekdays
            self.isInNightSleep = self.internalRecordScheduleEnabled && self.internalNightSleepActiveBySchedule && !self.internalDesiredRecording
            self.ledBrightness = self.preferredLedBrightness
            self.audioBitrate = self.preferredAudioBitrate
            self.macManualHost = savedManualHost
            self.hasBondedPeripheral = savedUUID != nil
            self.secretsLoaded = loaded
            self.deviceIDText = self.secrets?.deviceIDHex ?? "未加载密钥"
            self.bookmarks = initialBookmarksList
            self.todayBookmarkCount = initialBookmarks
            self.meetings = initialMeetingsList
            self.activeMeeting = initialActiveMeeting
        }

        appendLog("INIT", "App 启动 (V1.5) | 密钥=\(loaded ? "已加载" : "缺失") | 已绑设备=\(savedUUID != nil ? "有" : "无") | SileroVAD=\(speechVAD.isNeuralReady ? "就绪" : "降级")")

        self.macSync.onStatusChange = { [weak self] status in
            DispatchQueue.main.async {
                self?.macSyncStatus = status
            }
        }
        self.macSync.onManualSyncFeedback = { [weak self] feedback in
            DispatchQueue.main.async {
                guard let self else { return }
                self.clearManualFeedbackWorkItem?.cancel()
                self.macManualSyncFeedback = feedback
                let clearWork = DispatchWorkItem { [weak self] in
                    guard let self, self.macManualSyncFeedback?.id == feedback.id else { return }
                    self.macManualSyncFeedback = nil
                }
                self.clearManualFeedbackWorkItem = clearWork
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: clearWork)
            }
        }
        self.macSync.onLog = { [weak self] level, msg in
            self?.appendLog(level, msg)
        }
        self.macSync.onMacDiscovered = { [weak self] in
            self?.triggerLanSync(reason: "发现局域网 Mac", isManual: false)
        }
        self.macSync.onFollowUpSyncNeeded = { [weak self] in
            self?.triggerLanSync(reason: "补传新增分段", isManual: false)
        }
        self.macSync.startDiscovery()

        if internalDisconnectAlertMinutes > 0
            || internalDoublePressAction == .toggleMeeting
            || internalHoldAction == .toggleMeeting {
            requestNotificationPermissionIfNeeded()
        }

        self.centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true,
            ]
        )

        // Load recording catalog asynchronously off main & bleQueue so cold start never blocks BLE
        scheduleFullSegmentRescan(syncReasonAfterScan: "启动后同步")
        startMaintenanceTimer()
    }

    var eventLogURL: URL { logFileURL }
    var bookmarksFileURL: URL { bookmarkStore.fileURL }
    var meetingsFileURL: URL { meetingStore.fileURL }

    func importSecrets(fromJSONText rawText: String) -> Result<BeeSecrets, Error> {
        let data = Data(rawText.utf8)
        return importSecrets(fromData: data)
    }

    func importSecrets(fromFileURL url: URL) -> Result<BeeSecrets, Error> {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            return importSecrets(fromData: data)
        } catch {
            return .failure(error)
        }
    }

    private func importSecrets(fromData data: Data) -> Result<BeeSecrets, Error> {
        do {
            let parsed = try BeeSecrets.parseAndValidate(data: data)
            try BeeSecrets.saveToLocalStorage(parsed)
            bleQueue.async {
                self.secrets = parsed
                self.macSync.updateAuthKey(aesCtrKeyHex: parsed.aesCtrKeyHex)
                self.appendLog("CFG", "已导入设备密钥 (ID=\(parsed.deviceIDHex))")
                DispatchQueue.main.async {
                    self.secretsLoaded = true
                    self.deviceIDText = parsed.deviceIDHex
                }
                if let p = self.peripheral, p.state == .connected, self.handshakeStep != .ready {
                    self.beginProtocolHandshake(on: p)
                }
            }
            return .success(parsed)
        } catch {
            return .failure(error)
        }
    }

    func clearImportedSecrets() {
        BeeSecrets.clearLocalStorage()
        let fallback = BeeSecrets.loadBundled()
        bleQueue.async {
            self.secrets = fallback
            self.macSync.updateAuthKey(aesCtrKeyHex: fallback?.aesCtrKeyHex)
            let loaded = fallback?.aesCtrKey != nil && fallback?.sealedToken != nil
            self.appendLog("CFG", loaded ? "已清除导入密钥（回退至内置密钥）" : "已清除本地设备密钥")
            DispatchQueue.main.async {
                self.secretsLoaded = loaded
                self.deviceIDText = fallback?.deviceIDHex ?? "未加载密钥"
            }
        }
    }

    func markHighlightNow(source: String = "manual_button") {
        bleQueue.async {
            self.recordHighlightBookmarkOnQueue(source: source)
        }
    }

    func startMeeting(source: String = "manual_button") {
        bleQueue.async {
            self.startMeetingOnQueue(source: source)
        }
    }

    func toggleMeetingPause(source: String = "manual_button") {
        bleQueue.async {
            guard let draft = self.internalActiveMeeting else { return }
            if draft.isPaused {
                self.resumeMeetingOnQueue(source: source)
            } else {
                self.pauseMeetingOnQueue(source: source)
            }
        }
    }

    func endMeeting(source: String = "manual_button") {
        bleQueue.async {
            self.endMeetingOnQueue(source: source)
        }
    }

    private func persistActiveMeetingOnQueue(_ draft: ActiveMeetingDraft?) {
        self.internalActiveMeeting = draft
        let defaults = UserDefaults.standard
        if let draft, let encoded = try? JSONEncoder().encode(draft) {
            defaults.set(encoded, forKey: Self.keyActiveMeetingDraftJSON)
        } else {
            defaults.removeObject(forKey: Self.keyActiveMeetingDraftJSON)
            defaults.removeObject(forKey: Self.keyActiveMeetingStartEpochMs)
        }
        DispatchQueue.main.async {
            self.activeMeeting = draft
        }
    }

    private func startMeetingOnQueue(source: String) {
        if internalActiveMeeting != nil { return }
        // Seal any pre-meeting daily recording chunk and clear pre-roll so pre-meeting
        // audio stays outside the meeting card and the meeting starts on a clean slice.
        if self.writer.hasOpenSegment && !self.internalVoiceMemoActive {
            self.flushSegmentAndRefreshUI(reason: "开始会议切段")
        }
        self.writer.clearPreRollBuffer()

        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let draft = ActiveMeetingDraft(
            startedAtEpochMs: nowMs,
            completedSegments: [],
            currentSegmentStartEpochMs: nowMs,
            source: source
        )
        persistActiveMeetingOnQueue(draft)
        self.appendLog("MEETING", "开始会议标记 (\(source))，已锁定录音防误触")
        if !self.internalDesiredRecording {
            self.setDesiredRecordingOnQueue(true, source: "开始会议自动恢复录音")
        }
    }

    private func pauseMeetingOnQueue(source: String) {
        guard var draft = self.internalActiveMeeting, let segStartMs = draft.currentSegmentStartEpochMs else { return }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        if nowMs > segStartMs + 500 {
            draft.completedSegments.append(BeeMeetingSegment(startEpochMs: segStartMs, endEpochMs: nowMs))
        }
        draft.currentSegmentStartEpochMs = nil
        persistActiveMeetingOnQueue(draft)
        if self.writer.hasOpenSegment && !self.internalVoiceMemoActive {
            self.flushSegmentAndRefreshUI(reason: "暂停会议切段")
        }
        self.writer.clearPreRollBuffer()
        let durText = AdtsDurationCalculator.formatTime(draft.completedDurationSeconds)
        self.appendLog("MEETING", "暂停会议 (\(source))，累计有效 \(durText)（底层底稿继续留存）")
    }

    private func resumeMeetingOnQueue(source: String) {
        guard var draft = self.internalActiveMeeting, draft.isPaused else { return }
        if self.writer.hasOpenSegment && !self.internalVoiceMemoActive {
            self.flushSegmentAndRefreshUI(reason: "继续会议切段")
        }
        self.writer.clearPreRollBuffer()
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        draft.currentSegmentStartEpochMs = nowMs
        persistActiveMeetingOnQueue(draft)
        self.appendLog("MEETING", "继续会议 (\(source))，重新锁定录音防误触")
        if !self.internalDesiredRecording {
            self.setDesiredRecordingOnQueue(true, source: "继续会议自动恢复录音")
        }
    }

    @discardableResult
    private func endMeetingOnQueue(source: String) -> BeeMeeting? {
        guard var draft = self.internalActiveMeeting else { return nil }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        if let segStartMs = draft.currentSegmentStartEpochMs {
            let safeEnd = max(nowMs, segStartMs + 1000)
            draft.completedSegments.append(BeeMeetingSegment(startEpochMs: segStartMs, endEpochMs: safeEnd))
        }
        persistActiveMeetingOnQueue(nil)

        // Seal current active audio chunk FIRST so we know whether the meeting has any valid audio slice.
        let activeBeforeClose = self.writer.activeURL
        var finishedURL: URL? = nil
        var discardedURL: URL? = nil
        if self.writer.hasOpenSegment && !self.internalVoiceMemoActive {
            let finished = self.writer.closeCurrentSegment()
            if let finished {
                self.commitLiveWaveformForSealedFileOnQueue(url: finished, keptFraction: self.writer.lastClosedKeptFraction)
                finishedURL = finished
            } else if let discarded = activeBeforeClose {
                discardedURL = discarded
            }
            self.resetLiveWaveformAccumulatorOnQueue()
            self.writer.clearPreRollBuffer()
        } else {
            self.writer.clearPreRollBuffer()
        }

        guard !draft.completedSegments.isEmpty else {
            self.appendLog("MEETING", "结束会议标记（无有效会议时长，已忽略）")
            if let finishedURL {
                self.upsertSegmentInCatalogAsync(url: finishedURL, syncReason: nil, applyActiveTelemetry: self.currentActiveTelemetryTuple())
            } else if let discardedURL {
                self.publishActiveTelemetryOnQueue()
                self.removeSegmentFromCatalogAsync(url: discardedURL)
            }
            return nil
        }

        let candidate = BeeMeeting.make(segments: draft.completedSegments, source: draft.source)
        let hasValidAudio = RecordingSegmentWriter.hasAnyOverlappingSegment(
            for: candidate,
            recordingsRoot: self.writer.recordingsRoot,
            activeFileName: self.writer.activeFileName
        )

        guard hasValidAudio else {
            self.appendLog("MEETING", "结束会议标记（时间窗内无有效录音切片，已自动取消）")
            if let finishedURL {
                self.upsertSegmentInCatalogAsync(url: finishedURL, syncReason: "会议结束同步", applyActiveTelemetry: self.currentActiveTelemetryTuple())
            } else if let discardedURL {
                self.publishActiveTelemetryOnQueue()
                self.removeSegmentFromCatalogAsync(url: discardedURL)
            }
            return nil
        }

        self.meetingStore.append(candidate)
        let allMeetings = self.meetingStore.loadAll()
        let pauseNote = candidate.pauseCount > 0 ? "，含 \(candidate.pauseCount) 次暂停" : ""
        self.appendLog("MEETING", "结束会议标记 -> \(candidate.formattedStartTime)-\(candidate.formattedEndTime) (有效 \(candidate.formattedDuration)\(pauseNote))")
        DispatchQueue.main.async {
            self.meetings = allMeetings
        }

        if let finishedURL {
            self.appendLog("FILE", "会议结束封存当前段 -> \(finishedURL.lastPathComponent)")
            self.upsertSegmentInCatalogAsync(
                url: finishedURL,
                syncReason: "会议结束同步",
                applyActiveTelemetry: self.currentActiveTelemetryTuple()
            )
            return candidate
        } else if let discardedURL {
            self.publishActiveTelemetryOnQueue()
            self.removeSegmentFromCatalogAsync(url: discardedURL)
        }
        self.triggerLanSync(reason: "会议结束同步", isManual: false)
        return candidate
    }

    func deleteMeeting(id: String) {
        bleQueue.async {
            guard let removed = self.meetingStore.delete(id: id) else { return }
            self.appendLog("MEETING", "已删除会议标记 \(removed.formattedStartTime)-\(removed.formattedEndTime)")
            DispatchQueue.main.async {
                self.meetings.removeAll { $0.id == id }
            }
            self.triggerLanSync(reason: "会议删除同步", isManual: false)
        }
    }

    func setMacManualHost(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(trimmed, forKey: Self.keyMacManualHost)
        UserDefaults.standard.set(true, forKey: Self.keyMacManualHostInitialized)
        DispatchQueue.main.async { self.macManualHost = trimmed }
        macSync.setManualHost(trimmed)
        appendLog("CFG", "Mac 备用地址 -> \(trimmed.isEmpty ? "自动发现" : trimmed)")
    }

    func syncToMacNow(reason: String = "手动同步", isManual: Bool = true) {
        if isManual {
            DispatchQueue.main.async {
                self.clearManualFeedbackWorkItem?.cancel()
                self.macManualSyncFeedback = nil
            }
        }
        triggerLanSync(reason: reason, isManual: isManual, triggerMinutesAfterSync: false)
    }

    func triggerMacMinutesNow() {
        DispatchQueue.main.async {
            self.clearManualFeedbackWorkItem?.cancel()
            self.macManualSyncFeedback = nil
        }
        bleQueue.async {
            let activeBeforeClose = self.writer.activeURL
            let finished = self.writer.closeCurrentSegment()
            if let finished {
                self.commitLiveWaveformForSealedFileOnQueue(url: finished, keptFraction: self.writer.lastClosedKeptFraction)
            }
            self.resetLiveWaveformAccumulatorOnQueue()
            if let finished {
                self.appendLog("FILE", "生成纪要前封存当前段 -> \(finished.lastPathComponent)")
                let activeSnap = self.currentActiveTelemetryTuple()
                self.upsertSegmentInCatalogAsync(
                    url: finished,
                    syncReason: nil,
                    applyActiveTelemetry: activeSnap
                )
            } else if let discarded = activeBeforeClose {
                self.publishActiveTelemetryOnQueue()
                self.removeSegmentFromCatalogAsync(url: discarded)
            }
            self.triggerLanSync(reason: "一键生成纪要", isManual: true, triggerMinutesAfterSync: true)
        }
    }

    func deleteBookmark(epochMs: Int64) {
        bleQueue.async {
            guard let removed = self.bookmarkStore.delete(epochMs: epochMs) else { return }
            let count = self.bookmarkStore.todayCount()
            self.appendLog("MARK", "已删除重点时间戳 ts=\(removed.ts)")
            DispatchQueue.main.async {
                self.bookmarks.removeAll { $0.epochMs == epochMs }
                self.todayBookmarkCount = count
            }
            self.triggerLanSync(reason: "重点删除同步", isManual: false)
        }
    }

    struct SegmentBookmarkMarker: Identifiable, Hashable {
        let id: Int64
        let offsetSeconds: TimeInterval
        let wallClockText: String
    }

    private static let markerTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// Returns all exact point-in-time highlight markers belonging to a recording slice.
    func bookmarkMarkers(for segment: RecordedSegment, effectiveDuration: TimeInterval? = nil) -> [SegmentBookmarkMarker] {
        let startEpoch = segment.createdAt.timeIntervalSince1970
        let dur = max(effectiveDuration ?? segment.durationSeconds, 0)
        let endEpoch = startEpoch + dur + 1.0

        var out: [SegmentBookmarkMarker] = []
        for bm in bookmarks {
            let bmEpoch = Double(bm.epochMs) / 1000.0
            let matchesFile = (bm.activeFile == segment.fileName)
            let matchesTime = (bmEpoch >= startEpoch - 0.5 && bmEpoch <= endEpoch)
            if matchesFile || matchesTime {
                let rawOffset = bm.audioOffsetSeconds ?? max(0, bmEpoch - startEpoch)
                let safeMax = dur > 0.2 ? (dur - 0.1) : dur
                let clamped = dur > 0 ? min(max(0, rawOffset), safeMax) : max(0, rawOffset)
                out.append(SegmentBookmarkMarker(
                    id: bm.epochMs,
                    offsetSeconds: clamped,
                    wallClockText: Self.markerTimeFmt.string(from: Date(timeIntervalSince1970: bmEpoch))
                ))
            }
        }
        return out
    }

    /// Returns the chronologically next slice to seamlessly continue playback into
    /// (same meeting or contiguous within <= 3 minutes; voice memos never auto-chain).
    func nextContiguousSegment(after segment: RecordedSegment) -> RecordedSegment? {
        guard !segment.isVoiceMemo else { return nil }
        let dayOrdered = segments
            .filter { $0.dateFolder == segment.dateFolder && !$0.isVoiceMemo && $0.fileName != activeRecordingFileName }
            .sorted { $0.createdAt < $1.createdAt }
        guard let idx = dayOrdered.firstIndex(where: { $0.fileName == segment.fileName }),
              idx + 1 < dayOrdered.count else {
            return nil
        }
        let next = dayOrdered[idx + 1]
        if let mtg = meetings.first(where: { $0.overlaps(segment: segment) }),
           mtg.overlaps(segment: next) {
            return next
        }
        let curEnd = segment.createdAt.addingTimeInterval(max(segment.durationSeconds, 0))
        let gap = next.createdAt.timeIntervalSince(curEnd)
        if gap >= -10 && gap <= 180 {
            return next
        }
        return nil
    }

    // MARK: - Settings Setters

    func setSinglePressMuteEnabled(_ enabled: Bool) {
        bleQueue.async {
            self.internalSinglePressMuteEnabled = enabled
            UserDefaults.standard.set(enabled, forKey: Self.keySinglePressMuteEnabled)
            self.appendLog("CFG", "机身单击录音/静音 -> \(enabled ? "启用" : "禁用（防误触锁定）")")
            DispatchQueue.main.async { self.singlePressMuteEnabled = enabled }
        }
    }

    func setDoublePressAction(_ action: BeeButtonAction) {
        bleQueue.async {
            self.internalDoublePressAction = action
            UserDefaults.standard.set(action.rawValue, forKey: Self.keyDoublePressAction)
            self.appendLog("CFG", "机身双击动作 -> \(action.title)")
            if action == .toggleMeeting {
                self.requestNotificationPermissionIfNeeded()
            }
            DispatchQueue.main.async { self.doublePressAction = action }
        }
    }

    func setHoldAction(_ action: BeeButtonAction) {
        bleQueue.async {
            self.internalHoldAction = action
            UserDefaults.standard.set(action.rawValue, forKey: Self.keyHoldAction)
            self.appendLog("CFG", "机身长按动作 -> \(action.title)")
            if action == .toggleMeeting {
                self.requestNotificationPermissionIfNeeded()
            }
            DispatchQueue.main.async { self.holdAction = action }
        }
    }

    func setSilenceSealSeconds(_ seconds: Int) {
        bleQueue.async {
            self.internalSilenceSealSeconds = TimeInterval(seconds)
            UserDefaults.standard.set(seconds, forKey: Self.keySilenceSealSeconds)
            self.writer.onSilenceThresholdChanged(newThreshold: TimeInterval(seconds))
            if seconds > 0 {
                self.speechVAD.reset(preserveNoiseFloor: true)
            }
            let desc = seconds > 0 ? "\(seconds)秒（人声检测）" : "关闭（连续录盘）"
            self.appendLog("CFG", "静音切段 -> \(desc)")
            let standby = self.computeVoiceGateStandbyOnQueue()
            let silentSec = self.computeSilenceElapsedOnQueue()
            DispatchQueue.main.async {
                self.silenceSealSeconds = seconds
                self.telemetry.silenceThresholdSeconds = seconds
                self.telemetry.isVoiceGateStandby = standby
                self.telemetry.silenceElapsedSeconds = silentSec
            }
        }
    }

    func setDisconnectAlertMinutes(_ minutes: Int) {
        bleQueue.async {
            self.internalDisconnectAlertMinutes = minutes
            UserDefaults.standard.set(minutes, forKey: Self.keyDisconnectAlertMinutes)
            let desc = minutes > 0 ? "\(minutes)分钟" : "关闭"
            self.appendLog("CFG", "断连提醒阈值 -> \(desc)")
            if minutes > 0 {
                self.requestNotificationPermissionIfNeeded()
            } else {
                self.cancelDisconnectAlert()
            }
            DispatchQueue.main.async { self.disconnectAlertMinutes = minutes }
        }
    }

    func queryAudioBitrate() {
        bleQueue.async {
            guard let p = self.peripheral, p.state == .connected, let ctrl = self.controlChar else { return }
            p.writeValue(BeeProtocol.reqGetBitrate(), for: ctrl, type: .withResponse)
        }
    }

    func setAudioBitrate(_ bps: Int) {
        let clamped = min(max(bps, 4000), 64000)
        DispatchQueue.main.async {
            if self.audioBitrate != clamped {
                self.audioBitrate = clamped
            }
        }
        bleQueue.async {
            self.preferredAudioBitrate = clamped
            UserDefaults.standard.set(clamped, forKey: Self.keyPreferredAudioBitrate)
            guard let p = self.peripheral, p.state == .connected, let ctrl = self.controlChar else {
                self.appendLog("AUDIO", "已预设录音码率 -> \(clamped / 1000) kbps（连接后生效）")
                return
            }
            // Seal the ongoing segment cleanly before changing encoder bitrate so no single file
            // mixes two bitrates or captures mid-reconfig glitch frames.
            if self.writer.hasActiveCapture {
                self.flushSegmentAndRefreshUI(reason: "切换码率自动切段")
            }
            self.reassembler.reset(warmupFrames: 3)
            self.adtsDecoder.reset()
            self.speechVAD.reset(preserveNoiseFloor: true)
            self.writer.clearPreRollBuffer()
            self.appendLog("AUDIO", "设置录音码率 -> \(clamped / 1000) kbps")
            p.writeValue(BeeProtocol.reqSetBitrate(clamped), for: ctrl, type: .withResponse)
            self.bleQueue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, let p = self.peripheral, p.state == .connected, let c = self.controlChar else { return }
                p.writeValue(BeeProtocol.reqGetBitrate(), for: c, type: .withResponse)
            }
        }
    }

    func queryLedBrightness() {
        bleQueue.async {
            guard let p = self.peripheral, p.state == .connected, let ctrl = self.controlChar else { return }
            p.writeValue(BeeProtocol.reqGetBrightness(), for: ctrl, type: .withResponse)
        }
    }

    func setLedBrightness(_ value: Int, immediate: Bool = false) {
        let clamped = min(max(value, 0), 100)
        DispatchQueue.main.async {
            if self.ledBrightness != clamped {
                self.ledBrightness = clamped
            }
        }
        bleQueue.async {
            self.preferredLedBrightness = clamped
            UserDefaults.standard.set(clamped, forKey: Self.keyPreferredLedBrightness)
            self.brightnessSendWorkItem?.cancel()

            let sendBlock = DispatchWorkItem { [weak self] in
                guard let self,
                      let p = self.peripheral, p.state == .connected,
                      let ctrl = self.controlChar else {
                    return
                }
                p.writeValue(BeeProtocol.reqSetBrightness(clamped), for: ctrl, type: .withResponse)
                if immediate {
                    self.appendLog("LED", "设置指示灯亮度 -> \(clamped)%")
                    self.bleQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        guard let self, let p = self.peripheral, p.state == .connected, let c = self.controlChar else { return }
                        p.writeValue(BeeProtocol.reqGetBrightness(), for: c, type: .withResponse)
                    }
                }
            }
            self.brightnessSendWorkItem = sendBlock
            if immediate {
                sendBlock.perform()
            } else {
                self.bleQueue.asyncAfter(deadline: .now() + 0.08, execute: sendBlock)
            }
        }
    }

    // MARK: - Public Controls

    func onAppBecameActive() {
        bleQueue.async {
            self.scheduleFullSegmentRescan(syncReasonAfterScan: "前台回醒同步")
            self.evaluateNightSleepScheduleOnQueue(now: Date())
            guard let p = self.peripheral, p.state == .connected, self.handshakeStep == .ready else {
                return
            }
            self.sendHealthProbe(on: p, includeBattery: true, reason: "前台回醒探活")
        }
    }

    func probeNow() {
        bleQueue.async {
            guard let p = self.peripheral, p.state == .connected else {
                self.appendLog("WARN", "设备未连接，尝试触发重连")
                self.reconnectNow()
                return
            }
            self.forceLogNextBatteryReading = true
            self.sendHealthProbe(on: p, includeBattery: true, reason: "手动探活与刷新电量")
        }
    }

    // MARK: - Recording Schedule (Positive Plan: Record Inside Schedule, Hardware MUTE Outside)

    static func formatMinuteOfDay(_ minute: Int) -> String {
        let clamped = ((minute % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func isoWeekday(from date: Date, calendar: Calendar = .current) -> Int {
        let w = calendar.component(.weekday, from: date)
        return w == 1 ? 7 : (w - 1) // 1=Mon ... 7=Sun
    }

    static func weekdayShortName(_ isoWeekday: Int) -> String {
        switch isoWeekday {
        case 1: return "一"
        case 2: return "二"
        case 3: return "三"
        case 4: return "四"
        case 5: return "五"
        case 6: return "六"
        case 7: return "日"
        default: return ""
        }
    }

    static func weekdaysFromBitmask(_ mask: Int) -> Set<Int> {
        var result: Set<Int> = []
        for day in 1...7 where (mask & (1 << (day - 1))) != 0 {
            result.insert(day)
        }
        return result
    }

    static func bitmaskFromWeekdays(_ days: Set<Int>) -> Int {
        var mask = 0
        for day in 1...7 where days.contains(day) {
            mask |= (1 << (day - 1))
        }
        return mask
    }

    static func formatRecordWeekdaysSummary(_ days: Set<Int>) -> String {
        let valid = days.filter { (1...7).contains($0) }
        if valid.count == 7 { return "每天" }
        if valid == Set(1...5) { return "工作日" }
        if valid == Set([6, 7]) { return "周末" }
        if valid.isEmpty { return "未选（全休眠）" }
        let joined = valid.sorted().map { weekdayShortName($0) }.joined(separator: "、")
        return "周\(joined)"
    }

    static func formatRecordTimeRange(startMinute: Int, endMinute: Int) -> String {
        if startMinute == endMinute {
            return "全天 24 小时"
        }
        if startMinute > endMinute && endMinute > 0 {
            return "\(formatMinuteOfDay(startMinute))–次日 \(formatMinuteOfDay(endMinute))"
        }
        return "\(formatMinuteOfDay(startMinute))–\(formatMinuteOfDay(endMinute))"
    }

    static func recordScheduleSleepStatusLabel(
        startMinute: Int,
        endMinute: Int,
        recordWeekdays: Set<Int>,
        now: Date = Date()
    ) -> String {
        let valid = recordWeekdays.filter { (1...7).contains($0) }
        guard !valid.isEmpty else { return "计划休眠 · 未选录音日" }

        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: now)
        let curMin = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let startOfToday = cal.startOfDay(for: now)
        let wakeMin = (startMinute == endMinute) ? 0 : startMinute

        for dayOffset in 0...7 {
            guard let targetDate = cal.date(byAdding: .day, value: dayOffset, to: startOfToday) else { continue }
            let wd = isoWeekday(from: targetDate, calendar: cal)
            guard valid.contains(wd) else { continue }
            if dayOffset == 0 && wakeMin <= curMin { continue }

            let timeStr = formatMinuteOfDay(wakeMin)
            let withinNext24Hours = (dayOffset == 0) || (dayOffset == 1 && wakeMin <= curMin)
            if withinNext24Hours {
                return "计划休眠 · \(timeStr) 恢复"
            } else {
                return "计划休眠 · 周\(weekdayShortName(wd)) \(timeStr) 恢复"
            }
        }
        return "计划休眠中"
    }

    func setRecordScheduleEnabled(_ enabled: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.internalRecordScheduleEnabled = enabled
            UserDefaults.standard.set(enabled, forKey: Self.keyNightSleepEnabled)
            if enabled {
                // Allow immediate evaluation if enabled outside the chosen recording window
                self.internalNightSleepHandledWindowKey = ""
                UserDefaults.standard.set("", forKey: Self.keyNightSleepHandledWindowKey)
                self.appendLog("SLEEP", "已开启按计划自动录音（\(Self.formatRecordWeekdaysSummary(self.internalRecordScheduleWeekdays)) \(Self.formatRecordTimeRange(startMinute: self.internalRecordScheduleStartMinute, endMinute: self.internalRecordScheduleEndMinute))）")
            } else {
                self.internalNightSleepActiveBySchedule = false
                self.internalNightSleepHandledWindowKey = ""
                UserDefaults.standard.set(false, forKey: Self.keyNightSleepActiveBySchedule)
                UserDefaults.standard.set("", forKey: Self.keyNightSleepHandledWindowKey)
                self.appendLog("SLEEP", "已关闭按计划自动录音")
            }
            let inSleep = enabled && self.internalNightSleepActiveBySchedule && !self.internalDesiredRecording
            DispatchQueue.main.async {
                self.recordScheduleEnabled = enabled
                self.isInNightSleep = inSleep
            }
            self.evaluateNightSleepScheduleOnQueue(now: Date())
        }
    }

    func setRecordScheduleTime(startMinute: Int, endMinute: Int) {
        let s = min(max(startMinute, 0), 1439)
        let e = min(max(endMinute, 0), 1439)
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.internalRecordScheduleStartMinute = s
            self.internalRecordScheduleEndMinute = e
            self.internalNightSleepHandledWindowKey = ""
            let defaults = UserDefaults.standard
            defaults.set(s, forKey: Self.keyRecordScheduleStartMinute)
            defaults.set(e, forKey: Self.keyRecordScheduleEndMinute)
            defaults.set("", forKey: Self.keyNightSleepHandledWindowKey)
            self.appendLog("SLEEP", "更新录音时段 -> \(Self.formatRecordTimeRange(startMinute: s, endMinute: e))")
            DispatchQueue.main.async {
                self.recordScheduleStartMinute = s
                self.recordScheduleEndMinute = e
            }
            if self.internalRecordScheduleEnabled {
                self.evaluateNightSleepScheduleOnQueue(now: Date())
            }
        }
    }

    func toggleRecordScheduleWeekday(_ isoWeekday: Int) {
        guard (1...7).contains(isoWeekday) else { return }
        bleQueue.async { [weak self] in
            guard let self else { return }
            var next = self.internalRecordScheduleWeekdays
            if next.contains(isoWeekday) {
                next.remove(isoWeekday)
            } else {
                next.insert(isoWeekday)
            }
            self.internalRecordScheduleWeekdays = next
            self.internalNightSleepHandledWindowKey = ""
            let defaults = UserDefaults.standard
            defaults.set(Self.bitmaskFromWeekdays(next), forKey: Self.keyNightSleepRecordWeekdays)
            defaults.set("", forKey: Self.keyNightSleepHandledWindowKey)
            self.appendLog("SLEEP", "更新录音日 -> \(Self.formatRecordWeekdaysSummary(next))")
            DispatchQueue.main.async {
                self.recordScheduleWeekdays = next
            }
            if self.internalRecordScheduleEnabled {
                self.evaluateNightSleepScheduleOnQueue(now: Date())
            }
        }
    }

    private static let sleepDayKeyFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func isInsideRecordSchedule(at now: Date) -> Bool {
        let start = internalRecordScheduleStartMinute
        let end = internalRecordScheduleEndMinute
        let days = internalRecordScheduleWeekdays
        guard !days.isEmpty else { return false }

        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: now)
        let curMin = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let todayWd = Self.isoWeekday(from: now, calendar: cal)

        if start == end {
            return days.contains(todayWd)
        } else if start < end {
            return days.contains(todayWd) && curMin >= start && curMin < end
        } else {
            // start > end: covers both [start, 24:00) (when end == 0) and cross-midnight [start, nextDay end)
            if curMin >= start {
                return days.contains(todayWd)
            } else if curMin < end {
                let yest = cal.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
                let yestWd = Self.isoWeekday(from: yest, calendar: cal)
                return days.contains(yestWd)
            }
            return false
        }
    }

    private func activeNightSleepWindowKey(at now: Date) -> String? {
        if isInsideRecordSchedule(at: now) {
            return nil
        }

        let start = internalRecordScheduleStartMinute
        let end = internalRecordScheduleEndMinute
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: now)
        let curMin = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let todayStr = Self.sleepDayKeyFmt.string(from: now)
        let yest = cal.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        let yestStr = Self.sleepDayKeyFmt.string(from: yest)

        if start == end {
            return "dayoff:\(todayStr)"
        } else if start < end {
            if curMin >= end {
                return "night:\(todayStr)@\(end)-\(start)"
            } else if curMin < start {
                return "night:\(yestStr)@\(end)-\(start)"
            } else {
                return "dayoff:\(todayStr)"
            }
        } else {
            if curMin >= end && curMin < start {
                return "night:\(todayStr)@\(end)-\(start)"
            } else if curMin >= start {
                return "dayoff:\(todayStr)"
            } else {
                return "dayoff:\(yestStr)"
            }
        }
    }

    private func evaluateNightSleepScheduleOnQueue(now: Date) {
        guard internalRecordScheduleEnabled else {
            if internalNightSleepActiveBySchedule {
                internalNightSleepActiveBySchedule = false
                UserDefaults.standard.set(false, forKey: Self.keyNightSleepActiveBySchedule)
                DispatchQueue.main.async { self.isInNightSleep = false }
            }
            return
        }

        if let windowKey = activeNightSleepWindowKey(at: now) {
            if internalNightSleepHandledWindowKey != windowKey {
                // Never interrupt an ongoing meeting or voice memo; defer until it ends.
                guard !internalIsMeetingActivelyRecording && !internalVoiceMemoActive else { return }
                internalNightSleepHandledWindowKey = windowKey
                UserDefaults.standard.set(windowKey, forKey: Self.keyNightSleepHandledWindowKey)

                if internalDesiredRecording {
                    internalNightSleepActiveBySchedule = true
                    UserDefaults.standard.set(true, forKey: Self.keyNightSleepActiveBySchedule)
                    let isDayOff = windowKey.hasPrefix("dayoff:")
                    if isDayOff {
                        appendLog("SLEEP", "进入计划休眠（非录音日），切入硬件静音（不录音、不传流）")
                    } else {
                        appendLog("SLEEP", "进入计划休眠（当前不在录音时段 \(Self.formatRecordTimeRange(startMinute: internalRecordScheduleStartMinute, endMinute: internalRecordScheduleEndMinute))），切入硬件静音（不录音、不传流）")
                    }
                    setDesiredRecordingOnQueue(false, source: "计划休眠")
                    DispatchQueue.main.async { self.isInNightSleep = true }
                } else if internalNightSleepActiveBySchedule {
                    // Carry scheduled sleep across adjacent night <-> day-off windows so next recording day still auto-wakes.
                    DispatchQueue.main.async { self.isInNightSleep = true }
                } else {
                    internalNightSleepActiveBySchedule = false
                    UserDefaults.standard.set(false, forKey: Self.keyNightSleepActiveBySchedule)
                    DispatchQueue.main.async { self.isInNightSleep = false }
                }
            }
        } else {
            if internalNightSleepActiveBySchedule {
                internalNightSleepActiveBySchedule = false
                UserDefaults.standard.set(false, forKey: Self.keyNightSleepActiveBySchedule)
                DispatchQueue.main.async { self.isInNightSleep = false }
                if !internalDesiredRecording {
                    appendLog("SLEEP", "进入录音计划时段，自动恢复录音")
                    setDesiredRecordingOnQueue(true, source: "录音计划恢复")
                }
            }
        }
    }

    func startScanAndPair() {
        bleQueue.async {
            guard self.centralManager.state == .poweredOn else {
                self.appendLog("WARN", "蓝牙未开启，无法扫描")
                return
            }
            self.internalAutoReconnect = true
            UserDefaults.standard.set(true, forKey: Self.keyAutoReconnect)

            if let p = self.peripheral {
                self.centralManager.cancelPeripheralConnection(p)
                self.peripheral = nil
            }
            self.controlChar = nil
            self.audioChar = nil
            self.handshakeStep = .none
            self.cancelHandshakeTimeout()
            self.pendingHeartbeatSentAt = nil

            self.appendLog("SCAN", "开始扫描 Bee Frontier（请确保在系统蓝牙忽略旧记录并按 5 下蓝绿闪）")
            self.centralManager.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
            DispatchQueue.main.async {
                self.isScanning = true
                self.autoReconnect = true
                self.phase = .scanning
            }
        }
    }

    func stopScan() {
        bleQueue.async {
            self.centralManager.stopScan()
            DispatchQueue.main.async {
                self.isScanning = false
                if self.peripheral == nil {
                    self.phase = .idle
                }
            }
        }
    }

    func reconnectNow() {
        bleQueue.async {
            guard self.centralManager.state == .poweredOn else {
                self.appendLog("WARN", "蓝牙未就绪，无法重连")
                return
            }
            self.internalAutoReconnect = true
            UserDefaults.standard.set(true, forKey: Self.keyAutoReconnect)
            DispatchQueue.main.async { self.autoReconnect = true }

            if let p = self.peripheral {
                if p.state == .connected {
                    self.appendLog("BLE", "设备已连接，重新同步握手状态")
                    self.startDiscoveryOrHandshake(for: p)
                } else {
                    self.armPersistentConnect(to: p, reason: "手动触发重连")
                }
                return
            }

            if let saved = self.retrieveSavedPeripheral() {
                self.peripheral = saved
                saved.delegate = self
                self.armPersistentConnect(to: saved, reason: "从已保存 UUID 恢复连接")
            } else {
                self.startScanAndPair()
            }
        }
    }

    func toggleDesiredRecording() {
        bleQueue.async {
            self.toggleDesiredRecordingOnQueue(source: "屏幕操作")
        }
    }

    struct ShortcutRecordingOutcome {
        let isRecording: Bool
        let changed: Bool
        let isConnected: Bool
        let dialogMessage: String
    }

    /// Background-safe entry point for iOS Shortcuts / Action Button / Control Center App Intents.
    func applyShortcutRecording(target: Bool?) async -> ShortcutRecordingOutcome {
        // If cold-launched in background by Shortcuts, give CoreBluetooth a brief window to restore/connect.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            let isReady: Bool = await withCheckedContinuation { cont in
                bleQueue.async {
                    let ready = (self.peripheral?.state == .connected && self.controlChar != nil && self.handshakeStep == .ready)
                    if !ready && self.centralManager.state == .poweredOn && self.peripheral == nil && self.internalAutoReconnect {
                        if let saved = self.retrieveSavedPeripheral() {
                            self.armPersistentConnect(to: saved, reason: "快捷指令唤醒回连")
                        }
                    }
                    cont.resume(returning: ready)
                }
            }
            if isReady { break }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        let actionResult: (targetState: Bool, changed: Bool, connected: Bool) = await withCheckedContinuation { cont in
            bleQueue.async {
                let next = target ?? !self.internalDesiredRecording
                let changed = (next != self.internalDesiredRecording)
                let connected = (self.peripheral?.state == .connected && self.controlChar != nil)

                if changed {
                    self.setDesiredRecordingOnQueue(next, source: "快捷指令")
                } else if connected, let p = self.peripheral, let ctrl = self.controlChar {
                    // Re-assert hardware state in case hardware drifted while app was suspended.
                    self.lastAppStateWriteAt = Date()
                    p.writeValue(BeeProtocol.reqSetDeviceState(next ? .recording : .mute), for: ctrl, type: .withResponse)
                    p.writeValue(BeeProtocol.reqGetDeviceState(), for: ctrl, type: .withResponse)
                }
                cont.resume(returning: (next, changed, connected))
            }
        }

        // Wait briefly so BLE command transmits (and mute tail-seal completes) before iOS suspends the intent.
        if actionResult.connected {
            let waitNs: UInt64 = (!actionResult.targetState && actionResult.changed) ? 750_000_000 : 180_000_000
            try? await Task.sleep(nanoseconds: waitNs)
        }

        let msg: String
        if actionResult.connected {
            if actionResult.changed {
                msg = actionResult.targetState ? "Bee 已开始录音" : "Bee 已停止录音"
            } else {
                msg = actionResult.targetState ? "Bee 已在录音中" : "Bee 已处于停止状态"
            }
        } else {
            msg = actionResult.targetState
                ? "已设为开始录音，连上 Bee 后自动生效"
                : "已设为停止录音，连上 Bee 后自动生效"
        }

        return ShortcutRecordingOutcome(
            isRecording: actionResult.targetState,
            changed: actionResult.changed,
            isConnected: actionResult.connected,
            dialogMessage: msg
        )
    }

    func markHighlightFromShortcut() async -> String {
        await withCheckedContinuation { cont in
            bleQueue.async {
                self.recordHighlightBookmarkOnQueue(source: "shortcut")
                let count = self.bookmarkStore.todayCount()
                cont.resume(returning: "已标重点 · 今日第 \(count) 条")
            }
        }
    }

    func splitSegmentNow() {
        bleQueue.async {
            self.flushSegmentAndRefreshUI(reason: "手动切段保存")
        }
    }

    func toggleAutoReconnect() {
        bleQueue.async {
            let next = !self.internalAutoReconnect
            self.internalAutoReconnect = next
            UserDefaults.standard.set(next, forKey: Self.keyAutoReconnect)
            DispatchQueue.main.async { self.autoReconnect = next }

            if !next {
                self.appendLog("CTRL", "关闭后台自动重连并主动断开")
                self.cancelDisconnectAlert()
                self.flushSegmentAndRefreshUI(reason: "主动断开")
                if let p = self.peripheral {
                    self.centralManager.cancelPeripheralConnection(p)
                }
                DispatchQueue.main.async { self.phase = .idle }
            } else {
                self.appendLog("CTRL", "开启后台自动重连")
                self.reconnectNow()
            }
        }
    }

    func forgetSavedDevice() {
        bleQueue.async {
            self.centralManager.stopScan()
            self.cancelDisconnectAlert()
            self.flushSegmentAndRefreshUI(reason: "解绑设备")
            if let p = self.peripheral {
                self.centralManager.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.controlChar = nil
            self.audioChar = nil
            self.sessionNonce = nil
            self.handshakeStep = .none
            self.cancelHandshakeTimeout()
            self.pendingHeartbeatSentAt = nil
            self.internalVoiceMemoActive = false

            let defaults = UserDefaults.standard
            defaults.removeObject(forKey: Self.keyPeripheralUUID)
            defaults.removeObject(forKey: Self.keySessionNonceHex)
            self.appendLog("CTRL", "已清除本 App 绑定的 Bee 记录（如需重配，请在 iOS 设置→蓝牙里也忽略 Bee）")

            DispatchQueue.main.async {
                self.isScanning = false
                self.hasBondedPeripheral = false
                self.isRecordingVoiceMemo = false
                self.phase = .idle
                self.deviceStateText = "—"
                self.batteryPercent = nil
                self.batteryMillivolts = nil
                self.isCharging = false
            }
        }
    }

    func refreshSegments() {
        bleQueue.async {
            self.scheduleFullSegmentRescan(syncReasonAfterScan: nil)
        }
    }

    func deleteSegment(_ segment: RecordedSegment) {
        bleQueue.async {
            if let trashedURL = self.writer.moveToTrash(segment) {
                self.appendLog("TRASH", "移入回收站 -> \(trashedURL.lastPathComponent)")
            }
            self.publishActiveTelemetryOnQueue()
            let fileNameKey = segment.fileName
            self.segmentIOQueue.async {
                self.cachedSegmentsByFileName.removeValue(forKey: fileNameKey)
                let snapshot = self.cachedSegmentsByFileName.values.sorted { $0.createdAt > $1.createdAt }
                self.publishCatalogSnapshot(snapshot)
                let trashedItems = self.refreshTrashOnIOQueue()
                let changedMeetings = self.reconcileFinishedMeetingsOnIOQueue(
                    activeSegments: snapshot,
                    trashedSegments: trashedItems
                )
                if changedMeetings {
                    self.triggerLanSync(reason: "会议随切片移入回收站", isManual: false)
                }
            }
        }
    }

    func restoreTrashedSegment(_ item: TrashedSegment) {
        let recRoot = writer.recordingsRoot
        segmentIOQueue.async {
            if let restoredURL = RecordingSegmentWriter.restoreTrashedSegment(item, recordingsRoot: recRoot) {
                if let restoredSeg = RecordingSegmentWriter.buildSegment(at: restoredURL) {
                    let restoredMeetings = self.meetingStore.restoreMatching(segment: restoredSeg)
                    if !restoredMeetings.isEmpty {
                        let allMeetings = self.meetingStore.loadAll()
                        DispatchQueue.main.async { self.meetings = allMeetings }
                        self.bleQueue.async {
                            for m in restoredMeetings {
                                self.appendLog("TRASH", "已随切片恢复会议标记 -> \(m.formattedStartTime)-\(m.formattedEndTime)")
                            }
                        }
                    }
                }
                self.bleQueue.async {
                    self.appendLog("TRASH", "已从回收站恢复 -> \(restoredURL.lastPathComponent)")
                    self.upsertSegmentInCatalogAsync(url: restoredURL, syncReason: "回收站恢复")
                }
            }
            _ = self.refreshTrashOnIOQueue()
        }
    }

    func permanentlyDeleteTrashed(_ item: TrashedSegment) {
        segmentIOQueue.async {
            RecordingSegmentWriter.permanentlyDeleteTrashed(item)
            let remainingTrashed = self.refreshTrashOnIOQueue()
            let activeSnapshot = Array(self.cachedSegmentsByFileName.values)
            self.meetingStore.pruneTrashedMeetings(remainingTrashed: remainingTrashed, activeSegments: activeSnapshot)
            self.bleQueue.async {
                self.appendLog("TRASH", "已彻底删除 -> \(item.fileName)")
            }
        }
    }

    func emptyTrash() {
        let root = writer.trashRoot
        segmentIOQueue.async {
            RecordingSegmentWriter.emptyTrash(trashRoot: root)
            self.meetingStore.emptyTrash()
            self.bleQueue.async {
                self.appendLog("TRASH", "已清空回收站")
            }
            _ = self.refreshTrashOnIOQueue()
        }
    }

    private func refreshTrashAsync() {
        segmentIOQueue.async {
            _ = self.refreshTrashOnIOQueue()
        }
    }

    @discardableResult
    private func refreshTrashOnIOQueue() -> [TrashedSegment] {
        let items = RecordingSegmentWriter.scanTrashedSegmentsOnDisk(trashRoot: writer.trashRoot)
        DispatchQueue.main.async {
            if self.trashedSegments != items {
                self.trashedSegments = items
            }
        }
        return items
    }

    /// Reconciles finished meetings against live & trashed slices:
    /// - If a finished meeting has 0 active slices but >=1 trashed slice -> moves to `trashed_meetings.jsonl` (restorable!).
    /// - If it has 0 active AND 0 trashed slices -> removes the ghost meeting permanently.
    @discardableResult
    private func reconcileFinishedMeetingsOnIOQueue(
        activeSegments: [RecordedSegment],
        trashedSegments: [TrashedSegment]
    ) -> Bool {
        let currentMeetings = self.meetingStore.loadAll()
        guard !currentMeetings.isEmpty else { return false }

        var toTrashIDs = Set<String>()
        var toDeleteIDs = Set<String>()
        for m in currentMeetings {
            let hasActive = activeSegments.contains { m.overlaps(segment: $0) }
            if hasActive { continue }
            let hasTrashed = trashedSegments.contains { m.overlaps(trashed: $0) }
            if hasTrashed {
                toTrashIDs.insert(m.id)
            } else {
                toDeleteIDs.insert(m.id)
            }
        }
        guard !toTrashIDs.isEmpty || !toDeleteIDs.isEmpty else { return false }

        let moved = self.meetingStore.moveToTrash(ids: toTrashIDs)
        let purged = self.meetingStore.delete(ids: toDeleteIDs)
        let updated = self.meetingStore.loadAll()
        DispatchQueue.main.async {
            if self.meetings != updated {
                self.meetings = updated
            }
        }
        if !moved.isEmpty || !purged.isEmpty {
            self.bleQueue.async {
                for m in moved {
                    self.appendLog("MEETING", "会议无剩余切片，已随切片移入回收站 -> \(m.formattedStartTime)-\(m.formattedEndTime)")
                }
                for m in purged {
                    self.appendLog("MEETING", "已自动清理无录音空会议 -> \(m.formattedStartTime)-\(m.formattedEndTime)")
                }
            }
        }
        return true
    }

    // MARK: - Hold-to-Talk Voice Memo

    private func beginVoiceMemoOnQueue(on peripheral: CBPeripheral) {
        voiceMemoFinishWorkItem?.cancel()
        voiceMemoFinishWorkItem = nil

        if internalVoiceMemoActive { return }
        internalVoiceMemoActive = true
        voiceMemoStartedAt = Date()
        voiceMemoWasMutedBefore = !internalDesiredRecording

        let prevResult = writer.beginVoiceMemo()
        if let sealedPrev = prevResult.sealedPrevious {
            commitLiveWaveformForSealedFileOnQueue(url: sealedPrev, keptFraction: writer.lastClosedKeptFraction)
        }
        resetLiveWaveformAccumulatorOnQueue()
        preOpenFrameSubDbs.removeAll(keepingCapacity: true)
        appendLog("MEMO", "开始语音备忘（收音缓冲中）")
        if let sealedPrev = prevResult.sealedPrevious {
            upsertSegmentInCatalogAsync(url: sealedPrev, syncReason: "语音备忘切段", applyActiveTelemetry: (nil, "语音备忘", 0, 0, false, 0))
            DispatchQueue.main.async { self.isRecordingVoiceMemo = true }
        } else {
            DispatchQueue.main.async {
                self.isRecordingVoiceMemo = true
                self.activeRecordingFileName = nil
                self.telemetry.activeSegmentName = "语音备忘"
                self.telemetry.currentSegmentFrames = 0
                self.telemetry.currentSegmentBytes = 0
                self.telemetry.isVoiceGateStandby = false
                self.telemetry.silenceElapsedSeconds = 0
                self.telemetry.liveWaveformBars = []
            }
            if let discardedPrev = prevResult.discardedPrevious {
                removeSegmentFromCatalogAsync(url: discardedPrev)
            }
        }

        // If device was muted, temporarily switch to RECORDING while button is held
        if voiceMemoWasMutedBefore, let ctrl = controlChar, peripheral.state == .connected {
            lastAppStateWriteAt = Date()
            peripheral.writeValue(BeeProtocol.reqSetDeviceState(.recording), for: ctrl, type: .withResponse)
        }
    }

    private func endVoiceMemoOnQueue(reason: String) {
        guard internalVoiceMemoActive else { return }
        voiceMemoFinishWorkItem?.cancel()

        // Allow 1.0s tail buffer for in-flight BLE audio packets of the last spoken word
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.internalVoiceMemoActive else { return }
            self.internalVoiceMemoActive = false
            self.voiceMemoStartedAt = nil

            let memoResult = self.writer.finishVoiceMemo()
            if let saved = memoResult.sealedURL {
                self.commitLiveWaveformForSealedFileOnQueue(url: saved, keptFraction: self.writer.lastClosedKeptFraction)
            }
            self.resetLiveWaveformAccumulatorOnQueue()
            self.preOpenFrameSubDbs.removeAll(keepingCapacity: true)
            let activeTuple = self.currentActiveTelemetryTuple()
            if let saved = memoResult.sealedURL {
                self.appendLog("MEMO", "语音备忘已保存 (\(reason)) -> \(saved.lastPathComponent)")
                self.upsertSegmentInCatalogAsync(url: saved, syncReason: "语音备忘封存", applyActiveTelemetry: activeTuple)
            } else {
                self.appendLog("MEMO", "语音备忘未检测到有效语音帧，已跳过 (\(reason))")
                self.publishActiveTelemetryOnQueue()
                if let discarded = memoResult.discardedURL {
                    self.removeSegmentFromCatalogAsync(url: discarded)
                }
            }

            // Restore MUTE state if device was muted before hold-to-talk
            if self.voiceMemoWasMutedBefore,
               let p = self.peripheral, p.state == .connected,
               let ctrl = self.controlChar {
                self.lastAppStateWriteAt = Date()
                p.writeValue(BeeProtocol.reqSetDeviceState(.mute), for: ctrl, type: .withResponse)
            }
            self.voiceMemoWasMutedBefore = false

            DispatchQueue.main.async {
                self.isRecordingVoiceMemo = false
            }
        }
        voiceMemoFinishWorkItem = work
        bleQueue.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    // MARK: - Maintenance Timer

    private func startMaintenanceTimer() {
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            self?.runMaintenanceTick()
        }
        timer.resume()
        self.maintenanceTimer = timer
    }

    private func computeVoiceGateStandbyOnQueue() -> Bool {
        guard internalSilenceSealSeconds > 0,
              internalDesiredRecording,
              !internalVoiceMemoActive,
              peripheral?.state == .connected,
              handshakeStep == .ready else {
            return false
        }
        return !writer.hasOpenSegment
    }

    private func computeSilenceElapsedOnQueue(now: Date = Date()) -> Int {
        guard internalSilenceSealSeconds > 0,
              !internalVoiceMemoActive,
              let elapsed = writer.secondsSinceLastSpeech(now: now) else {
            return 0
        }
        return Int(elapsed.rounded(.down))
    }

    private func runMaintenanceTick() {
        let now = Date()

        // 0. Evaluate scheduled night hardware sleep / auto wake-up
        evaluateNightSleepScheduleOnQueue(now: now)

        // Safety cap for voice memo in case a BLE release event was dropped (>90s)
        if internalVoiceMemoActive, let started = voiceMemoStartedAt, now.timeIntervalSince(started) >= 90.0 {
            endVoiceMemoOnQueue(reason: "超时自动封存")
        }

        // 1. Periodic 15s fsync & silence auto-seal (speech-gated or stream-silence fallback)
        let tick = writer.tickMaintenance(silenceThreshold: internalSilenceSealSeconds, now: now)
        if let sealedURL = tick.sealedURL {
            commitLiveWaveformForSealedFileOnQueue(url: sealedURL, keptFraction: writer.lastClosedKeptFraction)
            resetLiveWaveformAccumulatorOnQueue()
            let reasonLabel = tick.reason?.rawValue ?? "自动封段"
            if tick.reason == .speechSilence {
                speechVAD.reset(preserveNoiseFloor: true)
                appendLog("VAD", "持续无人声满 \(Int(internalSilenceSealSeconds))s，已切段并进入监听待命 -> \(sealedURL.lastPathComponent)")
            } else {
                appendLog("FILE", "\(reasonLabel) -> \(sealedURL.lastPathComponent)")
            }
            upsertSegmentInCatalogAsync(url: sealedURL, syncReason: reasonLabel, applyActiveTelemetry: currentActiveTelemetryTuple())
        } else if let discardedURL = tick.discardedURL {
            resetLiveWaveformAccumulatorOnQueue()
            publishActiveTelemetryOnQueue()
            removeSegmentFromCatalogAsync(url: discardedURL)
        } else {
            // Keep standby / silence-countdown UI responsive even when stream pauses
            let standby = computeVoiceGateStandbyOnQueue()
            let silentSec = computeSilenceElapsedOnQueue(now: now)
            DispatchQueue.main.async {
                if self.telemetry.isVoiceGateStandby != standby {
                    self.telemetry.isVoiceGateStandby = standby
                }
                if self.telemetry.silenceElapsedSeconds != silentSec {
                    self.telemetry.silenceElapsedSeconds = silentSec
                }
            }
        }

        // 2. Handshake stuck watchdog (catches stalled service discovery / pairing / auth)
        guard let p = peripheral, p.state == .connected else {
            pendingHeartbeatSentAt = nil
            return
        }

        if handshakeStep != .ready {
            pendingHeartbeatSentAt = nil
            if let started = handshakeStartedAt,
               now.timeIntervalSince(started) >= Self.handshakeTimeoutSeconds {
                triggerHandshakeRecoveryOnQueue(for: p, reason: "定时巡检检测到握手超时 (\(handshakeStep.rawValue))")
            }
            return
        }

        if let sentAt = pendingHeartbeatSentAt {
            if lastBLEActivityAt > sentAt {
                pendingHeartbeatSentAt = nil
            } else if now.timeIntervalSince(sentAt) >= 12.0 {
                pendingHeartbeatSentAt = nil
                internalWatchdogs += 1
                let count = internalWatchdogs
                DispatchQueue.main.async { self.watchdogRecoveryCount = count }
                appendLog("WATCHDOG", "检测到蓝牙假死超时 (#\(count))，主动断开并触发重连")
                flushSegmentAndRefreshUI(reason: "假死自愈重连")
                centralManager.cancelPeripheralConnection(p)
                return
            }
        } else {
            let isCapturing = internalDesiredRecording || internalVoiceMemoActive
            let probeInterval: TimeInterval = isCapturing ? 45.0 : 600.0
            let batteryInterval: TimeInterval? = internalIsCharging ? 60.0 : (isCapturing ? 600.0 : nil)
            let needBatteryNow = batteryInterval.map { now.timeIntervalSince(lastBatteryPollAt) >= $0 } ?? false
            if now.timeIntervalSince(lastBLEActivityAt) >= probeInterval {
                sendHealthProbe(on: p, includeBattery: needBatteryNow, reason: "定时心跳探活")
            } else if needBatteryNow {
                sendBatteryQuery(on: p)
            }
        }
    }

    private func sendHealthProbe(on peripheral: CBPeripheral, includeBattery: Bool, reason: String) {
        guard let ctrl = controlChar, peripheral.state == .connected else { return }
        pendingHeartbeatSentAt = Date()
        if includeBattery {
            // Send battery query first, then stagger GetDeviceState by 250ms so firmware
            // never drops a back-to-back GATT control write.
            sendBatteryQuery(on: peripheral)
            let targetID = peripheral.identifier
            bleQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, let p = self.peripheral, p.identifier == targetID,
                      p.state == .connected, let c = self.controlChar else { return }
                p.writeValue(BeeProtocol.reqGetDeviceState(), for: c, type: .withResponse)
            }
        } else {
            peripheral.writeValue(BeeProtocol.reqGetDeviceState(), for: ctrl, type: .withResponse)
        }
        if reason != "定时心跳探活" {
            appendLog("PING", reason)
        }
    }

    private func sendBatteryQuery(on peripheral: CBPeripheral) {
        guard let ctrl = controlChar, peripheral.state == .connected else { return }
        lastBatteryPollAt = Date()
        peripheral.writeValue(BeeProtocol.reqGetBatteryAndChargeState(), for: ctrl, type: .withResponse)
    }

    // MARK: - Local Notifications

    private func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func scheduleDisconnectAlertIfNeeded(completion: (() -> Void)? = nil) {
        let mins = internalDisconnectAlertMinutes
        guard mins > 0, internalAutoReconnect else {
            completion?()
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Bee Frontier 已断开连接"
        content.body = "超过 \(mins) 分钟未能自动重连，请检查设备电量或点开「Bee」查看。"
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(mins * 60), repeats: false)
        let req = UNNotificationRequest(identifier: Self.disconnectNotificationID, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req) { _ in
            completion?()
        }
        appendLog("ALERT", "已预约断连提醒（若 \(mins) 分钟内未重连则推送）")
    }

    private func cancelDisconnectAlert() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [Self.disconnectNotificationID]
        )
    }

    private func postMeetingReceiptNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let req = UNNotificationRequest(
            identifier: Self.meetingReceiptNotificationID,
            content: content,
            trigger: nil
        )
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [Self.meetingReceiptNotificationID])
        center.add(req)
        DispatchQueue.main.async {
            let gen = UINotificationFeedbackGenerator()
            gen.prepare()
            gen.notificationOccurred(.success)
        }
    }

    private static let receiptTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private func toggleMeetingFromButtonOnQueue(triggerName: String) {
        let now = Date()
        if now.timeIntervalSince(lastMeetingButtonToggleAt) < Self.meetingButtonDebounceSeconds {
            appendLog("BTN", "已忽略 3 秒内重复会议按键触发（防误触）")
            return
        }
        lastMeetingButtonToggleAt = now
        let source = (triggerName == "双击") ? "button_double_press" : "button_hold"

        if internalActiveMeeting == nil {
            startMeetingOnQueue(source: source)
            let timeStr = Self.receiptTimeFmt.string(from: now)
            postMeetingReceiptNotification(
                title: "会议已开始 · \(timeStr)",
                body: "已自动切分上一段并锁定录音防误触。"
            )
        } else {
            let saved = endMeetingOnQueue(source: source)
            if let saved {
                postMeetingReceiptNotification(
                    title: "会议已结束 · 有效 \(saved.formattedDuration)",
                    body: "时段 \(saved.formattedStartTime)–\(saved.formattedEndTime)，已封存并同步。"
                )
            } else {
                postMeetingReceiptNotification(
                    title: "会议已取消 · 无有效录音",
                    body: "时间窗内无有效录音切片，已自动取消本次会议标记。"
                )
            }
        }
    }

    // MARK: - Physical Button Action Executor

    private func recordHighlightBookmarkOnQueue(source: String) {
        writer.protectCurrentOffsetForBookmark()
        let offsetSec: Double? = writer.hasActiveCapture
            ? Double(writer.currentSegmentFrames * 1024) / Double(max(sampleRate, 1))
            : nil
        let bm = bookmarkStore.append(source: source, activeFile: writer.activeFileName, audioOffsetSeconds: offsetSec)
        let count = bookmarkStore.todayCount()
        appendLog("MARK", "重点时间戳已落盘 (\(source)) ts=\(bm.ts) active=\(bm.activeFile ?? "无")")
        DispatchQueue.main.async {
            self.bookmarks.append(bm)
            self.todayBookmarkCount = count
        }
        triggerLanSync(reason: "新增重点标记", isManual: false)
    }

    private func executeDiscreteButtonAction(_ action: BeeButtonAction, triggerName: String) {
        appendLog("BTN", "机身\(triggerName) -> 执行：\(action.title)")
        switch action {
        case .voiceMemo:
            break
        case .markHighlight:
            recordHighlightBookmarkOnQueue(source: triggerName == "双击" ? "double_press" : "hold")
        case .toggleMeeting:
            toggleMeetingFromButtonOnQueue(triggerName: triggerName)
        case .splitSegment:
            flushSegmentAndRefreshUI(reason: "机身\(triggerName)切段")
        case .toggleMute:
            toggleDesiredRecordingOnQueue(source: "机身\(triggerName)")
        case .none:
            break
        }
    }

    private func toggleDesiredRecordingOnQueue(source: String) {
        setDesiredRecordingOnQueue(!self.internalDesiredRecording, source: source)
    }

    private func setDesiredRecordingOnQueue(_ next: Bool, source: String) {
        // Strict mutex guard: never allow muting/pausing master capture while an active meeting is recording.
        if !next && self.internalIsMeetingActivelyRecording {
            self.appendLog("MEETING", "已拦截\(source)暂停录音：会议进行中（请先暂停或结束会议）")
            return
        }
        self.internalDesiredRecording = next
        UserDefaults.standard.set(next, forKey: Self.keyDesiredRecording)
        if next && self.internalNightSleepActiveBySchedule {
            self.internalNightSleepActiveBySchedule = false
            UserDefaults.standard.set(false, forKey: Self.keyNightSleepActiveBySchedule)
        }
        let inNightSleepNow = self.internalRecordScheduleEnabled && self.internalNightSleepActiveBySchedule && !next
        DispatchQueue.main.async {
            self.desiredRecording = next
            self.isInNightSleep = inNightSleepNow
        }

        self.appendLog("CTRL", "\(source)切换 -> \(next ? "恢复录音" : "暂停静音")")
        pendingMuteSealWorkItem?.cancel()
        pendingMuteSealWorkItem = nil

        guard let p = self.peripheral, p.state == .connected, let ctrl = self.controlChar else {
            if !next {
                self.reassembler.reset(warmupFrames: 0)
                self.adtsDecoder.reset()
                self.speechVAD.reset(preserveNoiseFloor: true)
                self.writer.clearPreRollBuffer()
                self.flushSegmentAndRefreshUI(reason: "静音切段")
            }
            return
        }

        lastAppStateWriteAt = Date()
        let targetState: BeeProtocol.DeviceState = next ? .recording : .mute
        p.writeValue(BeeProtocol.reqSetDeviceState(targetState), for: ctrl, type: .withResponse)
        p.writeValue(BeeProtocol.reqGetDeviceState(), for: ctrl, type: .withResponse)

        // When pausing, do NOT seal immediately before MUTE reaches hardware—let in-flight
        // BLE tail frames finish into the current file, then seal on EVENT_DEVICE_STATE(MUTE)
        // (or after a 0.6s safety fallback) so no 0-second ghost file is ever spawned.
        if !next {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.internalDesiredRecording, !self.internalVoiceMemoActive else { return }
                self.pendingMuteSealWorkItem = nil
                self.reassembler.reset(warmupFrames: 0)
                self.adtsDecoder.reset()
                self.speechVAD.reset(preserveNoiseFloor: true)
                self.writer.clearPreRollBuffer()
                self.flushSegmentAndRefreshUI(reason: "静音切段")
            }
            pendingMuteSealWorkItem = work
            bleQueue.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
    }

    // MARK: - BLE Internal Helpers

    private func retrieveSavedPeripheral() -> CBPeripheral? {
        guard let uuidStr = UserDefaults.standard.string(forKey: Self.keyPeripheralUUID),
              let uuid = UUID(uuidString: uuidStr) else {
            return nil
        }
        return centralManager.retrievePeripherals(withIdentifiers: [uuid]).first
    }

    private func armPersistentConnect(to peripheral: CBPeripheral, reason: String) {
        self.peripheral = peripheral
        peripheral.delegate = self
        self.controlNotifyRetries = 0
        self.handshakeStep = .none
        self.cancelHandshakeTimeout()
        self.pendingHeartbeatSentAt = nil
        appendLog("BLE", "挂起持久连接 (\(reason)) -> \(peripheral.identifier.uuidString.prefix(8))…")
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
        ])
        DispatchQueue.main.async {
            self.phase = .waitingReconnect
            self.hasBondedPeripheral = true
        }
    }

    private func armHandshakeTimeout(for peripheral: CBPeripheral) {
        handshakeTimeoutWorkItem?.cancel()
        handshakeStartedAt = Date()
        let targetID = peripheral.identifier
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  let p = self.peripheral,
                  p.identifier == targetID,
                  p.state == .connected,
                  self.handshakeStep != .ready else {
                return
            }
            self.triggerHandshakeRecoveryOnQueue(for: p, reason: "握手超过 \(Int(Self.handshakeTimeoutSeconds))s 无响应 (\(self.handshakeStep.rawValue))")
        }
        handshakeTimeoutWorkItem = work
        bleQueue.asyncAfter(deadline: .now() + Self.handshakeTimeoutSeconds, execute: work)
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeoutWorkItem?.cancel()
        handshakeTimeoutWorkItem = nil
        handshakeStartedAt = nil
    }

    private func triggerHandshakeRecoveryOnQueue(for peripheral: CBPeripheral, reason: String) {
        cancelHandshakeTimeout()
        internalWatchdogs += 1
        let count = internalWatchdogs
        DispatchQueue.main.async { self.watchdogRecoveryCount = count }
        appendLog("WATCHDOG", "\(reason) (#\(count))，主动断开并触发重连")
        centralManager.cancelPeripheralConnection(peripheral)
    }

    private func startDiscoveryOrHandshake(for peripheral: CBPeripheral) {
        armHandshakeTimeout(for: peripheral)
        if let service = peripheral.services?.first(where: { $0.uuid == BeeProtocol.serviceUUID }),
           let chars = service.characteristics {
            bindCharacteristics(chars, on: peripheral)
        } else {
            handshakeStep = .discovering
            DispatchQueue.main.async { self.phase = .handshaking }
            peripheral.discoverServices([BeeProtocol.serviceUUID])
        }
    }

    private func bindCharacteristics(_ chars: [CBCharacteristic], on peripheral: CBPeripheral) {
        for ch in chars {
            if ch.uuid == BeeProtocol.controlCharacteristicUUID {
                self.controlChar = ch
            } else if ch.uuid == BeeProtocol.audioCharacteristicUUID {
                self.audioChar = ch
            }
        }
        guard let ctrl = self.controlChar else {
            appendLog("ERR", "未找到 Control 特征值")
            triggerHandshakeRecoveryOnQueue(for: peripheral, reason: "缺少 Control 特征值")
            return
        }

        if ctrl.isNotifying,
           let audio = self.audioChar, audio.isNotifying,
           self.sessionNonce != nil {
            self.handshakeStep = .ready
            self.cancelHandshakeTimeout()
            self.lastBLEActivityAt = Date()
            self.appendLog("RESTORE", "后台恢复直通：通知通道与 Nonce 均有效，无缝续解音频流")
            self.sendHealthProbe(on: peripheral, includeBattery: true, reason: "后台恢复校准硬件状态与电量")
            DispatchQueue.main.async {
                self.phase = self.internalDesiredRecording ? .streaming : .connectedMuted
            }
            return
        }

        self.controlNotifyRetries = 0
        self.handshakeStep = .waitingControlNotify
        DispatchQueue.main.async { self.phase = .handshaking }
        appendLog("BLE", "开启控制通道通知（首次配对时 iOS 会弹系统配对框）")
        peripheral.setNotifyValue(true, for: ctrl)
    }

    private func beginProtocolHandshake(on peripheral: CBPeripheral) {
        guard let ctrl = self.controlChar else { return }
        guard let token = self.secrets?.sealedToken else {
            appendLog("ERR", "缺少 device_secrets.json 中的 sealed_token_hex")
            return
        }
        self.handshakeStep = .waitingEncryptionKeyAck
        appendLog("AUTH", "发送 SKV1 密钥握手 (SetEncryptionKey)")
        peripheral.writeValue(BeeProtocol.reqSetEncryptionKey(token), for: ctrl, type: .withResponse)
    }

    private func applyBatteryReading(_ reading: BeeProtocol.BatteryReading) {
        if let chg = reading.isCharging {
            internalIsCharging = chg
        }
        let pctChanged = lastLoggedBatteryPercent != reading.percentage
        let chgChanged = reading.isCharging != nil && lastLoggedCharging != reading.isCharging
        let mvChanged: Bool = {
            guard let mv = reading.millivolts else { return false }
            guard let prev = lastLoggedBatteryMv else { return true }
            return abs(mv - prev) >= 10
        }()
        if forceLogNextBatteryReading || pctChanged || chgChanged || mvChanged {
            forceLogNextBatteryReading = false
            lastLoggedBatteryPercent = reading.percentage
            if let mv = reading.millivolts { lastLoggedBatteryMv = mv }
            if let chg = reading.isCharging { lastLoggedCharging = chg }
            let mvText = reading.millivolts.map { "\($0)mV" } ?? "direct%"
            let chgText = reading.isCharging.map { $0 ? "充电中" : "未充电" } ?? "未知"
            appendLog("BAT", "电量 \(reading.percentage)% (\(mvText), \(chgText), raw=\(reading.rawHex))")
        }
        DispatchQueue.main.async {
            if self.batteryPercent != reading.percentage {
                self.batteryPercent = reading.percentage
            }
            if let mv = reading.millivolts, self.batteryMillivolts != mv {
                self.batteryMillivolts = mv
            }
            if let chg = reading.isCharging, self.isCharging != chg {
                self.isCharging = chg
            }
        }
    }

    private func handleControlNotification(_ data: Data, on peripheral: CBPeripheral) {
        lastBLEActivityAt = Date()
        pendingHeartbeatSentAt = nil

        guard let note = BeeProtocol.decode(data) else { return }

        // 1. SetEncryptionKey ACK
        let isKeyAck = (note.code == BeeProtocol.RespCode.setEncryptionKeyResponse.rawValue)
            || (note.code == BeeProtocol.RespCode.ok.rawValue && note.echoedCommand == BeeProtocol.Cmd.setEncryptionKey.rawValue)

        if isKeyAck, handshakeStep == .waitingEncryptionKeyAck {
            handshakeStep = .waitingSessionNonce
            appendLog("AUTH", "密钥通过，请求 Session Nonce")
            if let ctrl = controlChar {
                peripheral.writeValue(BeeProtocol.reqGetSessionNonce(), for: ctrl, type: .withResponse)
            }
            return
        }

        // 2. GetSessionNonce response
        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.getSessionNonce.rawValue {
            guard note.payload.count == 12 else {
                appendLog("ERR", "Session Nonce 长度异常: \(note.payload.count)")
                return
            }
            self.sessionNonce = note.payload
            UserDefaults.standard.set(note.payload.beeHexString, forKey: Self.keySessionNonceHex)
            self.reassembler.reset(warmupFrames: 3)
            self.appendLog("AUTH", "拿到 12B Nonce (\(note.payload.beeHexString.prefix(8))…) 并已持久化")

            handshakeStep = .waitingInitialState
            if let ctrl = controlChar {
                peripheral.writeValue(BeeProtocol.reqGetDeviceState(), for: ctrl, type: .withResponse)
            }
            return
        }

        // 3. GetBatteryAndChargeState response
        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.getBatteryAndChargeState.rawValue {
            if let reading = BeeProtocol.decodeBattery(note.payload, includesChargingByte: true) {
                applyBatteryReading(reading)
            } else {
                appendLog("BAT", "电量回包为空或无法解析 raw=\(note.payload.beeHexString)")
            }
            return
        }

        // 3b. GetBrightness / SetBrightness responses
        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.getBrightness.rawValue {
            if let level = BeeProtocol.decodeBrightness(note.payload) {
                let clamped = min(max(level, 0), 100)
                DispatchQueue.main.async {
                    if self.ledBrightness != clamped {
                        self.ledBrightness = clamped
                    }
                }
            }
            return
        }

        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.setBrightness.rawValue {
            return
        }

        // 3c. GetBitrate / SetBitrate responses
        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.getBitrate.rawValue {
            if let bps = BeeProtocol.decodeBitrate(note.payload), bps > 0 {
                appendLog("AUDIO", "当前硬件录音码率 -> \(bps / 1000) kbps (\(bps) bps)")
                DispatchQueue.main.async {
                    if self.audioBitrate != bps {
                        self.audioBitrate = bps
                    }
                }
            }
            return
        }

        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.setBitrate.rawValue {
            return
        }

        // 4. GetDeviceState response
        if note.code == BeeProtocol.RespCode.ok.rawValue,
           note.echoedCommand == BeeProtocol.Cmd.getDeviceState.rawValue {
            let (st, codec) = BeeProtocol.decodeDeviceState(note.payload)
            let stateLabel = st?.description ?? "未知"
            let fullText = "\(stateLabel) · \(codec.description)"
            DispatchQueue.main.async {
                if self.deviceStateText != fullText { self.deviceStateText = fullText }
            }

            if handshakeStep == .waitingInitialState {
                if internalDesiredRecording && st != .recording, let ctrl = controlChar {
                    handshakeStep = .waitingRecordingStateConfirm
                    appendLog("STATE", "当前为 \(stateLabel)，下发切入 RECORDING 指令")
                    lastAppStateWriteAt = Date()
                    peripheral.writeValue(BeeProtocol.reqSetDeviceState(.recording), for: ctrl, type: .withResponse)
                    bleQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self, let p = self.peripheral, p.state == .connected, let c = self.controlChar else { return }
                        p.writeValue(BeeProtocol.reqGetDeviceState(), for: c, type: .withResponse)
                    }
                    return
                }
                if !internalDesiredRecording && (st == .recording || st == .sleepHWVAD || st == .sleepSWVAD), let ctrl = controlChar {
                    handshakeStep = .waitingRecordingStateConfirm
                    appendLog("STATE", "当前为 \(stateLabel)，按暂停设定下发切入 MUTE 指令")
                    lastAppStateWriteAt = Date()
                    peripheral.writeValue(BeeProtocol.reqSetDeviceState(.mute), for: ctrl, type: .withResponse)
                    bleQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self, let p = self.peripheral, p.state == .connected, let c = self.controlChar else { return }
                        p.writeValue(BeeProtocol.reqGetDeviceState(), for: c, type: .withResponse)
                    }
                    return
                }
                enableAudioStream(on: peripheral, currentState: st)
                return
            }

            if handshakeStep == .waitingRecordingStateConfirm {
                enableAudioStream(on: peripheral, currentState: st)
                return
            }

            // If device was left in legacy HW_VAD sleep after update while user wants recording, wake it cleanly
            if internalDesiredRecording && (st == .sleepHWVAD || st == .sleepSWVAD), let ctrl = controlChar {
                appendLog("STATE", "检测到设备处于 \(stateLabel)，自动恢复为录音中")
                lastAppStateWriteAt = Date()
                peripheral.writeValue(BeeProtocol.reqSetDeviceState(.recording), for: ctrl, type: .withResponse)
                return
            }

            if st == .mute || st == .sleepHWVAD || st == .sleepSWVAD {
                DispatchQueue.main.async { if self.phase != .connectedMuted { self.phase = .connectedMuted } }
            } else if st == .recording {
                DispatchQueue.main.async { if self.phase != .streaming { self.phase = .streaming } }
            }
            return
        }

        // 5. Unsolicited device state change (includes physical single-press on Bee Frontier!)
        if note.code == BeeProtocol.RespCode.eventDeviceState.rawValue {
            let (st, codec) = BeeProtocol.decodeDeviceState(note.payload)
            let label = st?.description ?? "未知"
            let now = Date()
            let wasAppInitiated = now.timeIntervalSince(lastAppStateWriteAt) < 1.2

            // If user disabled physical single-press mute/record toggle, OR an active meeting is
            // currently recording, intercept unexpected hardware mute toggles to prevent accidental loss!
            let lockSinglePress = !internalSinglePressMuteEnabled || (internalIsMeetingActivelyRecording && st == .mute)
            if !wasAppInitiated && lockSinglePress && !internalVoiceMemoActive,
               let st, (st == .mute || st == .recording) {
                let expected: BeeProtocol.DeviceState = internalDesiredRecording ? .recording : .mute
                if st != expected && now.timeIntervalSince(lastSinglePressOverrideAt) >= 0.8,
                   let ctrl = controlChar {
                    lastSinglePressOverrideAt = now
                    lastAppStateWriteAt = now
                    let reasonTag = internalIsMeetingActivelyRecording ? "会议进行中锁定防误触" : "防误触锁定"
                    appendLog("BTN", "已拦截机身单击误触 (\(label)，\(reasonTag))，自动保持\(expected == .recording ? "录音" : "静音")")
                    peripheral.writeValue(BeeProtocol.reqSetDeviceState(expected), for: ctrl, type: .withResponse)
                    return
                }
            }

            appendLog("EVENT", "硬件状态切换 -> \(label)")
            if !wasAppInitiated && internalSinglePressMuteEnabled && !internalVoiceMemoActive {
                if st == .mute {
                    internalDesiredRecording = false
                    UserDefaults.standard.set(false, forKey: Self.keyDesiredRecording)
                    DispatchQueue.main.async { self.desiredRecording = false }
                    pendingMuteSealWorkItem?.cancel()
                    pendingMuteSealWorkItem = nil
                    reassembler.reset(warmupFrames: 0)
                    flushSegmentAndRefreshUI(reason: "机身单击静音")
                } else if st == .recording {
                    internalDesiredRecording = true
                    UserDefaults.standard.set(true, forKey: Self.keyDesiredRecording)
                    if internalNightSleepActiveBySchedule {
                        internalNightSleepActiveBySchedule = false
                        UserDefaults.standard.set(false, forKey: Self.keyNightSleepActiveBySchedule)
                    }
                    DispatchQueue.main.async {
                        self.desiredRecording = true
                        self.isInNightSleep = false
                    }
                }
            } else if (st == .mute || st == .sleepHWVAD || st == .sleepSWVAD) && !internalVoiceMemoActive {
                pendingMuteSealWorkItem?.cancel()
                pendingMuteSealWorkItem = nil
                reassembler.reset(warmupFrames: 0)
                flushSegmentAndRefreshUI(reason: st == .mute ? "静音切段" : "硬件休眠切段")
            }

            let fullText = "\(label) · \(codec.description)"
            if st == .recording {
                // Discard firmware cold-start ADTS frames (3 frames = ~192ms) to prevent 0dB mic pop
                reassembler.reset(warmupFrames: 3)
                adtsDecoder.reset()
                speechVAD.reset(preserveNoiseFloor: true)
                writer.clearPreRollBuffer()
            }
            DispatchQueue.main.async {
                self.deviceStateText = fullText
                if st == .recording { self.phase = .streaming }
                else if st == .mute || st == .sleepHWVAD || st == .sleepSWVAD { self.phase = .connectedMuted }
            }
            return
        }

        if note.code == BeeProtocol.RespCode.eventBatteryLevel.rawValue {
            if let reading = BeeProtocol.decodeBattery(note.payload, includesChargingByte: false) {
                applyBatteryReading(reading)
            }
            evaluateNightSleepScheduleOnQueue(now: Date())
            return
        }

        if note.code == BeeProtocol.RespCode.eventCharging.rawValue {
            let charging = (note.payload.first ?? 0) != 0
            internalIsCharging = charging
            forceLogNextBatteryReading = true
            appendLog("BAT", "\(charging ? "开始充电" : "断开充电") (raw=\(note.payload.beeHexString))")
            DispatchQueue.main.async { self.isCharging = charging }
            let targetID = peripheral.identifier
            bleQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, let p = self.peripheral, p.identifier == targetID, p.state == .connected else { return }
                self.sendBatteryQuery(on: p)
            }
            return
        }

        if note.code == BeeProtocol.RespCode.eventButtonDoublePress.rawValue {
            executeDiscreteButtonAction(internalDoublePressAction, triggerName: "双击")
            return
        }

        if note.code == BeeProtocol.RespCode.eventButtonHold.rawValue {
            let rawByte: UInt8? = note.payload.first
            appendLog("BTN", "长按事件 0xA002 raw=\(note.payload.beeHexString.isEmpty ? "empty" : note.payload.beeHexString)")

            if internalHoldAction == .voiceMemo {
                // `1` = hold pressed; `0` or `2` = hold released; empty toggles if already active
                if rawByte == 0 || rawByte == 2 {
                    endVoiceMemoOnQueue(reason: "松手结束")
                } else if rawByte == 1 {
                    beginVoiceMemoOnQueue(on: peripheral)
                } else {
                    if internalVoiceMemoActive {
                        endVoiceMemoOnQueue(reason: "松手结束")
                    } else {
                        beginVoiceMemoOnQueue(on: peripheral)
                    }
                }
            } else {
                // Discrete action on hold-press only (ignore release byte 0 / 2)
                if rawByte == nil || rawByte == 1 {
                    executeDiscreteButtonAction(internalHoldAction, triggerName: "长按")
                }
            }
            return
        }

        if note.code == BeeProtocol.RespCode.error.rawValue
            || note.code == BeeProtocol.RespCode.invalidParam.rawValue
            || note.code == BeeProtocol.RespCode.unknownMessage.rawValue {
            appendLog("WARN", "设备返回控制错误 code=0x\(String(format: "%04x", note.code))")
        }
    }

    private func enableAudioStream(on peripheral: CBPeripheral, currentState: BeeProtocol.DeviceState?) {
        handshakeStep = .ready
        cancelHandshakeTimeout()
        if let audio = audioChar, !audio.isNotifying {
            peripheral.setNotifyValue(true, for: audio)
            appendLog("AUDIO", "已订阅音频流特征，开始实时接收并解密 AAC")
        }
        sendBatteryQuery(on: peripheral)
        if let ctrl = controlChar, peripheral.state == .connected {
            if let pref = preferredLedBrightness {
                peripheral.writeValue(BeeProtocol.reqSetBrightness(pref), for: ctrl, type: .withResponse)
            }
            peripheral.writeValue(BeeProtocol.reqGetBrightness(), for: ctrl, type: .withResponse)
            if let prefBps = preferredAudioBitrate {
                peripheral.writeValue(BeeProtocol.reqSetBitrate(prefBps), for: ctrl, type: .withResponse)
            }
            peripheral.writeValue(BeeProtocol.reqGetBitrate(), for: ctrl, type: .withResponse)
        }
        let isRec = currentState.map { $0 == .recording } ?? internalDesiredRecording
        let standby = computeVoiceGateStandbyOnQueue()
        DispatchQueue.main.async {
            self.phase = isRec ? .streaming : .connectedMuted
            self.telemetry.isVoiceGateStandby = standby
            self.telemetry.silenceElapsedSeconds = 0
        }
    }

    private func handleAudioPacket(_ raw: Data) {
        lastBLEActivityAt = Date()
        pendingHeartbeatSentAt = nil
        internalPackets += 1

        // Drop residual BLE packets once muted and no active segment is open,
        // preventing stray tail frames from spawning a 0-second ghost file.
        if !internalDesiredRecording && !internalVoiceMemoActive && !writer.hasActiveCapture {
            return
        }

        guard let key = secrets?.aesCtrKey, let nonce = sessionNonce else {
            internalDecryptErrors += 1
            return
        }
        do {
            let decrypted = try BeeAudioDecryptor.decryptPacket(key: key, sessionNonce: nonce, packet: raw)
            let frames = reassembler.feed(decrypted)
            var sealedItems: [(url: URL, reason: SegmentSealReason?)] = []
            var discardedURLs: [URL] = []
            var openedURL: URL?
            var openedBySpeechVAD = false
            let allowNewSegment = internalDesiredRecording || internalVoiceMemoActive
            let useVoiceGate = allowNewSegment && !internalVoiceMemoActive && internalSilenceSealSeconds > 0

            for frame in frames {
                let sr = frame.sampleRate
                if sr > 0 { sampleRate = sr }
                if !allowNewSegment && !writer.hasActiveCapture { continue }

                let speechDetected: Bool
                let speechOnset: Bool
                // Decode every consecutive ADTS frame so AAC-LC 50% MDCT overlap-add state stays 100% coherent
                let framePcmForWave = adtsDecoder.decode(adtsFrame: frame.data, sampleRate: sampleRate)
                if useVoiceGate {
                    if let pcm = framePcmForWave {
                        let vadRes = speechVAD.process(
                            pcm: pcm,
                            sampleRate: sampleRate,
                            isRecordingActive: writer.hasOpenSegment
                        )
                        speechDetected = vadRes.speechActive
                        speechOnset = vadRes.speechOnsetTriggered
                    } else {
                        speechDetected = false
                        speechOnset = false
                    }
                } else {
                    speechDetected = true
                    speechOnset = true
                }

                let frameSubDbs = framePcmForWave.map {
                    AudioWaveformCache.vocalSubBlockDbs(pcm: $0, sampleRate: sampleRate)
                } ?? []

                let outcome = writer.append(
                    frame: frame,
                    silenceThreshold: allowNewSegment ? internalSilenceSealSeconds : 0,
                    speechDetected: speechDetected,
                    speechOnset: speechOnset,
                    allowCreateNew: allowNewSegment
                )
                if let sealedURL = outcome.sealedURL {
                    commitLiveWaveformForSealedFileOnQueue(url: sealedURL, keptFraction: writer.lastClosedKeptFraction)
                    resetLiveWaveformAccumulatorOnQueue()
                } else if outcome.discardedURL != nil {
                    resetLiveWaveformAccumulatorOnQueue()
                }
                if outcome.openedURL != nil {
                    if !frameSubDbs.isEmpty {
                        preOpenFrameSubDbs.append(frameSubDbs)
                    }
                    seedLiveWaveformFromPreOpenOnQueue(writtenFrames: outcome.writtenFrames)
                } else if writer.hasOpenSegment {
                    appendLiveFrameSubDbsOnQueue(frameSubDbs)
                } else if !frameSubDbs.isEmpty {
                    preOpenFrameSubDbs.append(frameSubDbs)
                    if preOpenFrameSubDbs.count > 64 {
                        preOpenFrameSubDbs.removeFirst(preOpenFrameSubDbs.count - 64)
                    }
                }
                if let s = outcome.sealedURL {
                    sealedItems.append((s, outcome.sealedReason))
                    if outcome.sealedReason == .speechSilence {
                        speechVAD.reset(preserveNoiseFloor: true)
                    }
                }
                if let d = outcome.discardedURL { discardedURLs.append(d) }
                if let o = outcome.openedURL {
                    openedURL = o
                    openedBySpeechVAD = useVoiceGate && speechOnset
                }
                internalFrames += outcome.writtenFrames
                internalBytes += outcome.writtenBytes
            }
            if !sealedItems.isEmpty || !discardedURLs.isEmpty || openedURL != nil {
                let activeTuple = currentActiveTelemetryTuple()
                if let newURL = openedURL {
                    let segName = newURL.lastPathComponent
                    if openedBySpeechVAD {
                        appendLog("VAD", "检测到人声，开始落盘 -> \(segName)")
                    } else {
                        appendLog("FILE", "写入新音频分段 -> \(segName)")
                    }
                    for item in sealedItems {
                        let syncLabel = item.reason?.rawValue ?? "分段自动封存"
                        if item.reason == .speechSilence {
                            appendLog("VAD", "持续无人声满 \(Int(internalSilenceSealSeconds))s，已切段并进入监听待命 -> \(item.url.lastPathComponent)")
                        }
                        upsertSegmentInCatalogAsync(url: item.url, syncReason: syncLabel)
                    }
                    upsertSegmentInCatalogAsync(url: newURL, syncReason: nil, applyActiveTelemetry: activeTuple)
                } else if !sealedItems.isEmpty {
                    for (idx, item) in sealedItems.enumerated() {
                        let syncLabel = item.reason?.rawValue ?? "分段自动封存"
                        if item.reason == .speechSilence {
                            appendLog("VAD", "持续无人声满 \(Int(internalSilenceSealSeconds))s，已切段并进入监听待命 -> \(item.url.lastPathComponent)")
                        } else if let r = item.reason {
                            appendLog("FILE", "\(r.rawValue) -> \(item.url.lastPathComponent)")
                        }
                        let apply = (idx == sealedItems.count - 1) ? activeTuple : nil
                        upsertSegmentInCatalogAsync(url: item.url, syncReason: syncLabel, applyActiveTelemetry: apply)
                    }
                } else {
                    publishActiveTelemetryOnQueue()
                }
                for deadURL in discardedURLs {
                    removeSegmentFromCatalogAsync(url: deadURL)
                }
            }
        } catch {
            internalDecryptErrors += 1
            if internalDecryptErrors <= 5 || internalDecryptErrors % 50 == 0 {
                appendLog("ERR", "解密失败 #\(internalDecryptErrors): \(error.localizedDescription)")
            }
        }

        let now = Date().timeIntervalSinceReferenceDate
        if now - lastUIStatsFlush >= 0.5 {
            lastUIStatsFlush = now
            let pkts = internalPackets
            let frms = internalFrames
            let bytes = internalBytes
            let segFrames = writer.currentSegmentFrames
            let segBytes = writer.currentSegmentBytes
            let errs = internalDecryptErrors
            let sr = sampleRate
            let segName = writer.activeFileName ?? "等待语音帧"
            let ts = Date()
            let standby = computeVoiceGateStandbyOnQueue()
            let silentSec = computeSilenceElapsedOnQueue(now: ts)
            let liveBars = currentLiveDisplayBarsOnQueue()
            if let activeFile = writer.activeFileName, !liveBars.isEmpty {
                AudioWaveformCache.shared.updateLivePreview(bins: liveBars, forFileName: activeFile)
            }
            // Update ONLY the isolated `telemetry` store (zero jitter on Pickers/Tabs/Lists!)
            DispatchQueue.main.async {
                self.telemetry.totalPackets = pkts
                self.telemetry.totalFrames = frms
                self.telemetry.totalBytes = bytes
                self.telemetry.currentSegmentFrames = segFrames
                self.telemetry.currentSegmentBytes = segBytes
                self.telemetry.decryptErrors = errs
                self.telemetry.sampleRate = sr
                self.telemetry.activeSegmentName = segName
                self.telemetry.lastPacketAt = ts
                self.telemetry.isVoiceGateStandby = standby
                self.telemetry.silenceElapsedSeconds = silentSec
                self.telemetry.liveWaveformBars = liveBars
            }
        }
    }

    private func flushSegmentAndRefreshUI(reason: String) {
        let activeBeforeClose = writer.activeURL
        let finished = writer.closeCurrentSegment()
        if let finished {
            commitLiveWaveformForSealedFileOnQueue(url: finished, keptFraction: writer.lastClosedKeptFraction)
        }
        resetLiveWaveformAccumulatorOnQueue()
        preOpenFrameSubDbs.removeAll(keepingCapacity: true)
        if let finished {
            appendLog("FILE", "封存音频分段 (\(reason)) -> \(finished.lastPathComponent)")
            upsertSegmentInCatalogAsync(url: finished, syncReason: reason, applyActiveTelemetry: currentActiveTelemetryTuple())
        } else {
            publishActiveTelemetryOnQueue()
            if let discarded = activeBeforeClose {
                removeSegmentFromCatalogAsync(url: discarded)
            }
        }
    }

    private typealias ActiveTelemetrySnapshot = (
        activeName: String?,
        displayName: String,
        frames: Int,
        bytes: Int64,
        isStandby: Bool,
        silenceElapsed: Int
    )

    private func currentActiveTelemetryTuple() -> ActiveTelemetrySnapshot {
        let activeName = writer.activeFileName
        return (
            activeName: activeName,
            displayName: activeName ?? "等待语音帧",
            frames: activeName == nil ? 0 : writer.currentSegmentFrames,
            bytes: activeName == nil ? 0 : writer.currentSegmentBytes,
            isStandby: computeVoiceGateStandbyOnQueue(),
            silenceElapsed: computeSilenceElapsedOnQueue()
        )
    }

    private func applyActiveTelemetryOnMain(_ snap: ActiveTelemetrySnapshot) {
        if self.activeRecordingFileName != snap.activeName {
            self.activeRecordingFileName = snap.activeName
        }
        if self.telemetry.activeSegmentName != snap.displayName {
            self.telemetry.activeSegmentName = snap.displayName
        }
        self.telemetry.currentSegmentFrames = snap.frames
        self.telemetry.currentSegmentBytes = snap.bytes
        if self.telemetry.isVoiceGateStandby != snap.isStandby {
            self.telemetry.isVoiceGateStandby = snap.isStandby
        }
        if self.telemetry.silenceElapsedSeconds != snap.silenceElapsed {
            self.telemetry.silenceElapsedSeconds = snap.silenceElapsed
        }
        if snap.activeName == nil && !self.telemetry.liveWaveformBars.isEmpty {
            self.telemetry.liveWaveformBars = []
        }
    }

    private func publishActiveTelemetryOnQueue() {
        let snap = currentActiveTelemetryTuple()
        DispatchQueue.main.async {
            self.applyActiveTelemetryOnMain(snap)
        }
    }

    // MARK: - Off-BLE-Queue Segment Catalog & LAN Sync Trigger

    private func scheduleFullSegmentRescan(syncReasonAfterScan: String?) {
        let root = writer.recordingsRoot
        bleQueue.async {
            let activeName = self.writer.activeFileName
            self.publishActiveTelemetryOnQueue()
            self.segmentIOQueue.async {
                let scanned = RecordingSegmentWriter.scanSegmentsOnDisk(
                    recordingsRoot: root,
                    activeFileName: activeName
                )
                var nextMap: [String: RecordedSegment] = [:]
                nextMap.reserveCapacity(scanned.count)
                for seg in scanned {
                    nextMap[seg.fileName] = seg
                }
                let deduped = nextMap.values.sorted { $0.createdAt > $1.createdAt }
                self.cachedSegmentsByFileName = nextMap
                self.publishCatalogSnapshot(deduped)
                let trashedItems = self.refreshTrashOnIOQueue()
                let cleanedMeetings = self.reconcileFinishedMeetingsOnIOQueue(
                    activeSegments: deduped,
                    trashedSegments: trashedItems
                )
                self.meetingStore.pruneTrashedMeetings(remainingTrashed: trashedItems, activeSegments: deduped)
                AudioWaveformCache.shared.prewarm(segments: deduped, excludingActiveFileName: activeName)

                let finalSyncReason = syncReasonAfterScan ?? (cleanedMeetings ? "清理空会议同步" : nil)
                if let reason = finalSyncReason {
                    self.macSync.syncNow(
                        segments: deduped,
                        excludingActiveFileName: activeName,
                        bookmarksFileURL: self.bookmarkStore.fileURL,
                        meetingsFileURL: self.meetingStore.fileURL,
                        reason: reason,
                        isManual: false
                    )
                }
            }
        }
    }

    private func upsertSegmentInCatalogAsync(
        url: URL,
        syncReason: String?,
        applyActiveTelemetry: ActiveTelemetrySnapshot? = nil
    ) {
        let activeName = writer.activeFileName
        let fileNameKey = url.lastPathComponent
        segmentIOQueue.async {
            if FileManager.default.fileExists(atPath: url.path),
               let seg = RecordingSegmentWriter.buildSegment(at: url) {
                let isValidSealed = RecordingSegmentWriter.isValidSegment(
                    fileName: seg.fileName,
                    fileSizeBytes: seg.fileSizeBytes,
                    durationSeconds: seg.durationSeconds
                )
                if seg.fileName == activeName || isValidSealed {
                    self.cachedSegmentsByFileName[fileNameKey] = seg
                } else {
                    self.cachedSegmentsByFileName.removeValue(forKey: fileNameKey)
                }
            } else {
                self.cachedSegmentsByFileName.removeValue(forKey: fileNameKey)
            }
            let snapshot = self.cachedSegmentsByFileName.values.sorted { $0.createdAt > $1.createdAt }
            DispatchQueue.main.async {
                if self.segments != snapshot {
                    self.segments = snapshot
                }
                if let applyActiveTelemetry {
                    self.applyActiveTelemetryOnMain(applyActiveTelemetry)
                }
            }

            if let syncReason {
                self.macSync.syncNow(
                    segments: snapshot,
                    excludingActiveFileName: activeName,
                    bookmarksFileURL: self.bookmarkStore.fileURL,
                    meetingsFileURL: self.meetingStore.fileURL,
                    reason: syncReason,
                    isManual: false
                )
            }
        }
    }

    private func removeSegmentFromCatalogAsync(url: URL) {
        let fileNameKey = url.lastPathComponent
        segmentIOQueue.async {
            self.cachedSegmentsByFileName.removeValue(forKey: fileNameKey)
            let snapshot = self.cachedSegmentsByFileName.values.sorted { $0.createdAt > $1.createdAt }
            self.publishCatalogSnapshot(snapshot)
        }
    }

    private func triggerLanSync(reason: String, isManual: Bool, triggerMinutesAfterSync: Bool = false) {
        let root = writer.recordingsRoot
        bleQueue.async {
            let activeName = self.writer.activeFileName
            self.segmentIOQueue.async {
                let snapshot: [RecordedSegment]
                if self.cachedSegmentsByFileName.isEmpty {
                    let scanned = RecordingSegmentWriter.scanSegmentsOnDisk(
                        recordingsRoot: root,
                        activeFileName: activeName
                    )
                    for seg in scanned { self.cachedSegmentsByFileName[seg.fileName] = seg }
                    snapshot = self.cachedSegmentsByFileName.values.sorted { $0.createdAt > $1.createdAt }
                    self.publishCatalogSnapshot(snapshot)
                } else {
                    snapshot = self.cachedSegmentsByFileName.values.sorted { $0.createdAt > $1.createdAt }
                }
                self.macSync.syncNow(
                    segments: snapshot,
                    excludingActiveFileName: activeName,
                    bookmarksFileURL: self.bookmarkStore.fileURL,
                    meetingsFileURL: self.meetingStore.fileURL,
                    reason: reason,
                    isManual: isManual,
                    triggerMinutesAfterSync: triggerMinutesAfterSync
                )
            }
        }
    }

    private func publishCatalogSnapshot(_ snapshot: [RecordedSegment]) {
        DispatchQueue.main.async {
            if self.segments != snapshot {
                self.segments = snapshot
            }
        }
    }

    private static let maxLogFileBytes: Int64 = 2 * 1024 * 1024
    private static let trimmedLogTailBytes: Int = 512 * 1024

    private func appendLog(_ level: String, _ message: String) {
        let entry = LogEntry(timestamp: Date(), level: level, message: message)
        let line = "[\(entry.formattedTime)] [\(level)] \(message)\n"
        let url = logFileURL
        if let data = line.data(using: .utf8) {
            logIOQueue.async {
                let fm = FileManager.default
                if fm.fileExists(atPath: url.path) {
                    if let attrs = try? fm.attributesOfItem(atPath: url.path),
                       let size = (attrs[.size] as? NSNumber)?.int64Value,
                       size > Self.maxLogFileBytes,
                       let full = try? Data(contentsOf: url, options: .mappedIfSafe) {
                        let tail = full.suffix(Self.trimmedLogTailBytes)
                        try? tail.write(to: url, options: .atomic)
                    }
                    if let handle = try? FileHandle(forWritingTo: url) {
                        _ = try? handle.seekToEnd()
                        try? handle.write(contentsOf: data)
                        try? handle.close()
                    }
                } else {
                    try? data.write(to: url)
                }
            }
        }
        // Update ONLY the isolated `logStore` (zero jitter on Pickers/Tabs/Lists!)
        DispatchQueue.main.async {
            self.logStore.entries.insert(entry, at: 0)
            if self.logStore.entries.count > 150 {
                self.logStore.entries.removeLast(self.logStore.entries.count - 150)
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BeeBLEManager: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        internalRestores += 1
        let restoreNum = internalRestores
        DispatchQueue.main.async { self.backgroundRestoreCount = restoreNum }

        appendLog("RESTORE", "系统后台拉起 willRestoreState (#\(restoreNum))")
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let restored = peripherals.first {
            self.peripheral = restored
            restored.delegate = self
            UserDefaults.standard.set(restored.identifier.uuidString, forKey: Self.keyPeripheralUUID)
            appendLog("RESTORE", "找回托管外设 \(restored.identifier.uuidString.prefix(8))… state=\(restored.state.rawValue)")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            appendLog("BLE", "系统蓝牙已就绪 (poweredOn)")
            if let p = self.peripheral {
                if p.state == .connected {
                    startDiscoveryOrHandshake(for: p)
                } else if internalAutoReconnect {
                    armPersistentConnect(to: p, reason: "蓝牙就绪后自动接续")
                }
            } else if internalAutoReconnect, let saved = retrieveSavedPeripheral() {
                armPersistentConnect(to: saved, reason: "启动自动回连已绑 Bee")
            } else {
                DispatchQueue.main.async { self.phase = .idle }
            }
        case .poweredOff:
            appendLog("WARN", "iPhone 蓝牙已关闭")
            flushSegmentAndRefreshUI(reason: "蓝牙关闭")
            scheduleDisconnectAlertIfNeeded()
            DispatchQueue.main.async { self.phase = .bluetoothUnavailable }
        case .unauthorized:
            appendLog("ERR", "蓝牙权限未授予，请在 iOS 设置中允许蓝牙权限")
            DispatchQueue.main.async { self.phase = .bluetoothUnavailable }
        default:
            DispatchQueue.main.async { self.phase = .bluetoothUnavailable }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let match = BeeProtocol.looksLikeBee(name: peripheral.name, advertisementData: advertisementData)
        guard match.matched else { return }

        central.stopScan()
        DispatchQueue.main.async { self.isScanning = false }

        let bondedDesc = match.bondedFlag.map { $0 == 0 ? "未绑定(00)" : "已绑定(01)" } ?? "未知"
        appendLog("SCAN", "发现 Bee (\(peripheral.identifier.uuidString.prefix(8))…) RSSI=\(RSSI)dBm 绑定态=\(bondedDesc)")

        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.keyPeripheralUUID)
        armPersistentConnect(to: peripheral, reason: "扫描命中")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        lastBLEActivityAt = Date()
        pendingHeartbeatSentAt = nil
        cancelDisconnectAlert()
        appendLog("BLE", "GATT 连接成功 -> 开始发现服务")
        DispatchQueue.main.async {
            self.phase = .handshaking
            self.hasBondedPeripheral = true
        }
        startDiscoveryOrHandshake(for: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let desc = error?.localizedDescription ?? "未知错误"
        appendLog("WARN", "连接失败: \(desc)")
        if internalAutoReconnect {
            bleQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.internalAutoReconnect else { return }
                self.armPersistentConnect(to: peripheral, reason: "连接失败自动重试")
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let bgGuard = BackgroundTaskGuard(name: "dev.openbee.disconnect")

        internalDisconnects += 1
        let discCount = internalDisconnects
        DispatchQueue.main.async {
            self.disconnectCount = discCount
            self.isRecordingVoiceMemo = false
        }

        internalVoiceMemoActive = false
        voiceMemoFinishWorkItem?.cancel()
        pendingMuteSealWorkItem?.cancel()
        pendingMuteSealWorkItem = nil
        cancelHandshakeTimeout()

        let desc = error?.localizedDescription ?? "正常断开"
        appendLog("DISC", "蓝牙断开 (#\(discCount)): \(desc)")
        adtsDecoder.reset()
        speechVAD.reset(preserveNoiseFloor: true)
        writer.clearPreRollBuffer()
        flushSegmentAndRefreshUI(reason: "断连自动封存")
        self.controlChar = nil
        self.audioChar = nil
        self.handshakeStep = .none
        self.pendingHeartbeatSentAt = nil

        if internalAutoReconnect && central.state == .poweredOn {
            armPersistentConnect(to: peripheral, reason: "断线自动重连")
            scheduleDisconnectAlertIfNeeded {
                bgGuard.end()
            }
        } else {
            DispatchQueue.main.async { self.phase = .idle }
            bgGuard.end()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BeeBLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            appendLog("ERR", "发现服务失败: \(error.localizedDescription)")
            triggerHandshakeRecoveryOnQueue(for: peripheral, reason: "发现服务失败")
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == BeeProtocol.serviceUUID }) else {
            appendLog("ERR", "未找到 Bee 主服务 UUID")
            triggerHandshakeRecoveryOnQueue(for: peripheral, reason: "未找到 Bee 主服务")
            return
        }
        peripheral.discoverCharacteristics(
            [BeeProtocol.controlCharacteristicUUID, BeeProtocol.audioCharacteristicUUID],
            for: service
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            appendLog("ERR", "发现特征失败: \(error.localizedDescription)")
            triggerHandshakeRecoveryOnQueue(for: peripheral, reason: "发现特征失败")
            return
        }
        guard let chars = service.characteristics else {
            triggerHandshakeRecoveryOnQueue(for: peripheral, reason: "服务特征为空")
            return
        }
        bindCharacteristics(chars, on: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            if characteristic.uuid == BeeProtocol.controlCharacteristicUUID, controlNotifyRetries < 5 {
                controlNotifyRetries += 1
                let attempt = controlNotifyRetries
                // Extend handshake timeout slightly while waiting on iOS system pairing dialog
                armHandshakeTimeout(for: peripheral)
                appendLog("PAIR", "等待配对/加密授权重试 (\(attempt)/5): \(error.localizedDescription)")
                bleQueue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                    guard let self, peripheral.state == .connected else { return }
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                return
            }
            appendLog("ERR", "订阅特征 \(characteristic.uuid.uuidString.prefix(8)) 失败: \(error.localizedDescription)")
            if characteristic.uuid == BeeProtocol.controlCharacteristicUUID {
                triggerHandshakeRecoveryOnQueue(for: peripheral, reason: "控制通道订阅重试耗尽")
            }
            return
        }

        if characteristic.uuid == BeeProtocol.controlCharacteristicUUID, characteristic.isNotifying {
            appendLog("BLE", "控制通道加密配对就绪")
            beginProtocolHandshake(on: peripheral)
        } else if characteristic.uuid == BeeProtocol.audioCharacteristicUUID, characteristic.isNotifying {
            appendLog("AUDIO", "音频通知通道已激活")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            appendLog("ERR", "读取特征回调错误: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }

        if characteristic.uuid == BeeProtocol.audioCharacteristicUUID {
            handleAudioPacket(data)
        } else if characteristic.uuid == BeeProtocol.controlCharacteristicUUID {
            handleControlNotification(data, on: peripheral)
        }
    }
}
