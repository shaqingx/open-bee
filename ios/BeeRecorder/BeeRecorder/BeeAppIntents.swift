import AppIntents
import Foundation

struct ToggleBeeRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "切换 Bee 录音状态"
    static var description = IntentDescription("一键在开始录音和暂停静音之间切换 Bee，无需打开 App。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await BeeBLEManager.shared.applyShortcutRecording(target: nil)
        return .result(dialog: IntentDialog(stringLiteral: outcome.dialogMessage))
    }
}

struct StartBeeRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "开始 Bee 录音"
    static var description = IntentDescription("让 Bee 开始录音，无需打开 App。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await BeeBLEManager.shared.applyShortcutRecording(target: true)
        return .result(dialog: IntentDialog(stringLiteral: outcome.dialogMessage))
    }
}

struct PauseBeeRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "暂停 Bee 录音"
    static var description = IntentDescription("让 Bee 暂停静音并封存当前录音分段，无需打开 App。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await BeeBLEManager.shared.applyShortcutRecording(target: false)
        return .result(dialog: IntentDialog(stringLiteral: outcome.dialogMessage))
    }
}

struct MarkBeeHighlightIntent: AppIntent {
    static var title: LocalizedStringResource = "Bee 标重点"
    static var description = IntentDescription("在当前 Bee 录音中记下一条重点时间戳，不切段、无需打开 App。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let msg = await BeeBLEManager.shared.markHighlightFromShortcut()
        return .result(dialog: IntentDialog(stringLiteral: msg))
    }
}

struct BeeAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleBeeRecordingIntent(),
            phrases: [
                "切换 \(.applicationName) 录音",
                "用 \(.applicationName) 切换录音状态",
                "\(.applicationName) 开始或暂停录音",
            ],
            shortTitle: "开始/暂停录音",
            systemImageName: "waveform.circle"
        )
        AppShortcut(
            intent: StartBeeRecordingIntent(),
            phrases: [
                "用 \(.applicationName) 开始录音",
                "\(.applicationName) 开始录音",
            ],
            shortTitle: "开始录音",
            systemImageName: "record.circle"
        )
        AppShortcut(
            intent: PauseBeeRecordingIntent(),
            phrases: [
                "用 \(.applicationName) 暂停录音",
                "\(.applicationName) 暂停录音",
            ],
            shortTitle: "暂停录音",
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: MarkBeeHighlightIntent(),
            phrases: [
                "用 \(.applicationName) 标重点",
                "\(.applicationName) 标重点",
            ],
            shortTitle: "标重点",
            systemImageName: "bookmark.fill"
        )
    }
}
