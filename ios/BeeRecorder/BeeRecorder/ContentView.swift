// Precision monochrome pocket field recorder for Bee wearables.

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var ble = BeeBLEManager.shared
    @StateObject private var player = AudioPreviewPlayer()
    @State private var showSettingsSheet = false

    private static let recordAccent = Color(red: 0.88, green: 0.24, blue: 0.24)
    private static let markAccent = Color(red: 0.85, green: 0.49, blue: 0.08)
    private static let memoAccent = Color(red: 0.16, green: 0.47, blue: 0.90)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HeroInstrumentCard(
                    ble: ble,
                    recordAccent: Self.recordAccent,
                    markAccent: Self.markAccent,
                    memoAccent: Self.memoAccent
                )
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 12)

                RecordingsListView(
                    ble: ble,
                    player: player,
                    bottomClearance: player.currentSegment != nil ? 222 : 12,
                    recordAccent: Self.recordAccent,
                    markAccent: Self.markAccent,
                    memoAccent: Self.memoAccent
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    if let seg = player.currentSegment {
                        FloatingAudioPlayerCard(
                            player: player,
                            markers: ble.bookmarkMarkers(for: seg, effectiveDuration: player.duration),
                            markAccent: Self.markAccent,
                            memoAccent: Self.memoAccent,
                            onDeleteMarker: { epochMs in
                                ble.deleteBookmark(epochMs: epochMs)
                            }
                        )
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.spring(duration: 0.28, bounce: 0.1), value: player.currentSegment != nil)
            }
            .navigationTitle("Bee")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel("设置")
                }
            }
            .sheet(isPresented: $showSettingsSheet) {
                SettingsSheetView(ble: ble)
            }
            .alert("播放提示", isPresented: Binding(
                get: { player.errorMessage != nil },
                set: { if !$0 { player.errorMessage = nil } }
            )) {
                Button("好的", role: .cancel) { player.errorMessage = nil }
            } message: {
                Text(player.errorMessage ?? "")
            }
            .onAppear {
                player.nextSegmentProvider = { [weak ble] finished in
                    ble?.nextContiguousSegment(after: finished)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    ble.onAppBecameActive()
                }
            }
        }
    }
}

// MARK: - Inline Clean Battery Readout (No cramped Liquid Glass circle)

private struct BatteryInlineLabel: View {
    @ObservedObject var ble: BeeBLEManager

    private var iconName: String {
        if ble.isCharging { return "battery.100.bolt" }
        guard let pct = ble.batteryPercent else { return "battery.0" }
        switch pct {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    private var iconColor: Color {
        if ble.isCharging { return .green }
        if let pct = ble.batteryPercent, pct <= 15 { return .red }
        return .secondary
    }

    var body: some View {
        Button {
            ble.probeNow()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.footnote)
                    .foregroundStyle(iconColor)
                Text(ble.isCharging ? "充电中" : (ble.batteryPercent.map { "\($0)%" } ?? "—"))
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(ble.isCharging ? Color.green : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Compact Static Top Status Card (Zero Layout Shift)

private struct HeroInstrumentCard: View {
    @ObservedObject var ble: BeeBLEManager
    let recordAccent: Color
    let markAccent: Color
    let memoAccent: Color

    @State private var splitFeedbackCount: Int = 0
    @State private var showSplitDone: Bool = false

    private static let presetBitrates = [16000, 24000, 32000, 48000, 64000]

    private var bitrateOptions: [Int] {
        if let cur = ble.audioBitrate, !Self.presetBitrates.contains(cur) {
            return ([cur] + Self.presetBitrates).sorted()
        }
        return Self.presetBitrates
    }

    private var bitrateCompactLabel: String {
        if let bps = ble.audioBitrate, bps > 0 {
            return "\(bps / 1000)k"
        }
        return "码率"
    }

    private func bitrateMenuLabel(_ bps: Int) -> String {
        let kbps = bps / 1000
        switch bps {
        case 16000: return "16 kbps · 省电"
        case 24000: return "24 kbps · 均衡"
        case 32000: return "32 kbps · 标准"
        case 48000: return "48 kbps · 高清"
        case 64000: return "64 kbps · 极清"
        default: return "\(kbps) kbps"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Top status row with un-cramped horizontal battery readout
            HStack(alignment: .center, spacing: 7) {
                HeroLiveStatusIndicator(
                    phase: ble.phase,
                    isRecordingVoiceMemo: ble.isRecordingVoiceMemo,
                    isInNightSleep: ble.isInNightSleep,
                    nightSleepStatusText: BeeBLEManager.recordScheduleSleepStatusLabel(
                        startMinute: ble.recordScheduleStartMinute,
                        endMinute: ble.recordScheduleEndMinute,
                        recordWeekdays: ble.recordScheduleWeekdays
                    ),
                    activeMeeting: ble.activeMeeting,
                    telemetry: ble.telemetry,
                    recordAccent: recordAccent,
                    markAccent: markAccent,
                    memoAccent: memoAccent
                )
                Spacer()
                if ble.isScanning || ble.phase == .connecting || ble.phase == .handshaking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    BatteryInlineLabel(ble: ble)
                }
            }

            // Compact Hero numeral + inline quick controls (bitrate & split)
            HStack(alignment: .center, spacing: 8) {
                HeroDurationDisplay(
                    telemetry: ble.telemetry,
                    isStreaming: ble.phase == .streaming
                )

                Spacer(minLength: 8)

                if ble.hasBondedPeripheral {
                    Menu {
                        ForEach(bitrateOptions, id: \.self) { bps in
                            Button {
                                ble.setAudioBitrate(bps)
                            } label: {
                                if ble.audioBitrate == bps {
                                    Label(bitrateMenuLabel(bps), systemImage: "checkmark")
                                } else {
                                    Text(bitrateMenuLabel(bps))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(bitrateCompactLabel)
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("录音码率")

                    Button {
                        ble.splitSegmentNow()
                        splitFeedbackCount += 1
                        withAnimation(.easeOut(duration: 0.16)) {
                            showSplitDone = true
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showSplitDone = false
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: showSplitDone ? "checkmark" : "scissors")
                                .font(.caption2.weight(.semibold))
                            Text(showSplitDone ? "已切段" : "切段")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(showSplitDone ? Color.green : Color.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        )
                        .opacity((ble.activeRecordingFileName == nil && !showSplitDone) ? 0.38 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .disabled(ble.activeRecordingFileName == nil && !showSplitDone)
                    .sensoryFeedback(.impact(weight: .medium), trigger: splitFeedbackCount)
                    .accessibilityLabel("立即切段保存")
                }
            }

            // Single-row compact action bar inside the top card (no scroll collapse, no bottom overlay)
            HeroActionRow(
                ble: ble,
                recordAccent: recordAccent,
                markAccent: markAccent
            )
            .padding(.top, 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}

// MARK: - Single-Row Compact Action Bar (Inside Top Hero Card)

private struct HeroActionRow: View {
    @ObservedObject var ble: BeeBLEManager
    let recordAccent: Color
    let markAccent: Color
    @State private var showSecretsImporter = false

    var body: some View {
        HStack(spacing: 8) {
            if !ble.hasBondedPeripheral && !ble.secretsLoaded {
                Button {
                    showSecretsImporter = true
                } label: {
                    Label("导入设备密钥", systemImage: "key.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(Color(white: 0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $showSecretsImporter) {
                    NavigationStack {
                        DeviceSecretsSettingsView(ble: ble, isModal: true)
                    }
                }
            } else if !ble.hasBondedPeripheral {
                Button {
                    ble.isScanning ? ble.stopScan() : ble.startScanAndPair()
                } label: {
                    Label(
                        ble.isScanning ? "停止扫描" : "绑定 Bee",
                        systemImage: "dot.radiowaves.left.and.right"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color(white: 0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            } else if let draft = ble.activeMeeting {
                Button {
                    ble.toggleMeetingPause(source: "manual_button")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: draft.isPaused ? "play.fill" : "pause.fill")
                            .font(.caption.weight(.bold))
                        Text(draft.isPaused ? "继续" : "暂停")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(draft.isPaused ? Color.white : Color.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(
                        draft.isPaused
                            ? AnyShapeStyle(markAccent)
                            : AnyShapeStyle(Color(.tertiarySystemFill)),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(draft.isPaused ? 0 : 0.08), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .light), trigger: draft.isPaused)

                Button {
                    ble.endMeeting(source: "manual_button")
                } label: {
                    Group {
                        if draft.isPaused {
                            Text("结束会议 · \(AdtsDurationCalculator.formatTime(draft.completedDurationSeconds))")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                        } else {
                            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                                let elapsed = draft.elapsedDuration(at: context.date)
                                Text("结束会议 · \(AdtsDurationCalculator.formatTime(elapsed))")
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        draft.isPaused
                            ? AnyShapeStyle(Color(.tertiarySystemFill))
                            : AnyShapeStyle(recordAccent),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(draft.isPaused ? 0.08 : 0), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .medium), trigger: ble.activeMeeting != nil)

                Button {
                    ble.markHighlightNow(source: "manual_button")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(markAccent)
                        if ble.todayBookmarkCount > 0 {
                            Text("\(ble.todayBookmarkCount)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.primary)
                        }
                    }
                    .padding(.horizontal, 13)
                    .frame(height: 36)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: ble.todayBookmarkCount)
                .accessibilityLabel("标重点")
            } else {
                Button {
                    ble.toggleDesiredRecording()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: ble.desiredRecording ? "stop.fill" : "record.circle")
                            .font(.caption.weight(.semibold))
                        Text(ble.desiredRecording ? "停止录音" : "开始录音")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(ble.desiredRecording ? Color.primary : Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(
                        ble.desiredRecording
                            ? AnyShapeStyle(Color(.tertiarySystemFill))
                            : AnyShapeStyle(recordAccent),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(ble.desiredRecording ? 0.08 : 0), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    ble.markHighlightNow(source: "manual_button")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(markAccent)
                        Text(ble.todayBookmarkCount > 0 ? "重点 · \(ble.todayBookmarkCount)" : "标重点")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: ble.todayBookmarkCount)

                Button {
                    ble.startMeeting(source: "manual_button")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2.wave.2")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("开始会议")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.impact(weight: .medium), trigger: ble.activeMeeting != nil)
                .accessibilityLabel("开始标记会议")
            }
        }
    }
}

/// Isolated Hero status indicator (reads 0.5s telemetry without re-rendering Hero controls).
private struct HeroLiveStatusIndicator: View {
    let phase: ConnectionPhase
    let isRecordingVoiceMemo: Bool
    let isInNightSleep: Bool
    let nightSleepStatusText: String
    let activeMeeting: ActiveMeetingDraft?
    @ObservedObject var telemetry: BeeLiveTelemetry
    let recordAccent: Color
    let markAccent: Color
    let memoAccent: Color

    private var dotColor: Color {
        if isRecordingVoiceMemo { return memoAccent }
        if isInNightSleep && phase == .connectedMuted { return Color.indigo.opacity(0.85) }
        if let draft = activeMeeting, draft.isPaused { return markAccent }
        if phase == .streaming {
            if telemetry.isVoiceGateStandby { return .green }
            if telemetry.silenceThresholdSeconds > 0 && telemetry.silenceElapsedSeconds >= 3 {
                return markAccent
            }
            return recordAccent
        }
        switch phase {
        case .connectedMuted, .waitingReconnect, .handshaking, .connecting, .scanning: return markAccent
        case .idle, .bluetoothUnavailable: return Color(.tertiaryLabel)
        case .streaming: return recordAccent
        }
    }

    private var labelText: String {
        if isRecordingVoiceMemo { return "语音备忘" }
        if isInNightSleep && phase == .connectedMuted { return nightSleepStatusText }
        if let draft = activeMeeting {
            if draft.isPaused { return "会议已暂停" }
            if phase == .streaming {
                if telemetry.silenceThresholdSeconds > 0 && telemetry.silenceElapsedSeconds >= 3 {
                    let cur = min(telemetry.silenceElapsedSeconds, telemetry.silenceThresholdSeconds)
                    return "会议中 · 安静 \(cur)/\(telemetry.silenceThresholdSeconds)s"
                }
                return "会议录音中"
            }
        }
        if phase == .streaming {
            if telemetry.isVoiceGateStandby { return "监听待命" }
            if telemetry.silenceThresholdSeconds > 0 && telemetry.silenceElapsedSeconds >= 3 {
                let cur = min(telemetry.silenceElapsedSeconds, telemetry.silenceThresholdSeconds)
                return "安静中 · \(cur)/\(telemetry.silenceThresholdSeconds)s"
            }
            return "录音中"
        }
        switch phase {
        case .connectedMuted: return "未录音"
        case .waitingReconnect: return "等待重连"
        case .scanning: return "搜索中…"
        case .connecting, .handshaking: return "连接中…"
        case .bluetoothUnavailable: return "蓝牙未开"
        case .idle: return "未绑定"
        case .streaming: return "录音中"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(labelText)
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// Isolated Hero timer: ticks at a rock-steady 1.000s cadence anchored to real audio frames,
/// pushing each new digit cleanly upward from the bottom.
private struct HeroDurationDisplay: View {
    @ObservedObject var telemetry: BeeLiveTelemetry
    let isStreaming: Bool

    @State private var displayedSeconds: Int = 0

    private var isLiveCounting: Bool {
        isStreaming && !telemetry.isVoiceGateStandby
    }

    private var rawAudioSeconds: Double {
        Double(telemetry.totalFrames * 1024) / Double(max(telemetry.sampleRate, 1))
    }

    private func syncDisplayedSeconds(allowInterpolate: Bool) {
        if telemetry.totalFrames == 0 {
            if displayedSeconds != 0 { displayedSeconds = 0 }
            return
        }
        var secs = rawAudioSeconds
        if allowInterpolate, let anchor = telemetry.lastPacketAt {
            let dt = Date().timeIntervalSince(anchor)
            secs += min(max(0, dt), 1.2)
        }
        let target = Int(secs.rounded(.down))
        if target > displayedSeconds {
            displayedSeconds = target
        }
    }

    var body: some View {
        Text(AdtsDurationCalculator.formatTime(Double(displayedSeconds)))
            .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
            .foregroundStyle(.primary)
            .contentTransition(.numericText(countsDown: true))
            .animation(.snappy(duration: 0.24, extraBounce: 0), value: displayedSeconds)
            .onAppear {
                syncDisplayedSeconds(allowInterpolate: isLiveCounting)
            }
            .onChange(of: telemetry.totalFrames) { _, _ in
                syncDisplayedSeconds(allowInterpolate: isLiveCounting)
            }
            .task(id: isLiveCounting) {
                syncDisplayedSeconds(allowInterpolate: isLiveCounting)
                guard isLiveCounting else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled else { break }
                    syncDisplayedSeconds(allowInterpolate: true)
                }
            }
    }
}

// MARK: - Date Formatting Helper

private enum DayDateHelper {
    private static let keyFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func todayKey(now: Date = Date()) -> String {
        keyFmt.string(from: now)
    }

    static func shortLabel(for dateKey: String, now: Date = Date()) -> String {
        let cal = Calendar.current
        let today = keyFmt.string(from: now)
        if dateKey == today { return "今天" }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           dateKey == keyFmt.string(from: yesterday) {
            return "昨天"
        }
        guard let date = keyFmt.date(from: dateKey) else { return dateKey }
        let curYear = cal.component(.year, from: now)
        let year = cal.component(.year, from: date)
        let month = cal.component(.month, from: date)
        let day = cal.component(.day, from: date)
        if year == curYear {
            return "\(month)月\(day)日"
        }
        return "\(year)/\(month)/\(day)"
    }
}

// MARK: - Day Meeting Span & List Grouping Model

private struct DayMeetingSpan: Identifiable, Equatable {
    enum Status: Equatable {
        case finished
        case recording
        case paused
    }

    let id: String
    let startEpochMs: Int64
    let endEpochMs: Int64
    let effectiveSegments: [BeeMeetingSegment]
    let status: Status

    var pauseCount: Int {
        max(0, effectiveSegments.count - 1)
    }

    var effectiveDurationSeconds: TimeInterval {
        effectiveSegments.reduce(0) { $0 + $1.durationSeconds }
    }

    func overlaps(segment: RecordedSegment, isLiveSegment: Bool, nowMs: Int64) -> Bool {
        if segment.isVoiceMemo { return false }
        let segStartMs = Int64((segment.createdAt.timeIntervalSince1970 * 1000.0).rounded())
        let rawDurMs = Int64((max(segment.durationSeconds, 0) * 1000.0).rounded())
        let segEndMs = isLiveSegment ? max(segStartMs + rawDurMs, nowMs) : (segStartMs + max(rawDurMs, 1000))
        let segDurMs = max(segEndMs - segStartMs, 1000)

        // While a meeting is actively recording, any newly-opened live chunk that started at or
        // after the active interval belongs immediately to this live meeting (even at 0..3s).
        if status == .recording && isLiveSegment,
           let curIv = effectiveSegments.last,
           segEndMs >= curIv.startEpochMs && segStartMs >= (curIv.startEpochMs - 2500) {
            return true
        }

        // For ended/paused meetings (or sealed chunks), require real interior overlap (>= 3.5s,
        // or >= 50% of short chunks) so a post-meeting chunk whose whole-second filename or 2s
        // VAD pre-roll barely touches `endEpochMs` is NEVER falsely absorbed into the ended meeting.
        var totalOverlapMs: Int64 = 0
        for iv in effectiveSegments {
            let lo = max(segStartMs, iv.startEpochMs)
            let hi = min(segEndMs, iv.endEpochMs)
            if hi > lo {
                totalOverlapMs += (hi - lo)
            }
        }
        let minRequiredMs = min(Int64(3500), max(Int64(1000), segDurMs / 2))
        return totalOverlapMs >= minRequiredMs
    }

    var headerTitleText: String {
        let startStr = Self.hhmmFmt.string(from: Date(timeIntervalSince1970: Double(startEpochMs) / 1000.0))
        switch status {
        case .recording:
            return "会议进行中 · \(startStr) 起"
        case .paused:
            return "会议已暂停 · \(startStr) 起"
        case .finished:
            let endStr = Self.hhmmFmt.string(from: Date(timeIntervalSince1970: Double(endEpochMs) / 1000.0))
            return startStr == endStr ? "会议 · \(startStr)" : "会议 · \(startStr)–\(endStr)"
        }
    }

    func headerMetaText(segmentCount: Int) -> String {
        switch status {
        case .recording, .paused:
            return segmentCount > 0 ? "\(segmentCount) 段" : "等待人声"
        case .finished:
            let durStr = AdtsDurationCalculator.formatTime(effectiveDurationSeconds)
            let prefix = pauseCount > 0 ? "有效 \(durStr)" : durStr
            return segmentCount > 0 ? "\(prefix) · \(segmentCount) 段" : prefix
        }
    }

    private static let hhmmFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()
}

private enum DayListBlock: Identifiable {
    case meeting(blockID: String, anchorMs: Int64, span: DayMeetingSpan, segments: [RecordedSegment])
    case regular(blockID: String, anchorMs: Int64, segments: [RecordedSegment])

    var id: String {
        switch self {
        case .meeting(let blockID, _, _, _): return blockID
        case .regular(let blockID, _, _): return blockID
        }
    }

    var anchorMs: Int64 {
        switch self {
        case .meeting(_, let ms, _, _): return ms
        case .regular(_, let ms, _): return ms
        }
    }
}

// MARK: - Single-Day Recordings List + Quick Day Switcher + 24h Side Timeline

private struct RecordingsListView: View {
    @ObservedObject var ble: BeeBLEManager
    @ObservedObject var player: AudioPreviewPlayer
    let bottomClearance: CGFloat
    let recordAccent: Color
    let markAccent: Color
    let memoAccent: Color

    @State private var selectedDateKey: String = ""
    @State private var hasUserPickedDate = false

    private static let dayParseFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func dayBoundsMs(for dateKey: String) -> (startMs: Int64, endMs: Int64) {
        let cal = Calendar.current
        let base = Self.dayParseFmt.date(from: dateKey) ?? Date()
        let start = cal.startOfDay(for: base)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return (
            Int64((start.timeIntervalSince1970 * 1000.0).rounded()),
            Int64((end.timeIntervalSince1970 * 1000.0).rounded())
        )
    }

    private var todayKey: String {
        DayDateHelper.todayKey()
    }

    private var availableDateKeys: [String] {
        var keys = Set(ble.segments.map(\.dateFolder))
        for m in ble.meetings {
            keys.insert(m.dateFolder)
        }
        if let draft = ble.activeMeeting {
            let d = Date(timeIntervalSince1970: Double(draft.startedAtEpochMs) / 1000.0)
            keys.insert(Self.dayParseFmt.string(from: d))
        }
        keys.insert(todayKey)
        return keys.sorted(by: <)
    }

    private var activeDateKey: String {
        if !selectedDateKey.isEmpty && availableDateKeys.contains(selectedDateKey) {
            return selectedDateKey
        }
        if ble.activeMeeting != nil || ble.segments.contains(where: { $0.dateFolder == todayKey }) || ble.meetings.contains(where: { $0.dateFolder == todayKey }) {
            return todayKey
        }
        return ble.segments.first?.dateFolder ?? ble.meetings.last?.dateFolder ?? todayKey
    }

    private var activeDaySegments: [RecordedSegment] {
        let key = activeDateKey
        return ble.segments.filter { $0.dateFolder == key }
    }

    private var activeDayBookmarks: [BeeBookmark] {
        let key = activeDateKey
        return ble.bookmarks.filter { $0.ts.hasPrefix(key) }
    }

    private var activeDayMeetings: [DayMeetingSpan] {
        let bounds = dayBoundsMs(for: activeDateKey)
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        var list: [DayMeetingSpan] = []

        let daySegs = activeDaySegments
        for m in ble.meetings where m.endEpochMs > bounds.startMs && m.startEpochMs < bounds.endMs {
            // Finished meetings only exist when at least one valid audio slice belongs to them
            guard daySegs.contains(where: { m.overlaps(segment: $0) }) else { continue }
            list.append(
                DayMeetingSpan(
                    id: m.id,
                    startEpochMs: m.startEpochMs,
                    endEpochMs: m.endEpochMs,
                    effectiveSegments: m.effectiveSegments,
                    status: .finished
                )
            )
        }

        if let draft = ble.activeMeeting {
            var eff = draft.completedSegments
            if let curStart = draft.currentSegmentStartEpochMs {
                eff.append(BeeMeetingSegment(startEpochMs: curStart, endEpochMs: max(curStart + 1000, nowMs)))
            }
            let lastEnd = draft.isPaused
                ? max(draft.startedAtEpochMs + 1000, eff.last?.endEpochMs ?? (draft.startedAtEpochMs + 1000))
                : max(draft.startedAtEpochMs + 1000, nowMs)
            if lastEnd > bounds.startMs && draft.startedAtEpochMs < bounds.endMs {
                list.append(
                    DayMeetingSpan(
                        id: "active-\(draft.startedAtEpochMs)",
                        startEpochMs: draft.startedAtEpochMs,
                        endEpochMs: lastEnd,
                        effectiveSegments: eff.isEmpty
                            ? [BeeMeetingSegment(startEpochMs: draft.startedAtEpochMs, endEpochMs: lastEnd)]
                            : eff,
                        status: draft.isPaused ? .paused : .recording
                    )
                )
            }
        }

        return list.sorted { $0.startEpochMs > $1.startEpochMs }
    }

    private var activeDayBlocks: [DayListBlock] {
        let segs = activeDaySegments
        let meetings = activeDayMeetings
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        var blocks: [DayListBlock] = []
        var matchedMeetingIDs = Set<String>()

        var currentMeeting: DayMeetingSpan? = nil
        var currentRun: [RecordedSegment] = []
        var hasOpenRun = false
        var blockIndex = 0

        func flushRun() {
            guard hasOpenRun, !currentRun.isEmpty else { return }
            let firstMs = Int64((currentRun[0].createdAt.timeIntervalSince1970 * 1000.0).rounded())
            let anchorFile = currentRun.last?.fileName ?? currentRun[0].fileName
            if let mtg = currentMeeting {
                matchedMeetingIDs.insert(mtg.id)
                blocks.append(
                    .meeting(
                        blockID: "mtg-\(mtg.id)-\(anchorFile)",
                        anchorMs: max(firstMs, mtg.endEpochMs),
                        span: mtg,
                        segments: currentRun
                    )
                )
            } else {
                blocks.append(
                    .regular(
                        blockID: "reg-\(anchorFile)",
                        anchorMs: firstMs,
                        segments: currentRun
                    )
                )
            }
            blockIndex += 1
            currentRun = []
            currentMeeting = nil
            hasOpenRun = false
        }

        for seg in segs {
            let isLive = (ble.activeRecordingFileName == seg.fileName)
            let matched = meetings.first { $0.overlaps(segment: seg, isLiveSegment: isLive, nowMs: nowMs) }
            if !hasOpenRun {
                currentMeeting = matched
                currentRun = [seg]
                hasOpenRun = true
            } else if currentMeeting?.id == matched?.id {
                currentRun.append(seg)
            } else {
                flushRun()
                currentMeeting = matched
                currentRun = [seg]
                hasOpenRun = true
            }
        }
        flushRun()

        // Include ONLY active (recording/paused) meetings that have 0 audio slices yet (e.g. just tapped "开始会议")
        var unmatchedBlocks: [DayListBlock] = []
        for mtg in meetings where mtg.status != .finished && !matchedMeetingIDs.contains(mtg.id) {
            unmatchedBlocks.append(
                .meeting(
                    blockID: "mtg-empty-\(mtg.id)",
                    anchorMs: mtg.endEpochMs,
                    span: mtg,
                    segments: []
                )
            )
        }
        if !unmatchedBlocks.isEmpty {
            blocks.append(contentsOf: unmatchedBlocks)
            blocks.sort { $0.anchorMs > $1.anchorMs }
        }
        return blocks
    }

    private var liveRecordingDateKey: String? {
        if let draft = ble.activeMeeting, !draft.isPaused {
            let d = Date(timeIntervalSince1970: Double(draft.startedAtEpochMs) / 1000.0)
            return Self.dayParseFmt.string(from: d)
        }
        guard let active = ble.activeRecordingFileName else { return nil }
        return ble.segments.first(where: { $0.fileName == active })?.dateFolder
    }

    private var segmentCountsByDate: [String: Int] {
        Dictionary(grouping: ble.segments, by: \.dateFolder).mapValues(\.count)
    }

    var body: some View {
        if ble.segments.isEmpty && ble.meetings.isEmpty && ble.activeMeeting == nil {
            ContentUnavailableView(
                "还没有录音",
                systemImage: "waveform",
                description: Text("连上 Bee 说话即自动录音，长按机身键可随时留下一条语音备忘。")
            )
        } else {
            VStack(spacing: 0) {
                DaySwitcherBar(
                    dateKeys: availableDateKeys,
                    selectedDateKey: activeDateKey,
                    liveRecordingDateKey: liveRecordingDateKey,
                    isLiveMemo: ble.isRecordingVoiceMemo,
                    memoAccent: memoAccent,
                    segmentCountForSelectedDay: activeDaySegments.count,
                    segmentCountsByDate: segmentCountsByDate,
                    onSelectDate: { key in
                        withAnimation(.snappy(duration: 0.2)) {
                            selectedDateKey = key
                            hasUserPickedDate = true
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 6)

                ScrollViewReader { proxy in
                    HStack(spacing: 0) {
                        let dayBounds = dayBoundsMs(for: activeDateKey)
                        let dayMeetings = activeDayMeetings
                        let dayBlocks = activeDayBlocks
                        DayTimelineRail(
                            selectedDateKey: activeDateKey,
                            isToday: activeDateKey == todayKey,
                            dayStartMs: dayBounds.startMs,
                            daySegments: activeDaySegments,
                            dayBookmarks: activeDayBookmarks,
                            dayMeetings: dayMeetings,
                            activeFileName: ble.activeRecordingFileName,
                            playingFileName: player.currentSegment?.fileName,
                            recordAccent: recordAccent,
                            markAccent: markAccent,
                            memoAccent: memoAccent,
                            onSelectTarget: { targetID, animated in
                                if animated {
                                    withAnimation(.easeInOut(duration: 0.22)) {
                                        proxy.scrollTo(targetID, anchor: .center)
                                    }
                                } else {
                                    proxy.scrollTo(targetID, anchor: .center)
                                }
                            }
                        )
                        .padding(.leading, 8)
                        .padding(.vertical, 8)
                        .zIndex(10)

                        if dayBlocks.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "waveform")
                                    .font(.title2)
                                    .foregroundStyle(.tertiary)
                                Text("\(DayDateHelper.shortLabel(for: activeDateKey))还没有录音")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                if activeDateKey == todayKey {
                                    Text("连上 Bee 说话即自动录音")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(.bottom, bottomClearance)
                        } else {
                            List {
                                ForEach(dayBlocks) { block in
                                    switch block {
                                    case .regular(_, _, let segs):
                                        Section {
                                            ForEach(segs) { seg in
                                                recordingRow(for: seg, meetingBarColor: nil)
                                            }
                                        }
                                    case .meeting(_, _, let span, let segs):
                                        let barColor: Color = {
                                            switch span.status {
                                            case .recording: return recordAccent
                                            case .paused: return markAccent
                                            case .finished: return Color.primary.opacity(0.28)
                                            }
                                        }()
                                        Section {
                                            if segs.isEmpty {
                                                EmptyMeetingPlaceholderRow(
                                                    status: span.status,
                                                    barColor: barColor
                                                )
                                                .id("meeting-\(span.id)")
                                                .listRowBackground(Color(.secondarySystemGroupedBackground))
                                            } else {
                                                ForEach(segs) { seg in
                                                    recordingRow(for: seg, meetingBarColor: barColor)
                                                }
                                            }
                                        } header: {
                                            MeetingGroupHeaderView(
                                                span: span,
                                                segmentCount: segs.count,
                                                recordAccent: recordAccent,
                                                markAccent: markAccent
                                            )
                                            .textCase(nil)
                                            .id("meeting-hdr-\(span.id)")
                                        }
                                    }
                                }
                            }
                            .listStyle(.insetGrouped)
                            .listSectionSpacing(12)
                            .scrollContentBackground(.hidden)
                            .contentMargins(.top, 4, for: .scrollContent)
                            .contentMargins(.leading, 8, for: .scrollContent)
                            .contentMargins(.bottom, bottomClearance, for: .scrollContent)
                            .refreshable {
                                ble.refreshSegments()
                            }
                            .onChange(of: activeDateKey) { _, _ in
                                if let first = activeDaySegments.first {
                                    proxy.scrollTo(first.fileName, anchor: .top)
                                }
                            }
                        }
                    }
                }
            }
            .onAppear {
                if selectedDateKey.isEmpty {
                    selectedDateKey = activeDateKey
                }
            }
            .onChange(of: availableDateKeys) { _, newKeys in
                if !selectedDateKey.isEmpty && !newKeys.contains(selectedDateKey) {
                    selectedDateKey = ble.segments.first?.dateFolder ?? todayKey
                    hasUserPickedDate = false
                }
            }
            .onChange(of: ble.segments.first?.dateFolder) { _, latestDate in
                if !hasUserPickedDate, let latestDate {
                    selectedDateKey = latestDate
                }
            }
        }
    }

    @ViewBuilder
    private func recordingRow(for seg: RecordedSegment, meetingBarColor: Color?) -> some View {
        let isCurActive = (player.currentSegment?.fileName == seg.fileName)
        RecordingRowView(
            segment: seg,
            isLiveRecording: ble.activeRecordingFileName == seg.fileName,
            isActive: isCurActive,
            isPlaying: player.playingURL?.lastPathComponent == seg.fileName,
            bookmarkCount: ble.bookmarkMarkers(for: seg).count,
            meetingBarColor: meetingBarColor,
            playbackClock: isCurActive ? player.clock : nil,
            playbackTotalDuration: isCurActive ? max(player.duration, seg.durationSeconds, 0.1) : max(seg.durationSeconds, 0.1),
            telemetry: ble.telemetry,
            recordAccent: recordAccent,
            markAccent: markAccent,
            memoAccent: memoAccent,
            onTogglePlay: { player.togglePlay(segment: seg) }
        )
        .id(seg.fileName)
        .listRowBackground(
            player.currentSegment?.fileName == seg.fileName
                ? Color.primary.opacity(0.05)
                : Color(.secondarySystemGroupedBackground)
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                if player.currentSegment?.fileName == seg.fileName {
                    player.stop()
                }
                ble.deleteSegment(seg)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}

private struct MeetingGroupHeaderView: View {
    let span: DayMeetingSpan
    let segmentCount: Int
    let recordAccent: Color
    let markAccent: Color

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            switch span.status {
            case .recording:
                Circle()
                    .fill(recordAccent)
                    .frame(width: 6, height: 6)
            case .paused:
                Circle()
                    .fill(markAccent)
                    .frame(width: 6, height: 6)
            case .finished:
                Image(systemName: "person.2.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.75))
            }

            Text(span.headerTitleText)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(span.status == .recording ? recordAccent : (span.status == .paused ? markAccent : .primary))

            Spacer(minLength: 8)

            Text(span.headerMetaText(segmentCount: segmentCount))
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.top, 2)
        .padding(.bottom, 3)
    }
}

private struct EmptyMeetingPlaceholderRow: View {
    let status: DayMeetingSpan.Status
    let barColor: Color

    private var labelText: String {
        switch status {
        case .recording:
            return "正在监听人声，说话即自动归入本场会议"
        case .paused:
            return "会议已暂停，点顶部「继续会议」恢复录音"
        case .finished:
            return "本场会议时间窗内无独立录音切片"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Capsule()
                .fill(barColor)
                .frame(width: 2.5, height: 22)
            Text(labelText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Quick Day Switcher Bar

private struct DaySwitcherBar: View {
    let dateKeys: [String]
    let selectedDateKey: String
    let liveRecordingDateKey: String?
    let isLiveMemo: Bool
    let memoAccent: Color
    let segmentCountForSelectedDay: Int
    let segmentCountsByDate: [String: Int]
    let onSelectDate: (String) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(dateKeys, id: \.self) { key in
                            let isSelected = (key == selectedDateKey)
                            let isLiveDay = (key == liveRecordingDateKey)
                            Button {
                                onSelectDate(key)
                            } label: {
                                HStack(spacing: 4) {
                                    if isLiveDay {
                                        Circle()
                                            .fill(isLiveMemo ? memoAccent : Color.green)
                                            .frame(width: 5, height: 5)
                                    }
                                    Text(DayDateHelper.shortLabel(for: key))
                                        .font(.caption.weight(isSelected ? .semibold : .medium).monospacedDigit())
                                }
                                .foregroundStyle(isSelected ? Color(.systemBackground) : Color.secondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected
                                        ? AnyShapeStyle(Color.primary)
                                        : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            Color.primary.opacity(isSelected ? 0 : 0.07),
                                            lineWidth: 0.5
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .id(key)
                        }
                    }
                    .padding(.vertical, 1)
                    .padding(.leading, dateKeys.count > 4 ? 10 : 0)
                    .padding(.trailing, dateKeys.count > 4 ? 10 : 4)
                }
                .mask {
                    if dateKeys.count > 4 {
                        HStack(spacing: 0) {
                            LinearGradient(
                                colors: [.clear, .black],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 14)
                            Color.black
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 14)
                        }
                    } else {
                        Color.black
                    }
                }
                .onAppear {
                    proxy.scrollTo(selectedDateKey, anchor: .trailing)
                }
                .onChange(of: selectedDateKey) { _, newKey in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newKey, anchor: .center)
                    }
                }
            }

            HStack(spacing: 6) {
                Text("\(segmentCountForSelectedDay) 段")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)

                if dateKeys.count > 4 {
                    Menu {
                        ForEach(dateKeys.reversed(), id: \.self) { key in
                            let count = segmentCountsByDate[key] ?? 0
                            Button {
                                onSelectDate(key)
                            } label: {
                                let label = "\(DayDateHelper.shortLabel(for: key)) (\(count) 段)"
                                if key == selectedDateKey {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "calendar")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color(.secondarySystemGroupedBackground), in: Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .tint(.secondary)
                    .accessibilityLabel("选择日期")
                }
            }
        }
        .sensoryFeedback(.selection, trigger: selectedDateKey)
    }
}

// MARK: - 24-Hour Reverse-Chronological Side Timeline Rail with Scrubbing Thumb

private struct DayTimelineRail: View {
    let selectedDateKey: String
    let isToday: Bool
    let dayStartMs: Int64
    let daySegments: [RecordedSegment]
    let dayBookmarks: [BeeBookmark]
    let dayMeetings: [DayMeetingSpan]
    let activeFileName: String?
    let playingFileName: String?
    let recordAccent: Color
    let markAccent: Color
    let memoAccent: Color
    let onSelectTarget: (String, Bool) -> Void

    @State private var isScrubbing = false
    @State private var scrubSeconds: Double? = nil
    @State private var lastScrolledTargetID: String? = nil

    private static let daySeconds: Double = 86_400.0
    private static let hourTicks: [Int] = [24, 18, 12, 6, 0]

    private func secondsSinceMidnight(_ date: Date) -> Double {
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute, .second], from: date)
        return Double((comps.hour ?? 0) * 3600 + (comps.minute ?? 0) * 60 + (comps.second ?? 0))
    }

    private func clampedDaySeconds(epochMs: Int64) -> Double {
        let sec = Double(epochMs - dayStartMs) / 1000.0
        return min(max(sec, 0), Self.daySeconds)
    }

    /// Reverse-chronological mapping: 24:00 at top (y = 0), 00:00 at bottom (y = height).
    private func yPosition(forSeconds sec: Double, height: CGFloat) -> CGFloat {
        let frac = min(max(sec / Self.daySeconds, 0), 1)
        return CGFloat(1.0 - frac) * height
    }

    private func formatHourMinute(_ sec: Double) -> String {
        let clamped = min(max(Int(sec.rounded()), 0), 86_399)
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        return String(format: "%02d:%02d", h, m)
    }

    private func nearestScrollTarget(toSeconds targetSec: Double) -> (id: String, midSec: Double)? {
        var best: (id: String, midSec: Double, dist: Double)? = nil
        for seg in daySegments {
            let mid = secondsSinceMidnight(seg.createdAt) + seg.durationSeconds * 0.5
            let d = abs(mid - targetSec)
            if best == nil || d < best!.dist {
                best = (seg.fileName, mid, d)
            }
        }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        for mtg in dayMeetings {
            let s = clampedDaySeconds(epochMs: mtg.startEpochMs)
            let e = clampedDaySeconds(epochMs: mtg.endEpochMs)
            let mid = (s + e) * 0.5
            let hasSeg = daySegments.contains { seg in
                mtg.overlaps(segment: seg, isLiveSegment: seg.fileName == activeFileName, nowMs: nowMs)
            }
            if !hasSeg {
                let d = abs(mid - targetSec)
                if best == nil || d < best!.dist {
                    best = ("meeting-\(mtg.id)", mid, d)
                }
            }
        }
        return best.map { ($0.id, $0.midSec) }
    }

    private func meeting(nearSeconds targetSec: Double) -> DayMeetingSpan? {
        dayMeetings.first { mtg in
            let s = clampedDaySeconds(epochMs: mtg.startEpochMs)
            let e = max(clampedDaySeconds(epochMs: mtg.endEpochMs), s + 60.0)
            return targetSec >= (s - 45.0) && targetSec <= (e + 45.0)
        }
    }

    private func hasRecording(nearSeconds targetSec: Double) -> Bool {
        daySegments.contains { seg in
            let start = secondsSinceMidnight(seg.createdAt)
            let end = start + max(seg.durationSeconds, 60.0)
            return targetSec >= (start - 90.0) && targetSec <= (end + 90.0)
        }
    }

    private var restingSeconds: Double {
        if let playing = playingFileName,
           let seg = daySegments.first(where: { $0.fileName == playing }) {
            return secondsSinceMidnight(seg.createdAt) + seg.durationSeconds * 0.5
        }
        if let active = activeFileName,
           let seg = daySegments.first(where: { $0.fileName == active }) {
            return secondsSinceMidnight(seg.createdAt) + seg.durationSeconds * 0.5
        }
        if let liveMtg = dayMeetings.first(where: { $0.status != .finished }) {
            return clampedDaySeconds(epochMs: liveMtg.endEpochMs)
        }
        if let latest = daySegments.first {
            return secondsSinceMidnight(latest.createdAt) + latest.durationSeconds * 0.5
        }
        if let latestMtg = dayMeetings.first {
            return (clampedDaySeconds(epochMs: latestMtg.startEpochMs) + clampedDaySeconds(epochMs: latestMtg.endEpochMs)) * 0.5
        }
        return isToday ? secondsSinceMidnight(Date()) : 43_200.0
    }

    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height, 1)
            let trackX: CGFloat = 25
            let trackW: CGFloat = 6
            let currentSec = scrubSeconds ?? restingSeconds
            let rawThumbY = yPosition(forSeconds: currentSec, height: height)
            let thumbY = min(max(rawThumbY, 8), height - 8)
            let showThumb = !daySegments.isEmpty || !dayMeetings.isEmpty || isToday

            ZStack(alignment: .topLeading) {
                // Reverse-chronological hour labels (24 at top -> 00 at bottom)
                ForEach(Self.hourTicks, id: \.self) { hour in
                    let y = yPosition(forSeconds: Double(hour) * 3600.0, height: height)
                    Text(String(format: "%02d", hour))
                        .font(.system(size: 9, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .position(x: 10, y: min(max(y, 6), height - 6))
                }

                // 24h vertical timeline canvas (muted track + meeting brackets + recorded blocks + bookmark dots + now hairline)
                Canvas { ctx, size in
                    let railRect = CGRect(x: trackX - trackW / 2, y: 0, width: trackW, height: size.height)
                    ctx.fill(
                        Path(roundedRect: railRect, cornerRadius: trackW / 2),
                        with: .color(Color(.tertiarySystemFill))
                    )

                    // Subtle 6-hour tick notches
                    for hour in [18, 12, 6] {
                        let y = yPosition(forSeconds: Double(hour) * 3600.0, height: size.height)
                        let notch = CGRect(x: trackX - trackW / 2 - 2, y: y - 0.5, width: trackW + 4, height: 1)
                        ctx.fill(Path(notch), with: .color(Color(.separator).opacity(0.4)))
                    }

                    // Recorded segments for the selected day (solid ink blocks; live = green, memo = blue, playing = accent)
                    for seg in daySegments {
                        let startSec = secondsSinceMidnight(seg.createdAt)
                        let dur = max(seg.durationSeconds, 60.0)
                        let endSec = min(startSec + dur, Self.daySeconds)
                        let yTop = yPosition(forSeconds: endSec, height: size.height)
                        let yBottom = yPosition(forSeconds: startSec, height: size.height)
                        let h = max(yBottom - yTop, 3.0)
                        let clampedTop = min(max(yTop, 0), max(size.height - h, 0))
                        let rect = CGRect(x: trackX - trackW / 2, y: clampedTop, width: trackW, height: min(h, size.height - clampedTop))

                        let fill: Color
                        if seg.fileName == activeFileName {
                            fill = seg.isVoiceMemo ? memoAccent : .green
                        } else if seg.fileName == playingFileName {
                            fill = markAccent
                        } else if seg.isVoiceMemo {
                            fill = memoAccent.opacity(0.85)
                        } else {
                            fill = Color(.label).opacity(0.75)
                        }
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(fill))
                    }

                    // Meeting spans on the right side of the track (clean red bar; paused = soft red)
                    for mtg in dayMeetings {
                        let startSec = clampedDaySeconds(epochMs: mtg.startEpochMs)
                        let endSec = min(max(clampedDaySeconds(epochMs: mtg.endEpochMs), startSec + 60.0), Self.daySeconds)
                        let yTop = yPosition(forSeconds: endSec, height: size.height)
                        let yBottom = yPosition(forSeconds: startSec, height: size.height)
                        let spanH = max(yBottom - yTop, 5.0)
                        let clampedTop = min(max(yTop, 0), max(size.height - spanH, 0))
                        let actualH = min(spanH, size.height - clampedTop)

                        let barColor = mtg.status == .paused ? recordAccent.opacity(0.55) : recordAccent
                        let barRect = CGRect(
                            x: trackX + trackW / 2 + 2.5,
                            y: clampedTop,
                            width: 2.5,
                            height: actualH
                        )
                        ctx.fill(Path(roundedRect: barRect, cornerRadius: 1.25), with: .color(barColor))
                    }

                    // Bookmark highlight dots on the outer right edge of the track (amber/yellow)
                    for bm in dayBookmarks {
                        let date = Date(timeIntervalSince1970: Double(bm.epochMs) / 1000.0)
                        let sec = secondsSinceMidnight(date)
                        let y = yPosition(forSeconds: sec, height: size.height)
                        let dot = CGRect(x: trackX + trackW / 2 + 6.8, y: y - 2, width: 4, height: 4)
                        ctx.fill(Path(ellipseIn: dot), with: .color(markAccent))
                    }

                    // Current wall-clock time hairline (only shown for today)
                    if isToday {
                        let nowY = yPosition(forSeconds: secondsSinceMidnight(Date()), height: size.height)
                        let nowLine = CGRect(x: trackX - trackW / 2 - 3, y: nowY - 0.75, width: trackW + 6, height: 1.5)
                        ctx.fill(Path(roundedRect: nowLine, cornerRadius: 0.75), with: .color(.red.opacity(0.75)))
                    }
                }

                // Native-style draggable scrubber thumb
                if showThumb {
                    Circle()
                        .fill(Color(.systemBackground))
                        .frame(width: isScrubbing ? 18 : 13, height: isScrubbing ? 18 : 13)
                        .overlay(
                            Circle()
                                .strokeBorder(isScrubbing ? Color.primary : Color.primary.opacity(0.35), lineWidth: isScrubbing ? 2 : 1)
                        )
                        .shadow(color: .black.opacity(isScrubbing ? 0.22 : 0.14), radius: isScrubbing ? 4 : 2, y: 1)
                        .position(x: trackX, y: thumbY)
                        .animation(.spring(duration: 0.18, bounce: 0.15), value: isScrubbing)
                }

                // Floating time callout pill while scrubbing
                if isScrubbing {
                    let hitMeeting = meeting(nearSeconds: currentSec)
                    let recorded = hitMeeting != nil || hasRecording(nearSeconds: currentSec)
                    let dotColor: Color = {
                        if let m = hitMeeting {
                            return m.status == .paused ? recordAccent.opacity(0.60) : recordAccent
                        }
                        return recorded ? Color.primary : Color(.tertiaryLabel)
                    }()
                    let calloutText: String = {
                        let t = formatHourMinute(currentSec)
                        if let m = hitMeeting {
                            switch m.status {
                            case .recording: return "\(t) · 会议中"
                            case .paused: return "\(t) · 会议暂停"
                            case .finished: return "\(t) · 会议"
                            }
                        }
                        return recorded ? t : "\(t) · 无录音"
                    }()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                        Text(calloutText)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(recorded ? .primary : .secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                    .fixedSize()
                    .offset(x: 44, y: min(max(thumbY - 14, 0), max(height - 28, 0)))
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .leading)))
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fracFromTop = min(max(Double(value.location.y / height), 0), 1)
                        let sec = (1.0 - fracFromTop) * Self.daySeconds
                        let wasScrubbing = isScrubbing
                        isScrubbing = true
                        scrubSeconds = sec

                        if let target = nearestScrollTarget(toSeconds: sec),
                           target.id != lastScrolledTargetID {
                            lastScrolledTargetID = target.id
                            onSelectTarget(target.id, !wasScrubbing)
                        }
                    }
                    .onEnded { _ in
                        withAnimation(.easeOut(duration: 0.18)) {
                            isScrubbing = false
                        }
                        if let last = lastScrolledTargetID {
                            if let seg = daySegments.first(where: { $0.fileName == last }) {
                                scrubSeconds = secondsSinceMidnight(seg.createdAt) + seg.durationSeconds * 0.5
                            } else if let mtg = dayMeetings.first(where: { "meeting-\($0.id)" == last }) {
                                scrubSeconds = (clampedDaySeconds(epochMs: mtg.startEpochMs) + clampedDaySeconds(epochMs: mtg.endEpochMs)) * 0.5
                            } else {
                                scrubSeconds = nil
                            }
                        } else {
                            scrubSeconds = nil
                        }
                        lastScrolledTargetID = nil
                    }
            )
            .sensoryFeedback(.selection, trigger: lastScrolledTargetID)
            .onChange(of: selectedDateKey) { _, _ in
                isScrubbing = false
                scrubSeconds = nil
                lastScrolledTargetID = nil
            }
            .onChange(of: playingFileName) { _, _ in
                if !isScrubbing { scrubSeconds = nil }
            }
            .onChange(of: activeFileName) { _, _ in
                if !isScrubbing { scrubSeconds = nil }
            }
        }
        .frame(width: 40)
        .accessibilityLabel("\(DayDateHelper.shortLabel(for: selectedDateKey)) 24小时时光轴，共 \(daySegments.count) 段录音")
    }
}

private struct RecordingRowView: View {
    let segment: RecordedSegment
    let isLiveRecording: Bool
    let isActive: Bool
    let isPlaying: Bool
    let bookmarkCount: Int
    let meetingBarColor: Color?
    let playbackClock: AudioPlaybackClock?
    let playbackTotalDuration: TimeInterval
    let telemetry: BeeLiveTelemetry
    let recordAccent: Color
    let markAccent: Color
    let memoAccent: Color
    let onTogglePlay: () -> Void

    private var liveColor: Color {
        segment.isVoiceMemo ? memoAccent : .green
    }

    private var hierarchicalTimeText: Text {
        let raw = segment.formattedTimeOfDay
        if let colon = raw.lastIndex(of: ":") {
            let hm = String(raw[..<colon])
            let sec = String(raw[colon...])
            return Text(hm)
                .font(.body.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
            + Text(sec)
                .font(.caption.weight(.regular).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        return Text(raw)
            .font(.body.weight(.semibold).monospacedDigit())
            .foregroundStyle(.primary)
    }

    var body: some View {
        HStack(spacing: 10) {
            if let barColor = meetingBarColor {
                Capsule()
                    .fill(barColor)
                    .frame(width: 2.5)
                    .padding(.vertical, 3)
            }
            Button(action: onTogglePlay) {
                VStack(alignment: .leading, spacing: 6) {
                    // Top line: primary timestamp + badges on left, duration on right
                    HStack(alignment: .center, spacing: 6) {
                        if isLiveRecording {
                            Circle()
                                .fill(liveColor)
                                .frame(width: 7, height: 7)
                        } else if isActive {
                            Image(systemName: isPlaying ? "waveform" : "pause.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                        }

                        hierarchicalTimeText

                        if segment.isVoiceMemo {
                            Text("备忘")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(memoAccent)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 1.5)
                                .background(memoAccent.opacity(0.14), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(memoAccent.opacity(0.24), lineWidth: 0.5)
                                )
                        }

                        if bookmarkCount > 0 {
                            HStack(spacing: 2) {
                                Image(systemName: "bookmark.fill")
                                    .font(.system(size: 9))
                                Text("\(bookmarkCount)")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                            }
                            .foregroundStyle(markAccent)
                        }

                        Spacer(minLength: 8)

                        if isLiveRecording {
                            LiveSegmentDurationLabel(telemetry: telemetry, accent: liveColor)
                        } else {
                            Text(segment.formattedDuration)
                                .font(.subheadline.monospacedDigit().weight(.medium))
                                .foregroundStyle(isActive ? .primary : .secondary)
                        }
                    }

                    // Bottom line: calm high-S/N micro-waveform + compact file size
                    HStack(alignment: .center, spacing: 10) {
                        if isLiveRecording {
                            LiveRowWaveformStrip(telemetry: telemetry, accent: liveColor)
                        } else if let clock = playbackClock {
                            ActiveRowWaveformStrip(
                                segment: segment,
                                clock: clock,
                                totalDuration: playbackTotalDuration
                            )
                        } else {
                            StaticRowWaveformStrip(segment: segment)
                        }

                        if isLiveRecording {
                            LiveSegmentSizeLabel(telemetry: telemetry, accent: liveColor)
                        } else {
                            Text(segment.formattedSize)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .fixedSize()
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .tint(.primary)

            ShareLink(item: segment.url) {
                Image(systemName: "ellipsis")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .tint(Color(.tertiaryLabel))
        }
        .padding(.vertical, 4)
    }
}

private struct LiveSegmentDurationLabel: View {
    @ObservedObject var telemetry: BeeLiveTelemetry
    let accent: Color

    var body: some View {
        Text(telemetry.currentSegmentDurationText)
            .font(.subheadline.monospacedDigit().weight(.semibold))
            .foregroundStyle(accent)
    }
}

private struct LiveSegmentSizeLabel: View {
    @ObservedObject var telemetry: BeeLiveTelemetry
    let accent: Color

    var body: some View {
        Text(telemetry.currentSegmentSizeText)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(accent)
            .fixedSize()
    }
}

// MARK: - Dense, Smooth, High-Contrast Micro-Waveforms (Adaptive Bar Density, ~68% Fill Ratio, Zero Canvas Blanking)

private enum WaveformDrawMetrics {
    static let rowTargetPitch: CGFloat = 2.65
    static let playerTargetPitch: CGFloat = 2.85
    static let barFillRatio: CGFloat = 0.68
    static let emptyBins: [Float] = [Float](repeating: 0, count: AudioWaveformCache.defaultBinCount)
}

private struct SymmetricWaveformBarsShape: Shape {
    enum BucketRole {
        case quietFloor
        case speech
        case played
    }

    let bins: [Float]
    let role: BucketRole
    let targetPitch: CGFloat
    let fillRatio: CGFloat
    let minDotHeight: CGFloat
    let progress: Double?

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !bins.isEmpty, rect.width > 8, rect.height > 2 else { return path }

        let count = max(24, Int((rect.width / max(targetPitch, 2.0)).rounded()))
        let bars = AudioWaveformCache.resampleSmooth(bins, to: count)
        let step = rect.width / CGFloat(count)
        let barWidth = max(1.3, step * fillRatio)
        let midY = rect.midY
        let maxH = rect.height
        let corner = CGSize(width: barWidth * 0.5, height: barWidth * 0.5)

        for i in 0..<count {
            let lvl = CGFloat(min(max(bars[i], 0), 1))
            let isPlayed: Bool = {
                guard let prog = progress else { return false }
                return Double(i + 1) / Double(count) <= prog + 0.004
            }()
            let isSpeech = lvl >= 0.08
            let matches: Bool
            switch role {
            case .played:
                matches = isPlayed
            case .speech:
                matches = !isPlayed && isSpeech
            case .quietFloor:
                matches = !isPlayed && !isSpeech
            }
            guard matches else { continue }

            let rawH = minDotHeight + lvl * (maxH - minDotHeight)
            let h = min(max(rawH, minDotHeight), maxH)
            let cx = rect.minX + (CGFloat(i) + 0.5) * step
            let barRect = CGRect(x: cx - barWidth * 0.5, y: midY - h * 0.5, width: barWidth, height: h)
            path.addRoundedRect(in: barRect, cornerSize: corner)
        }
        return path
    }
}

private struct SymmetricWaveformView: View {
    let bins: [Float]
    let targetPitch: CGFloat
    let fillRatio: CGFloat
    let minDotHeight: CGFloat
    let progress: Double?
    let playedColor: Color
    let speechColor: Color
    let quietFloorColor: Color

    var body: some View {
        ZStack {
            SymmetricWaveformBarsShape(
                bins: bins,
                role: .quietFloor,
                targetPitch: targetPitch,
                fillRatio: fillRatio,
                minDotHeight: minDotHeight,
                progress: progress
            )
            .fill(quietFloorColor)

            SymmetricWaveformBarsShape(
                bins: bins,
                role: .speech,
                targetPitch: targetPitch,
                fillRatio: fillRatio,
                minDotHeight: minDotHeight,
                progress: progress
            )
            .fill(speechColor)

            if progress != nil {
                SymmetricWaveformBarsShape(
                    bins: bins,
                    role: .played,
                    targetPitch: targetPitch,
                    fillRatio: fillRatio,
                    minDotHeight: minDotHeight,
                    progress: progress
                )
                .fill(playedColor)
            }
        }
    }
}

private struct StaticRowWaveformStrip: View {
    let segment: RecordedSegment
    @State private var loadedKey: String = ""
    @State private var loadedBins: [Float] = []

    private var currentKey: String {
        "\(segment.fileName)_\(segment.fileSizeBytes)"
    }

    private var displayBins: [Float] {
        if let syncHit = AudioWaveformCache.shared.cached(
            for: segment.url,
            fileSize: segment.fileSizeBytes
        ) {
            return syncHit
        }
        if loadedKey == currentKey && !loadedBins.isEmpty {
            return loadedBins
        }
        return WaveformDrawMetrics.emptyBins
    }

    var body: some View {
        SymmetricWaveformView(
            bins: displayBins,
            targetPitch: WaveformDrawMetrics.rowTargetPitch,
            fillRatio: WaveformDrawMetrics.barFillRatio,
            minDotHeight: 1.6,
            progress: nil,
            playedColor: Color.primary.opacity(0.84),
            speechColor: Color.primary.opacity(0.42),
            quietFloorColor: Color.primary.opacity(0.07)
        )
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .allowsHitTesting(false)
        .task(id: currentKey) {
            let targetKey = currentKey
            if AudioWaveformCache.shared.cached(
                for: segment.url,
                fileSize: segment.fileSizeBytes
            ) != nil {
                return
            }
            AudioWaveformCache.shared.load(for: segment.url, fileSize: segment.fileSizeBytes) { bins in
                loadedKey = targetKey
                loadedBins = bins
            }
        }
    }
}

private struct ActiveRowWaveformStrip: View {
    let segment: RecordedSegment
    @ObservedObject var clock: AudioPlaybackClock
    let totalDuration: TimeInterval
    @State private var loadedKey: String = ""
    @State private var loadedBins: [Float] = []

    private var currentKey: String {
        "\(segment.fileName)_\(segment.fileSizeBytes)"
    }

    private var displayBins: [Float] {
        if let syncHit = AudioWaveformCache.shared.cached(
            for: segment.url,
            fileSize: segment.fileSizeBytes
        ) {
            return syncHit
        }
        if loadedKey == currentKey && !loadedBins.isEmpty {
            return loadedBins
        }
        return WaveformDrawMetrics.emptyBins
    }

    var body: some View {
        let prog = min(max(clock.currentTime / max(totalDuration, 0.1), 0), 1)
        SymmetricWaveformView(
            bins: displayBins,
            targetPitch: WaveformDrawMetrics.rowTargetPitch,
            fillRatio: WaveformDrawMetrics.barFillRatio,
            minDotHeight: 1.6,
            progress: prog,
            playedColor: Color.primary.opacity(0.85),
            speechColor: Color.primary.opacity(0.28),
            quietFloorColor: Color.primary.opacity(0.07)
        )
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .allowsHitTesting(false)
        .task(id: currentKey) {
            let targetKey = currentKey
            if AudioWaveformCache.shared.cached(
                for: segment.url,
                fileSize: segment.fileSizeBytes
            ) != nil {
                return
            }
            AudioWaveformCache.shared.load(for: segment.url, fileSize: segment.fileSizeBytes) { bins in
                loadedKey = targetKey
                loadedBins = bins
            }
        }
    }
}

private struct LiveRowWaveformStrip: View {
    @ObservedObject var telemetry: BeeLiveTelemetry
    let accent: Color

    private var displayBins: [Float] {
        let live = telemetry.liveWaveformBars
        return live.isEmpty ? WaveformDrawMetrics.emptyBins : live
    }

    var body: some View {
        SymmetricWaveformView(
            bins: displayBins,
            targetPitch: WaveformDrawMetrics.rowTargetPitch,
            fillRatio: WaveformDrawMetrics.barFillRatio,
            minDotHeight: 1.6,
            progress: nil,
            playedColor: accent,
            speechColor: accent.opacity(0.78),
            quietFloorColor: accent.opacity(0.14)
        )
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .allowsHitTesting(false)
    }
}

// MARK: - Floating Frosted Glass Audio Player (Single-Source-of-Truth State + Native Controls)

private struct FloatingAudioPlayerCard: View {
    @ObservedObject var player: AudioPreviewPlayer
    let markers: [BeeBLEManager.SegmentBookmarkMarker]
    let markAccent: Color
    let memoAccent: Color
    let onDeleteMarker: (Int64) -> Void

    private static let speedOptions: [Float] = [1.0, 1.25, 1.5, 2.0]

    private func formatRate(_ rate: Float) -> String {
        rate == 1.0 ? "1×" : (rate == 2.0 ? "2×" : String(format: "%.2g×", rate))
    }

    var body: some View {
        let total = max(player.duration, 0.1)

        VStack(spacing: 10) {
            HStack(spacing: 8) {
                if let seg = player.currentSegment {
                    let dayPrefix = seg.dateFolder == DayDateHelper.todayKey()
                        ? ""
                        : "\(DayDateHelper.shortLabel(for: seg.dateFolder)) · "
                    Text("\(dayPrefix)\(seg.formattedTimeOfDay)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                }

                if player.currentSegment?.isVoiceMemo == true {
                    Text("语音备忘")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(memoAccent)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(memoAccent.opacity(0.14), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(memoAccent.opacity(0.24), lineWidth: 0.5)
                        )
                }

                Spacer()

                Button {
                    player.stop()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.mini)
                .tint(.secondary)
            }

            AudioScrubberView(
                segment: player.currentSegment,
                clock: player.clock,
                total: total,
                markers: markers,
                markAccent: markAccent,
                onScrubbingChanged: { player.setScrubbing($0) }
            )

            if !markers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(markers) { marker in
                            Button {
                                player.seek(to: marker.offsetSeconds, autoPlay: true)
                            } label: {
                                Label(marker.wallClockText, systemImage: "bookmark.fill")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .tint(markAccent)
                            .contextMenu {
                                Button(role: .destructive) {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        onDeleteMarker(marker.id)
                                    }
                                } label: {
                                    Label("删除重点", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }
            }

            ZStack {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(Self.speedOptions, id: \.self) { rate in
                            Button {
                                player.setRate(rate)
                            } label: {
                                if player.playbackRate == rate {
                                    Label(formatRate(rate), systemImage: "checkmark")
                                } else {
                                    Text(formatRate(rate))
                                }
                            }
                        }
                    } label: {
                        Text(formatRate(player.playbackRate))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        player.toggleVoiceBoost()
                    } label: {
                        let activeInkBg = Color(UIColor { $0.userInterfaceStyle == .dark ? .white : UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1.0) })
                        let activeInkFg = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1.0) : .white })
                        HStack(spacing: 3.5) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("增强")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(player.voiceBoostEnabled ? activeInkFg : Color.primary)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            player.voiceBoostEnabled
                                ? AnyShapeStyle(activeInkBg)
                                : AnyShapeStyle(Color(.tertiarySystemFill)),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    Color.primary.opacity(player.voiceBoostEnabled ? 0 : 0.08),
                                    lineWidth: 0.5
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .sensoryFeedback(.selection, trigger: player.voiceBoostEnabled)
                    .accessibilityLabel(player.voiceBoostEnabled ? "人声增强已开启" : "人声增强已关闭")

                    Spacer()

                    if let url = player.currentSegment?.url {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.subheadline)
                                .frame(width: 36, height: 36, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .tint(.secondary)
                    } else {
                        Color.clear.frame(width: 36, height: 36)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        player.skip(by: -10)
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title3.weight(.medium))
                            .frame(width: 40, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .tint(.primary)

                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2.weight(.semibold))
                            .frame(width: 44, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .tint(.primary)

                    Button {
                        player.skip(by: 10)
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title3.weight(.medium))
                            .frame(width: 40, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .tint(.primary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
    }
}

/// Isolated waveform scrubber subview: ONLY this view observes `AudioPlaybackClock` at 30fps,
/// combining a 64-bar speech-calibrated waveform, bookmark ticks, and silky-smooth drag scrubbing.
private struct AudioScrubberView: View {
    let segment: RecordedSegment?
    @ObservedObject var clock: AudioPlaybackClock
    let total: TimeInterval
    let markers: [BeeBLEManager.SegmentBookmarkMarker]
    let markAccent: Color
    let onScrubbingChanged: (Bool) -> Void

    @State private var loadedKey: String = ""
    @State private var loadedBars: [Float] = []
    @State private var isDragging: Bool = false

    private var currentKey: String {
        guard let seg = segment else { return "" }
        return "\(seg.fileName)_\(seg.fileSizeBytes)"
    }

    private var displayBars: [Float] {
        if let seg = segment,
           let syncHit = AudioWaveformCache.shared.cached(for: seg.url, fileSize: seg.fileSizeBytes),
           !syncHit.isEmpty {
            return syncHit
        }
        if !currentKey.isEmpty && loadedKey == currentKey && !loadedBars.isEmpty {
            return loadedBars
        }
        return WaveformDrawMetrics.emptyBins
    }

    var body: some View {
        let safeTotal = max(total, 0.1)
        let progress = min(max(clock.currentTime / safeTotal, 0), 1)

        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let height = max(geo.size.height, 8)
                ZStack(alignment: .topLeading) {
                    SymmetricWaveformView(
                        bins: displayBars,
                        targetPitch: WaveformDrawMetrics.playerTargetPitch,
                        fillRatio: WaveformDrawMetrics.barFillRatio,
                        minDotHeight: 1.9,
                        progress: progress,
                        playedColor: Color.primary.opacity(0.88),
                        speechColor: Color.primary.opacity(0.34),
                        quietFloorColor: Color.primary.opacity(0.07)
                    )
                    .padding(.vertical, 2)
                    .frame(width: width, height: height)

                    // Bookmark highlight ticks overlaid cleanly on the waveform
                    ForEach(markers) { marker in
                        let frac = min(max(marker.offsetSeconds / safeTotal, 0), 1)
                        let mx = CGFloat(frac) * width
                        ZStack(alignment: .top) {
                            Capsule()
                                .fill(markAccent)
                                .frame(width: 2.2, height: max(height - 6, 4))
                                .offset(y: 3)
                            Circle()
                                .fill(markAccent)
                                .frame(width: 4.8, height: 4.8)
                                .offset(y: 0.5)
                        }
                        .position(x: mx, y: height * 0.5)
                    }

                    // Crisp playhead needle
                    let px = min(max(CGFloat(progress) * width, 1.5), width - 1.5)
                    let needleH: CGFloat = isDragging ? height : max(height - 4, 4)
                    let needleW: CGFloat = isDragging ? 2.4 : 1.8
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: needleW, height: needleH)
                        .position(x: px, y: height * 0.5)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                onScrubbingChanged(true)
                            }
                            let frac = min(max(Double(value.location.x / width), 0), 1)
                            clock.currentTime = frac * safeTotal
                        }
                        .onEnded { value in
                            let frac = min(max(Double(value.location.x / width), 0), 1)
                            clock.currentTime = frac * safeTotal
                            isDragging = false
                            onScrubbingChanged(false)
                        }
                )
            }
            .frame(height: 42)
            .sensoryFeedback(.selection, trigger: isDragging)

            HStack {
                Text(AdtsDurationCalculator.formatTime(clock.currentTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("-\(AdtsDurationCalculator.formatTime(max(safeTotal - clock.currentTime, 0)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .task(id: currentKey) {
            guard let seg = segment else { return }
            let targetKey = currentKey
            if AudioWaveformCache.shared.cached(for: seg.url, fileSize: seg.fileSizeBytes) != nil {
                return
            }
            AudioWaveformCache.shared.load(for: seg.url, fileSize: seg.fileSizeBytes) { bins in
                loadedKey = targetKey
                loadedBars = bins
            }
        }
    }
}

// MARK: - Diagnostics & Stability Logs Tab (Technical Telemetry Lives Quietly Here!)

private struct LogsListView: View {
    @ObservedObject var ble: BeeBLEManager
    @ObservedObject var logStore: BeeLogStore

    var body: some View {
        List {
            Section("运行指标") {
                LogsTelemetryRows(ble: ble, telemetry: ble.telemetry)
            }

            Section("事件时间线") {
                if logStore.entries.isEmpty {
                    Text("暂无事件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(logStore.entries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.formattedTime)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                            Text(entry.level)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(logLevelColor(entry.level))
                                .frame(width: 48, alignment: .leading)
                            Text(entry.message)
                                .font(.caption2)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: ble.eventLogURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("导出日志")
            }
        }
    }

    private func logLevelColor(_ level: String) -> Color {
        switch level {
        case "ERR": return .red
        case "WARN", "DISC", "WATCHDOG", "ALERT": return .orange
        case "AUTH", "AUDIO", "RESTORE", "BAT", "STAR", "SYNC": return .green
        case "MEMO": return .blue
        default: return .secondary
        }
    }
}

private struct LogsTelemetryRows: View {
    @ObservedObject var ble: BeeBLEManager
    @ObservedObject var telemetry: BeeLiveTelemetry

    var body: some View {
        LabeledContent("硬件状态", value: ble.deviceStateText)
            .font(.footnote)
        LabeledContent("当前文件", value: telemetry.activeSegmentName)
            .font(.footnote.monospaced())
        LabeledContent("已收 AAC 帧", value: "\(telemetry.totalFrames)")
            .font(.footnote.monospacedDigit())
        LabeledContent("断连 · 唤醒 · 自愈", value: "\(ble.disconnectCount) · \(ble.backgroundRestoreCount) · \(ble.watchdogRecoveryCount)")
            .font(.footnote.monospacedDigit())
    }
}

// MARK: - Unified Settings Sheet (Clean Progressive Disclosure)

struct SettingsSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var ble: BeeBLEManager

    private static func bitrateLabel(_ bps: Int) -> String {
        let kbps = bps / 1000
        switch bps {
        case 16000: return "16 kbps（省电）"
        case 24000: return "24 kbps（均衡）"
        case 32000: return "32 kbps（标准）"
        case 48000: return "48 kbps（高清）"
        case 64000: return "64 kbps（极清）"
        default: return "\(kbps) kbps"
        }
    }

    private var recordScheduleSummaryText: String {
        guard ble.recordScheduleEnabled else { return "关闭" }
        if ble.recordScheduleWeekdays.isEmpty { return "未选录音日" }
        let days = BeeBLEManager.formatRecordWeekdaysSummary(ble.recordScheduleWeekdays)
        let range = BeeBLEManager.formatRecordTimeRange(
            startMinute: ble.recordScheduleStartMinute,
            endMinute: ble.recordScheduleEndMinute
        )
        return "\(days) \(range)"
    }

    private var deviceHardwareSummaryText: String {
        var parts: [String] = []
        if let led = ble.ledBrightness {
            parts.append(led == 0 ? "关灯" : "灯 \(led)%")
        }
        if let pct = ble.batteryPercent {
            parts.append("\(pct)%")
        }
        return parts.joined(separator: " · ")
    }

    private var macRemoteHostSummaryText: String {
        let trimmed = ble.macManualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未设置" : trimmed
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("同步到 Mac") {
                    LabeledContent("Mac 状态") {
                        HStack(spacing: 6) {
                            if case .syncing = ble.macSyncStatus {
                                ProgressView()
                                    .controlSize(.small)
                            } else if ble.macSyncStatus.isOnlineOrSyncing {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                            }
                            Text(ble.macSyncStatus.summaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    NavigationLink {
                        MacRemoteHostSettingsView(ble: ble)
                    } label: {
                        LabeledContent("远程备用地址") {
                            Text(macRemoteHostSummaryText)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Button {
                        ble.syncToMacNow(reason: "手动同步", isManual: true)
                    } label: {
                        HStack(spacing: 8) {
                            if case .syncing(_, let completed, let total) = ble.macSyncStatus {
                                ProgressView()
                                    .controlSize(.small)
                                Text(total > 0 ? "正在同步 (\(completed)/\(total))…" : "正在核对 Mac…")
                                    .monospacedDigit()
                            } else {
                                Text("立即同步到 Mac")
                            }

                            Spacer(minLength: 8)

                            if !ble.macSyncStatus.isSyncingNow,
                               let fb = ble.macManualSyncFeedback,
                               !fb.isMinutesTrigger {
                                HStack(spacing: 4) {
                                    Image(systemName: fb.isFailure ? "exclamationmark.circle.fill" : (fb.didUpload ? "checkmark.circle.fill" : "checkmark"))
                                        .font(.caption.weight(.semibold))
                                    Text(fb.text)
                                        .font(.caption.weight(.medium).monospacedDigit())
                                }
                                .foregroundStyle(fb.isFailure ? Color.orange : (fb.didUpload ? Color.green : Color.secondary))
                                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
                            }
                        }
                        .animation(.easeOut(duration: 0.2), value: ble.macManualSyncFeedback?.id)
                        .animation(.easeOut(duration: 0.18), value: ble.macSyncStatus.isSyncingNow)
                    }
                    .disabled(ble.macSyncStatus.isSyncingNow)
                    .sensoryFeedback(trigger: ble.macManualSyncFeedback?.id) { _, _ in
                        guard let fb = ble.macManualSyncFeedback else { return nil }
                        if fb.isFailure { return .warning }
                        if fb.didUpload { return .success }
                        return .impact(weight: .light, intensity: 0.7)
                    }
                }

                Section("录音") {
                    NavigationLink {
                        RecordScheduleSettingsView(ble: ble)
                    } label: {
                        LabeledContent("录音计划") {
                            Text(recordScheduleSummaryText)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }

                    let presetBitrates = [16000, 24000, 32000, 48000, 64000]
                    let bitrateOptions: [Int] = {
                        if let cur = ble.audioBitrate, !presetBitrates.contains(cur) {
                            return ([cur] + presetBitrates).sorted()
                        }
                        return presetBitrates
                    }()
                    Picker("录音码率", selection: Binding(
                        get: { ble.audioBitrate ?? 32000 },
                        set: { ble.setAudioBitrate($0) }
                    )) {
                        ForEach(bitrateOptions, id: \.self) { bps in
                            Text(Self.bitrateLabel(bps)).tag(bps)
                        }
                    }
                }

                Section("Bee 手环") {
                    NavigationLink {
                        ButtonSettingsView(ble: ble)
                    } label: {
                        LabeledContent("按键交互", value: ble.doublePressAction.title)
                    }

                    NavigationLink {
                        DeviceHardwareSettingsView(ble: ble, onCloseSheet: { dismiss() })
                    } label: {
                        LabeledContent("硬件与连接", value: deviceHardwareSummaryText)
                    }
                }

                Section("数据") {
                    NavigationLink {
                        MeetingsManageView(ble: ble)
                    } label: {
                        LabeledContent("会议记录", value: "\(ble.meetings.count) 场")
                    }
                    NavigationLink {
                        BookmarksManageView(ble: ble)
                    } label: {
                        LabeledContent("重点标记", value: "\(ble.bookmarks.count) 条")
                    }
                    NavigationLink {
                        TrashManageView(ble: ble)
                    } label: {
                        LabeledContent("回收站", value: "\(ble.trashedSegments.count) 段")
                    }
                }

                Section {
                    NavigationLink {
                        LogsListView(ble: ble, logStore: ble.logStore)
                    } label: {
                        LabeledContent("运行日志", value: "\(ble.logStore.entries.count) 条")
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                ble.queryLedBrightness()
                ble.queryAudioBitrate()
            }
        }
    }
}

// MARK: - Settings Subpage: Mac Remote Backup Host

private struct MacRemoteHostSettingsView: View {
    @ObservedObject var ble: BeeBLEManager
    @State private var manualHostDraft: String = ""

    var body: some View {
        Form {
            Section {
                TextField("备用地址（如 Tailscale IP:18820）", text: $manualHostDraft)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .onSubmit {
                        ble.setMacManualHost(manualHostDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
            } header: {
                Text("Mac 远程备用地址")
            } footer: {
                Text("同局域网优先自动直连 Mac；外出 5G 自动走此处 Tailscale 备用地址回传。")
            }
        }
        .navigationTitle("远程备用地址")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            manualHostDraft = ble.macManualHost
        }
        .onDisappear {
            let trimmed = manualHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != ble.macManualHost {
                ble.setMacManualHost(trimmed)
            }
        }
    }
}

// MARK: - Settings Subpage: Recording Schedule

private struct RecordScheduleSettingsView: View {
    @ObservedObject var ble: BeeBLEManager

    private static func dateFromMinuteOfDay(_ minute: Int) -> Date {
        let clamped = ((minute % 1440) + 1440) % 1440
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = clamped / 60
        comps.minute = clamped % 60
        return Calendar.current.date(from: comps) ?? Date()
    }

    private static func minuteOfDay(from date: Date) -> Int {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    var body: some View {
        Form {
            Section {
                Toggle("按计划自动录音", isOn: Binding(
                    get: { ble.recordScheduleEnabled },
                    set: { ble.setRecordScheduleEnabled($0) }
                ))

                if ble.recordScheduleEnabled {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("录音日")
                            Spacer()
                            Text(BeeBLEManager.formatRecordWeekdaysSummary(ble.recordScheduleWeekdays))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 0) {
                            ForEach(1...7, id: \.self) { day in
                                let selected = ble.recordScheduleWeekdays.contains(day)
                                let shortName = BeeBLEManager.weekdayShortName(day)
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    ble.toggleRecordScheduleWeekday(day)
                                } label: {
                                    Text(shortName)
                                        .font(.subheadline.weight(selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? Color(.systemBackground) : Color.secondary)
                                        .frame(width: 36, height: 36)
                                        .background(
                                            Circle()
                                                .fill(selected ? Color.primary : Color.primary.opacity(0.05))
                                        )
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    selected ? Color.clear : Color.primary.opacity(0.14),
                                                    lineWidth: 0.5
                                                )
                                        )
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("周\(shortName)，\(selected ? "录音" : "休眠")")
                                .accessibilityAddTraits(selected ? .isSelected : [])

                                if day < 7 {
                                    Spacer(minLength: 4)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("录音时段")
                            Spacer(minLength: 8)
                            DatePicker(
                                "",
                                selection: Binding(
                                    get: { Self.dateFromMinuteOfDay(ble.recordScheduleStartMinute) },
                                    set: { ble.setRecordScheduleTime(startMinute: Self.minuteOfDay(from: $0), endMinute: ble.recordScheduleEndMinute) }
                                ),
                                displayedComponents: .hourAndMinute
                            )
                            .labelsHidden()
                            .accessibilityLabel("开始录音时间")

                            Text(ble.recordScheduleStartMinute > ble.recordScheduleEndMinute && ble.recordScheduleEndMinute > 0 ? "至 次日" : "至")
                                .font(.footnote)
                                .foregroundStyle(.secondary)

                            DatePicker(
                                "",
                                selection: Binding(
                                    get: { Self.dateFromMinuteOfDay(ble.recordScheduleEndMinute) },
                                    set: { ble.setRecordScheduleTime(startMinute: ble.recordScheduleStartMinute, endMinute: Self.minuteOfDay(from: $0)) }
                                ),
                                displayedComponents: .hourAndMinute
                            )
                            .labelsHidden()
                            .accessibilityLabel("结束录音时间")
                        }

                        if ble.recordScheduleStartMinute == ble.recordScheduleEndMinute {
                            Text("起止相同时，选中的录音日全天 24 小时录音")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                if ble.recordScheduleEnabled {
                    Text("仅在计划内自动录音，其余时间自动硬件休眠（不录音、不传流）；休眠期间手动开始录音当段不打断，会议中不打断。")
                } else {
                    Text("关闭时不限制时段，全天按手动开关状态录音；开启后可在非工作时段自动休眠省电。")
                }
            }
        }
        .navigationTitle("录音计划")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Settings Subpage: Physical Button Mapping

private struct ButtonSettingsView: View {
    @ObservedObject var ble: BeeBLEManager

    var body: some View {
        Form {
            Section {
                Toggle("单击开始 / 停止录音", isOn: Binding(
                    get: { ble.singlePressMuteEnabled },
                    set: { ble.setSinglePressMuteEnabled($0) }
                ))

                Picker("双击", selection: Binding(
                    get: { ble.doublePressAction },
                    set: { ble.setDoublePressAction($0) }
                )) {
                    ForEach(BeeButtonAction.doublePressOptions) { act in
                        Text(act.title).tag(act)
                    }
                }

                Picker("长按", selection: Binding(
                    get: { ble.holdAction },
                    set: { ble.setHoldAction($0) }
                )) {
                    ForEach(BeeButtonAction.holdOptions) { act in
                        Text(act.title).tag(act)
                    }
                }
            } footer: {
                Text("长按可录制独立语音备忘；按键切换会议自带 3 秒防误触与状态通知回执。")
            }
        }
        .navigationTitle("按键交互")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Settings Subpage: Bee Device Hardware, Bluetooth & Pairing

private struct DeviceHardwareSettingsView: View {
    @ObservedObject var ble: BeeBLEManager
    let onCloseSheet: () -> Void
    @State private var brightnessDraft: Double = 50
    @State private var isDraggingBrightness: Bool = false
    @State private var showForgetAlert = false

    var body: some View {
        Form {
            Section("指示灯") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("录音中指示灯亮度")
                        Spacer()
                        if ble.ledBrightness != nil || isDraggingBrightness {
                            let pct = Int(brightnessDraft.rounded())
                            Text(pct == 0 ? "0%（关闭）" : "\(pct)%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Text("—")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "sun.min")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Slider(
                            value: $brightnessDraft,
                            in: 0...100,
                            step: 1,
                            onEditingChanged: { editing in
                                isDraggingBrightness = editing
                                if !editing {
                                    ble.setLedBrightness(Int(brightnessDraft.rounded()), immediate: true)
                                }
                            }
                        )
                        .onChange(of: brightnessDraft) { _, newVal in
                            if isDraggingBrightness {
                                ble.setLedBrightness(Int(newVal.rounded()), immediate: false)
                            }
                        }
                        Image(systemName: "sun.max")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 2)
            }

            Section("蓝牙连接") {
                Toggle("自动重连", isOn: Binding(
                    get: { ble.autoReconnect },
                    set: { newVal in
                        if newVal != ble.autoReconnect { ble.toggleAutoReconnect() }
                    }
                ))

                Picker("断连提醒", selection: Binding(
                    get: { ble.disconnectAlertMinutes },
                    set: { ble.setDisconnectAlertMinutes($0) }
                )) {
                    Text("1 分钟").tag(1)
                    Text("3 分钟").tag(3)
                    Text("5 分钟").tag(5)
                    Text("关闭").tag(0)
                }
            }

            Section("设备信息") {
                NavigationLink {
                    DeviceSecretsSettingsView(ble: ble, isModal: false)
                } label: {
                    LabeledContent("设备密钥") {
                        Text(ble.secretsLoaded ? ble.deviceIDText : "未导入")
                            .font(.caption.monospaced())
                            .foregroundStyle(ble.secretsLoaded ? Color.secondary : Color.red)
                    }
                }
                LabeledContent("电池详情") {
                    let mvStr = ble.batteryMillivolts.map { " · \($0)mV" } ?? ""
                    let chgStr = ble.isCharging ? " · 充电中" : ""
                    Text((ble.batteryPercent.map { "\($0)%" } ?? "—") + mvStr + chgStr)
                        .font(.caption.monospaced())
                }
                Button {
                    ble.probeNow()
                    onCloseSheet()
                } label: {
                    Label("刷新设备状态", systemImage: "bolt.heart")
                }
            }

            Section("配对管理") {
                Button {
                    ble.startScanAndPair()
                    onCloseSheet()
                } label: {
                    Label("绑定新设备", systemImage: "dot.radiowaves.left.and.right")
                }
                Button(role: .destructive) {
                    showForgetAlert = true
                } label: {
                    Label {
                        Text("解除绑定")
                    } icon: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red)
                    }
                    .foregroundStyle(.red)
                }
                .tint(.red)
            }
        }
        .navigationTitle("硬件与连接")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let level = ble.ledBrightness {
                brightnessDraft = Double(level)
            }
            ble.queryLedBrightness()
        }
        .onChange(of: ble.ledBrightness) { _, newVal in
            if !isDraggingBrightness, let level = newVal {
                brightnessDraft = Double(level)
            }
        }
        .alert("清除本地设备绑定？", isPresented: $showForgetAlert) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                ble.forgetSavedDevice()
                onCloseSheet()
            }
        } message: {
            Text("不会删除已保存的录音文件。如需重新配对，请同时在 iOS「设置 → 蓝牙」中忽略 Bee。")
        }
    }
}

// MARK: - Meetings Management Sheet Subpage

private struct MeetingsManageView: View {
    @ObservedObject var ble: BeeBLEManager

    var body: some View {
        Group {
            if ble.meetings.isEmpty {
                ContentUnavailableView(
                    "暂无会议标记",
                    systemImage: "person.2.wave.2",
                    description: Text("开会前在主页点「开始会议」，结束后点「结束会议」。同步到 Mac 后会自动剥离会议音频并转写生成纪要。")
                )
            } else {
                List {
                    Section {
                        ForEach(ble.meetings.reversed()) { mtg in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(DayDateHelper.shortLabel(for: mtg.dateFolder)) · \(mtg.formattedStartTime) – \(mtg.formattedEndTime)")
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.primary)
                                    let pauseTxt = mtg.pauseCount > 0 ? " · 含 \(mtg.pauseCount) 次暂停" : ""
                                    Text("有效时长 \(mtg.formattedDuration)\(pauseTxt)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        ble.deleteMeeting(id: mtg.id)
                                    }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    } footer: {
                        Text("仅此处标记的会议会在电脑端自动剥离音频并触发转写与纪要；未标记的日常录音只保留为本地底稿。")
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("会议记录")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Bookmarks Management Sheet Subpage

private struct BookmarksManageView: View {
    @ObservedObject var ble: BeeBLEManager

    private static let displayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private func sourceLabel(_ source: String) -> String {
        switch source {
        case "manual_button": return "手动标记"
        case "double_press": return "双击机身"
        case "hold": return "长按机身"
        case "shortcut": return "快捷指令"
        default: return source
        }
    }

    var body: some View {
        Group {
            if ble.bookmarks.isEmpty {
                ContentUnavailableView(
                    "暂无重点标记",
                    systemImage: "bookmark",
                    description: Text("录音时点击「标重点」或双击机身即可记录时间戳。")
                )
            } else {
                List {
                    ForEach(ble.bookmarks.reversed()) { bm in
                        let date = Date(timeIntervalSince1970: Double(bm.epochMs) / 1000.0)
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(Self.displayFmt.string(from: date))
                                    .font(.subheadline.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(sourceLabel(bm.source) + (bm.activeFile != nil ? " · 已关联录音" : " · 无关联录音"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                withAnimation(.snappy(duration: 0.2)) {
                                    ble.deleteBookmark(epochMs: bm.epochMs)
                                }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("重点标记")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Trash Management Sheet Subpage (30-Day Soft Delete Recovery)

private struct TrashManageView: View {
    @ObservedObject var ble: BeeBLEManager
    @State private var showEmptyConfirm = false

    var body: some View {
        Group {
            if ble.trashedSegments.isEmpty {
                ContentUnavailableView(
                    "回收站为空",
                    systemImage: "trash",
                    description: Text("在列表左滑删除的录音会在这里保留 30 天，期间可随时恢复。")
                )
            } else {
                List {
                    Section {
                        ForEach(ble.trashedSegments) { item in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("\(DayDateHelper.shortLabel(for: item.dateFolder)) · \(item.formattedTimeOfDay)")
                                            .font(.subheadline.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(.primary)

                                        if item.isVoiceMemo {
                                            Text("备忘")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Color(.tertiarySystemFill), in: Capsule())
                                        }
                                    }

                                    Text("\(item.formattedDuration) · \(item.formattedSize) · 还剩 \(item.daysRemaining) 天")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 8)

                                Button("恢复") {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        ble.restoreTrashedSegment(item)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                            }
                            .padding(.vertical, 2)
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        ble.restoreTrashedSegment(item)
                                    }
                                } label: {
                                    Label("恢复", systemImage: "arrow.uturn.backward")
                                }
                                .tint(.green)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        ble.permanentlyDeleteTrashed(item)
                                    }
                                } label: {
                                    Label("彻底删除", systemImage: "trash")
                                }
                            }
                        }
                    } footer: {
                        Text("已删除录音会在 30 天后自动永久清理，期间不会同步至 Mac。")
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("回收站")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !ble.trashedSegments.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空", role: .destructive) {
                        showEmptyConfirm = true
                    }
                    .foregroundStyle(.red)
                }
            }
        }
        .alert("清空回收站？", isPresented: $showEmptyConfirm) {
            Button("取消", role: .cancel) {}
            Button("全部永久删除", role: .destructive) {
                ble.emptyTrash()
            }
        } message: {
            Text("将永久删除回收站中的 \(ble.trashedSegments.count) 段录音，操作不可撤销。")
        }
    }
}

// MARK: - Device Secrets Import & Management Subpage

private struct DeviceSecretsSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var ble: BeeBLEManager
    let isModal: Bool

    @State private var jsonDraft: String = ""
    @State private var showFileImporter: Bool = false
    @State private var errorMessage: String? = nil
    @State private var successMessage: String? = nil
    @State private var showClearConfirm: Bool = false

    var body: some View {
        Form {
            Section {
                LabeledContent("当前状态") {
                    Text(ble.secretsLoaded ? "已加载" : "未导入")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ble.secretsLoaded ? Color.green : Color.orange)
                }
                if ble.secretsLoaded {
                    LabeledContent("设备 ID") {
                        Text(ble.deviceIDText)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("使用 scripts/extract_secrets.py 从手环配对日志中提取 device_secrets.json 后导入。密钥仅保存在本机，不会上传到任何第三方服务器。")
            }

            Section("导入密钥") {
                Button {
                    errorMessage = nil
                    successMessage = nil
                    showFileImporter = true
                } label: {
                    Label("选择 device_secrets.json 文件", systemImage: "doc.badge.plus")
                }

                Button {
                    errorMessage = nil
                    successMessage = nil
                    if let clip = UIPasteboard.general.string, !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        jsonDraft = clip
                    } else {
                        errorMessage = "剪贴板为空。"
                    }
                } label: {
                    Label("从剪贴板粘贴 JSON", systemImage: "doc.on.clipboard")
                }

                TextEditor(text: $jsonDraft)
                    .font(.caption.monospaced())
                    .frame(minHeight: 130)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)

                Button {
                    saveDraft()
                } label: {
                    Text("校验并保存")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .disabled(jsonDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let err = errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if let ok = successMessage {
                    Text(ok)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            if ble.secretsLoaded {
                Section {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label {
                            Text("清除本地密钥")
                        } icon: {
                            Image(systemName: "trash")
                                .foregroundStyle(.red)
                        }
                        .foregroundStyle(.red)
                    }
                    .tint(.red)
                }
            }
        }
        .navigationTitle("设备密钥")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isModal {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.json, .plainText],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                handleImportResult(ble.importSecrets(fromFileURL: url))
            case .failure(let err):
                errorMessage = "读取文件失败：\(err.localizedDescription)"
            }
        }
        .alert("清除本地设备密钥？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                ble.clearImportedSecrets()
                successMessage = nil
                errorMessage = nil
            }
        } message: {
            Text("清除后将无法解密手环音频流，也无法与电脑端局域网同步，需要重新导入。")
        }
    }

    private func saveDraft() {
        errorMessage = nil
        successMessage = nil
        handleImportResult(ble.importSecrets(fromJSONText: jsonDraft))
    }

    private func handleImportResult(_ result: Result<BeeSecrets, Error>) {
        switch result {
        case .success(let parsed):
            jsonDraft = ""
            errorMessage = nil
            successMessage = "已保存密钥（设备 ID：\(parsed.deviceIDHex)）"
            if isModal {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    dismiss()
                }
            }
        case .failure(let err):
            successMessage = nil
            errorMessage = err.localizedDescription
        }
    }
}
