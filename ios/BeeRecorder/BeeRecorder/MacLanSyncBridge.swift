import CryptoKit
import Foundation
import Network
import UIKit

struct MacManualSyncFeedback: Equatable {
    enum Kind: Equatable {
        case uploaded(files: Int, bookmarks: Bool, meetings: Bool)
        case triggeredMinutes(days: Int, sessions: Int)
        case upToDate
        case failed(String)
    }

    let id = UUID()
    let kind: Kind

    var text: String {
        switch kind {
        case .uploaded(let files, let bookmarks, let meetings):
            var parts: [String] = []
            if files > 0 { parts.append("\(files) 段") }
            if meetings { parts.append("会议") }
            if bookmarks { parts.append("重点") }
            return "已传 " + (parts.isEmpty ? "更新" : parts.joined(separator: " + "))
        case .triggeredMinutes(let days, let sessions):
            if sessions == 0 { return "纪要已是最新" }
            if days > 1 { return "已触发 \(days) 天 · \(sessions) 场" }
            return "已触发 \(sessions) 场"
        case .upToDate:
            return "已是最新"
        case .failed(let reason):
            return reason
        }
    }

    var isMinutesTrigger: Bool {
        if case .triggeredMinutes = kind { return true }
        return false
    }

    var isFailure: Bool {
        if case .failed = kind { return true }
        return false
    }

    var didUpload: Bool {
        switch kind {
        case .uploaded: return true
        case .triggeredMinutes(_, let sessions): return sessions > 0
        default: return false
        }
    }
}

enum MacSyncStatus: Equatable {
    case searching
    case online(host: String, lastSyncedAt: Date?)
    case syncing(host: String, completed: Int, total: Int)
    case offline(reason: String)

    var summaryText: String {
        switch self {
        case .searching:
            return "等待发现局域网 Mac"
        case .online(let host, let last):
            if let last {
                return "\(host) · \(Self.timeFmt.string(from: last)) 已同步"
            }
            return "\(host) · 已就绪"
        case .syncing(let host, let completed, let total):
            if total > 0 {
                return "正在同步到 \(host) (\(completed)/\(total))"
            }
            return "正在核对 \(host)…"
        case .offline(let reason):
            return reason
        }
    }

    var isOnlineOrSyncing: Bool {
        switch self {
        case .online, .syncing: return true
        case .searching, .offline: return false
        }
    }

    var isSyncingNow: Bool {
        if case .syncing = self { return true }
        return false
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()
}

/// Leak-proof wrapper around `UIApplication.beginBackgroundTask` so BLE disconnect sealing
/// and LAN uploads get a clean completion window when running in the background.
final class BackgroundTaskGuard {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var isEnded = false

    init(name: String) {
        let beginBlock = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let alreadyEnded = self.isEnded
            self.lock.unlock()
            guard !alreadyEnded else { return }

            let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                self?.end()
            }
            self.lock.lock()
            if self.isEnded {
                self.lock.unlock()
                if id != .invalid {
                    UIApplication.shared.endBackgroundTask(id)
                }
                return
            }
            self.taskID = id
            self.lock.unlock()
        }
        if Thread.isMainThread {
            beginBlock()
        } else {
            DispatchQueue.main.async(execute: beginBlock)
        }
    }

    func end() {
        lock.lock()
        isEnded = true
        let id = taskID
        taskID = .invalid
        lock.unlock()
        guard id != .invalid else { return }
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(id)
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(id)
            }
        }
    }

    deinit {
        end()
    }
}

/// Zero-config LAN sync bridge: discovers desktop `_beerecorder._tcp` Bonjour receiver
/// (with optional manual host/IP fallback, e.g. Tailscale) and incrementally pushes sealed
/// `.aac` chunks + `bookmarks.jsonl` + `meetings.jsonl` to `bee_ingest.py --serve`.
final class MacLanSyncBridge {
    static let serviceType = "_beerecorder._tcp"
    static let defaultPort = 18820
    private static let keyLastSyncedAt = "bee.macSyncLastSyncedAt"
    private static let keyLastUploadedBookmarksSha1 = "bee.macSyncLastUploadedBookmarksSha1"
    private static let keyLastUploadedMeetingsSha1 = "bee.macSyncLastUploadedMeetingsSha1"

    private struct DiscoveredMac: Equatable {
        let displayName: String
        let baseURL: URL
    }

    private struct ManifestResponse: Decodable {
        let files: [String: Int]
        let bookmarks_sha1: String
        let meetings_sha1: String?
    }

    private struct TriggerResponse: Decodable {
        let ok: Bool
        let pending_dates: [String]?
        let pending_sessions: Int?
    }

    private let syncQueue = DispatchQueue(label: "dev.openbee.lansync", qos: .utility)
    private let browserQueue = DispatchQueue(label: "dev.openbee.lanbrowser", qos: .utility)
    private let session: URLSession
    private var authToken: String?

    private var browser: NWBrowser?
    private var discoveredMac: DiscoveredMac?
    private var manualHostString: String = ""
    private var isSyncing: Bool = false
    private var needsFollowUpSync: Bool = false
    private var lastSyncedAt: Date?
    private var lastAutoSyncAt: Date = .distantPast

    var onStatusChange: ((MacSyncStatus) -> Void)?
    var onManualSyncFeedback: ((MacManualSyncFeedback) -> Void)?
    var onLog: ((String, String) -> Void)?
    var onMacDiscovered: (() -> Void)?
    var onFollowUpSyncNeeded: (() -> Void)?

    init(aesCtrKeyHex: String?, manualHost: String = "") {
        self.authToken = Self.deriveAuthToken(aesCtrKeyHex: aesCtrKeyHex)
        self.manualHostString = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedTs = UserDefaults.standard.double(forKey: Self.keyLastSyncedAt)
        if savedTs > 0 {
            self.lastSyncedAt = Date(timeIntervalSince1970: savedTs)
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 60
        cfg.waitsForConnectivity = false
        cfg.allowsCellularAccess = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: cfg)
    }

    static func deriveAuthToken(aesCtrKeyHex: String?) -> String? {
        guard let raw = aesCtrKeyHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              raw.count == 32 else {
            return nil
        }
        let digest = SHA256.hash(data: Data("\(raw):bee-lan-sync-v1".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func startDiscovery() {
        browserQueue.async { [weak self] in
            guard let self else { return }
            self.browser?.cancel()

            let params = NWParameters()
            params.includePeerToPeer = true
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.serviceType, domain: "local.")
            let b = NWBrowser(for: descriptor, using: params)

            b.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed(let err):
                    self.onLog?("SYNC", "Bonjour 浏览失败: \(err.localizedDescription)")
                case .waiting(let err):
                    self.onLog?("SYNC", "局域网浏览等待权限/网络: \(err.localizedDescription)")
                default:
                    break
                }
            }

            b.browseResultsChangedHandler = { [weak self] results, _ in
                self?.handleBrowseResults(results)
            }

            b.start(queue: self.browserQueue)
            self.browser = b
        }
    }

    func updateAuthKey(aesCtrKeyHex: String?) {
        let newToken = Self.deriveAuthToken(aesCtrKeyHex: aesCtrKeyHex)
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.authToken = newToken
            if newToken != nil, self.discoveredMac != nil || self.parseManualEndpoint(self.manualHostString) != nil {
                self.onFollowUpSyncNeeded?()
            }
        }
    }

    func setManualHost(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.manualHostString = trimmed
            if self.discoveredMac == nil {
                if let fallback = self.parseManualEndpoint(trimmed) {
                    self.onStatusChange?(.online(host: fallback.displayName, lastSyncedAt: self.lastSyncedAt))
                } else {
                    self.onStatusChange?(.searching)
                }
            }
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var found: DiscoveredMac?
        for res in results {
            guard case let .service(name, _, _, _) = res.endpoint else { continue }
            var host = "\(name).local"
            var port = Self.defaultPort
            if case let .bonjour(txt) = res.metadata {
                if let h = txt.dictionary["host"], !h.isEmpty {
                    host = h
                }
                if let pStr = txt.dictionary["port"], let p = Int(pStr), p > 0 {
                    port = p
                }
            }
            if let url = URL(string: "http://\(host):\(port)") {
                found = DiscoveredMac(displayName: name, baseURL: url)
                break
            }
        }

        syncQueue.async { [weak self] in
            guard let self else { return }
            let previous = self.discoveredMac
            self.discoveredMac = found

            if let found {
                if previous != found {
                    self.onLog?("SYNC", "发现局域网 Mac：\(found.displayName) (\(found.baseURL.absoluteString))")
                    self.onStatusChange?(.online(host: found.displayName, lastSyncedAt: self.lastSyncedAt))
                    self.onMacDiscovered?()
                }
            } else if previous != nil {
                self.onLog?("SYNC", "局域网 Mac 已离开")
                if let fallback = self.parseManualEndpoint(self.manualHostString) {
                    self.onStatusChange?(.online(host: fallback.displayName, lastSyncedAt: self.lastSyncedAt))
                } else {
                    self.onStatusChange?(.searching)
                }
            }
        }
    }

    private func parseManualEndpoint(_ raw: String) -> DiscoveredMac? {
        guard !raw.isEmpty else { return nil }
        var normalized = raw
        if !normalized.contains("://") {
            normalized = "http://\(normalized)"
        }
        guard var comps = URLComponents(string: normalized), let host = comps.host, !host.isEmpty else {
            return nil
        }
        if comps.port == nil {
            comps.port = Self.defaultPort
        }
        guard let url = comps.url else { return nil }
        return DiscoveredMac(displayName: host, baseURL: url)
    }

    func syncNow(
        segments: [RecordedSegment],
        excludingActiveFileName: String?,
        bookmarksFileURL: URL,
        meetingsFileURL: URL,
        reason: String,
        isManual: Bool = false,
        triggerMinutesAfterSync: Bool = false
    ) {
        syncQueue.async { [weak self] in
            guard let self else { return }

            if !isManual && Date().timeIntervalSince(self.lastAutoSyncAt) < 2.0 {
                let wasPending = self.needsFollowUpSync
                self.needsFollowUpSync = true
                if !self.isSyncing && !wasPending {
                    self.syncQueue.asyncAfter(deadline: .now() + 2.1) { [weak self] in
                        guard let self, self.needsFollowUpSync, !self.isSyncing else { return }
                        self.needsFollowUpSync = false
                        self.onFollowUpSyncNeeded?()
                    }
                }
                return
            }
            if self.isSyncing {
                self.needsFollowUpSync = true
                return
            }

            guard let token = self.authToken else {
                if isManual {
                    self.onStatusChange?(.offline(reason: "缺少密钥，无法鉴权"))
                    self.onManualSyncFeedback?(MacManualSyncFeedback(kind: .failed("缺少密钥")))
                    self.onLog?("SYNC", "缺少 aes_ctr_key_hex，无法派生同步 Token")
                }
                return
            }

            var candidates: [DiscoveredMac] = []
            if let d = self.discoveredMac {
                candidates.append(d)
            }
            if let m = self.parseManualEndpoint(self.manualHostString), !candidates.contains(m) {
                candidates.append(m)
            }

            guard !candidates.isEmpty else {
                if isManual {
                    self.onStatusChange?(.offline(reason: "未在局域网发现 Mac"))
                    self.onManualSyncFeedback?(MacManualSyncFeedback(kind: .failed("未发现 Mac")))
                    self.onLog?("SYNC", "手动同步失败：未在局域网发现 Mac（请确认 Mac 已运行 bee_ingest --serve）")
                } else {
                    self.onStatusChange?(.searching)
                }
                return
            }

            self.isSyncing = true
            self.lastAutoSyncAt = Date()
            if isManual, let firstHost = candidates.first?.displayName {
                self.onStatusChange?(.syncing(host: firstHost, completed: 0, total: 0))
            }
            let bgGuard = BackgroundTaskGuard(name: "dev.openbee.lansync")

            self.performSyncPass(
                candidates: candidates,
                token: token,
                segments: segments,
                excludingActiveFileName: excludingActiveFileName,
                bookmarksFileURL: bookmarksFileURL,
                meetingsFileURL: meetingsFileURL,
                reason: reason,
                isManual: isManual,
                triggerMinutesAfterSync: triggerMinutesAfterSync
            ) { [weak self] in
                bgGuard.end()
                guard let self else { return }
                self.syncQueue.async {
                    self.isSyncing = false
                    if self.needsFollowUpSync {
                        self.needsFollowUpSync = false
                        self.syncQueue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                            self?.onFollowUpSyncNeeded?()
                        }
                    }
                }
            }
        }
    }

    private func performSyncPass(
        candidates: [DiscoveredMac],
        token: String,
        segments: [RecordedSegment],
        excludingActiveFileName: String?,
        bookmarksFileURL: URL,
        meetingsFileURL: URL,
        reason: String,
        isManual: Bool,
        triggerMinutesAfterSync: Bool,
        completion: @escaping () -> Void
    ) {
        // Resolve first reachable candidate via GET /v1/manifest
        var selected: DiscoveredMac?
        var manifest: ManifestResponse?
        var lastErr: String = "无法连接 Mac"

        var attemptErrors: [String] = []
        for cand in candidates {
            let isLocalBonjour = (cand.baseURL.host?.hasSuffix(".local") == true)
            let timeout: TimeInterval = isLocalBonjour ? 2.5 : 10.0
            switch fetchManifestSync(baseURL: cand.baseURL, token: token, timeout: timeout) {
            case .success(let m):
                selected = cand
                manifest = m
            case .failure(let err):
                let nsErr = err as NSError
                lastErr = "\(cand.baseURL.host ?? cand.displayName): \(err.localizedDescription) (code=\(nsErr.code))"
                attemptErrors.append(lastErr)
            }
            if selected != nil { break }
        }

        guard let target = selected, let remoteManifest = manifest else {
            let joinedErr = attemptErrors.isEmpty ? lastErr : attemptErrors.joined(separator: " | ")
            if isManual {
                onStatusChange?(.offline(reason: "Mac 不可达"))
                onManualSyncFeedback?(MacManualSyncFeedback(kind: .failed("Mac 不可达")))
                onLog?("SYNC", "同步失败 (\(reason))：\(joinedErr)")
            } else if discoveredMac == nil {
                onStatusChange?(.searching)
            } else {
                onStatusChange?(.offline(reason: "Mac 暂不可达"))
            }
            completion()
            return
        }

        // Diff sealed local segments against Mac manifest
        let toUpload = segments.filter { seg in
            if seg.fileName == excludingActiveFileName { return false }
            if !RecordingSegmentWriter.isValidSegment(
                fileName: seg.fileName,
                fileSizeBytes: seg.fileSizeBytes,
                durationSeconds: seg.durationSeconds
            ) { return false }
            let key = "\(seg.dateFolder)/\(seg.fileName)"
            let remoteSize = remoteManifest.files[key]
            return remoteSize != Int(seg.fileSizeBytes)
        }.sorted { $0.createdAt < $1.createdAt }

        let localBookmarksData = try? Data(contentsOf: bookmarksFileURL)
        let localBookmarksSha1: String = localBookmarksData.map {
            Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined()
        } ?? ""
        let lastUploadedBmSha1 = UserDefaults.standard.string(forKey: Self.keyLastUploadedBookmarksSha1) ?? ""
        let needBookmarksUpload: Bool = {
            guard let data = localBookmarksData, !data.isEmpty else { return false }
            if remoteManifest.bookmarks_sha1.isEmpty { return true }
            return localBookmarksSha1 != remoteManifest.bookmarks_sha1 && localBookmarksSha1 != lastUploadedBmSha1
        }()

        let localMeetingsData = try? Data(contentsOf: meetingsFileURL)
        let localMeetingsSha1: String = localMeetingsData.map {
            Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined()
        } ?? ""
        let remoteMeetingsSha1 = remoteManifest.meetings_sha1 ?? ""
        let lastUploadedMtgSha1 = UserDefaults.standard.string(forKey: Self.keyLastUploadedMeetingsSha1) ?? ""
        let needMeetingsUpload: Bool = {
            guard let data = localMeetingsData, !data.isEmpty else { return false }
            if remoteMeetingsSha1.isEmpty { return true }
            return localMeetingsSha1 != remoteMeetingsSha1 && localMeetingsSha1 != lastUploadedMtgSha1
        }()

        let totalTasks = toUpload.count + (needBookmarksUpload ? 1 : 0) + (needMeetingsUpload ? 1 : 0)
        if totalTasks == 0 {
            if triggerMinutesAfterSync {
                handleMinutesTrigger(target: target, token: token)
                completion()
                return
            }
            // No new data transferred — preserve the previous real `lastSyncedAt` timestamp unchanged.
            onStatusChange?(.online(host: target.displayName, lastSyncedAt: lastSyncedAt))
            if isManual {
                onManualSyncFeedback?(MacManualSyncFeedback(kind: .upToDate))
                onLog?("SYNC", "已与 \(target.displayName) 核对，无新数据需要同步")
            }
            completion()
            return
        }

        onStatusChange?(.syncing(host: target.displayName, completed: 0, total: totalTasks))
        var uploadedFiles = 0
        var uploadedBookmarks = false
        var uploadedMeetings = false
        var completed = 0
        var failedCount = 0
        var consecutiveFailures = 0
        var abortedByDisconnect = false

        for (idx, seg) in toUpload.enumerated() {
            let ok = uploadSegmentSync(baseURL: target.baseURL, token: token, segment: seg)
            if ok {
                uploadedFiles += 1
                consecutiveFailures = 0
            } else {
                failedCount += 1
                consecutiveFailures += 1
            }
            completed += 1
            onStatusChange?(.syncing(host: target.displayName, completed: completed, total: totalTasks))

            // Fast circuit-breaker: if Mac drops offline mid-batch, stop after 2 consecutive failures
            if consecutiveFailures >= 2 {
                let remainingSegments = toUpload.count - (idx + 1)
                failedCount += remainingSegments + (needBookmarksUpload ? 1 : 0) + (needMeetingsUpload ? 1 : 0)
                abortedByDisconnect = true
                onLog?("SYNC", "连续 \(consecutiveFailures) 次上传失败，提前熔断本轮同步（剩余 \(remainingSegments) 段待下次补传）")
                break
            }
        }

        if !abortedByDisconnect, needBookmarksUpload, let bmData = localBookmarksData {
            if uploadBookmarksSync(baseURL: target.baseURL, token: token, data: bmData) {
                uploadedBookmarks = true
                UserDefaults.standard.set(localBookmarksSha1, forKey: Self.keyLastUploadedBookmarksSha1)
            } else {
                failedCount += 1
            }
            completed += 1
            onStatusChange?(.syncing(host: target.displayName, completed: completed, total: totalTasks))
        }

        // Upload meetings.jsonl AFTER all audio segments & bookmarks so Mac auto-extraction sees complete audio
        if !abortedByDisconnect, needMeetingsUpload, let mtgData = localMeetingsData {
            if uploadMeetingsSync(baseURL: target.baseURL, token: token, data: mtgData) {
                uploadedMeetings = true
                UserDefaults.standard.set(localMeetingsSha1, forKey: Self.keyLastUploadedMeetingsSha1)
            } else {
                failedCount += 1
            }
            completed += 1
            onStatusChange?(.syncing(host: target.displayName, completed: completed, total: totalTasks))
        }

        let didTransferAnyData = uploadedFiles > 0 || uploadedBookmarks || uploadedMeetings
        if didTransferAnyData {
            let now = Date()
            lastSyncedAt = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.keyLastSyncedAt)
        }

        if failedCount == 0 {
            onStatusChange?(.online(host: target.displayName, lastSyncedAt: lastSyncedAt))
            var extras: [String] = []
            if uploadedMeetings { extras.append("会议标记") }
            if uploadedBookmarks { extras.append("重点标记") }
            let extraNote = extras.isEmpty ? "" : (" + " + extras.joined(separator: " + "))
            onLog?("SYNC", "已推送 \(uploadedFiles) 段录音\(extraNote)到 \(target.displayName) (\(reason))")
            if triggerMinutesAfterSync {
                handleMinutesTrigger(target: target, token: token)
            } else if isManual {
                if didTransferAnyData {
                    onManualSyncFeedback?(MacManualSyncFeedback(kind: .uploaded(files: uploadedFiles, bookmarks: uploadedBookmarks, meetings: uploadedMeetings)))
                } else {
                    onManualSyncFeedback?(MacManualSyncFeedback(kind: .upToDate))
                }
            }
        } else {
            onStatusChange?(.offline(reason: "部分同步失败 (\(failedCount) 项)"))
            onLog?("SYNC", "同步到 \(target.displayName) 部分失败：成功 \(uploadedFiles) 段，失败 \(failedCount) 项")
            if isManual {
                onManualSyncFeedback?(MacManualSyncFeedback(kind: .failed("失败 \(failedCount) 项")))
            }
        }
        completion()
    }

    private func fetchManifestSync(baseURL: URL, token: String, timeout: TimeInterval = 5) -> Result<ManifestResponse, Error> {
        let url = baseURL.appendingPathComponent("v1/manifest")
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue(token, forHTTPHeaderField: "X-Bee-Token")

        let sem = DispatchSemaphore(value: 0)
        var result: Result<ManifestResponse, Error> = .failure(URLError(.timedOut))

        session.dataTask(with: req) { data, resp, error in
            defer { sem.signal() }
            if let error {
                result = .failure(error)
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                result = .failure(URLError(.badServerResponse))
                return
            }
            guard http.statusCode == 200, let data else {
                result = .failure(NSError(
                    domain: "MacLanSync",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                ))
                return
            }
            do {
                let decoded = try JSONDecoder().decode(ManifestResponse.self, from: data)
                result = .success(decoded)
            } catch {
                result = .failure(error)
            }
        }.resume()

        _ = sem.wait(timeout: .now() + timeout + 1.0)
        return result
    }

    private func uploadSegmentSync(baseURL: URL, token: String, segment: RecordedSegment) -> Bool {
        guard let body = try? Data(contentsOf: segment.url, options: .mappedIfSafe), !body.isEmpty else {
            return false
        }
        let url = baseURL
            .appendingPathComponent("v1/file")
            .appendingPathComponent(segment.dateFolder)
            .appendingPathComponent(segment.fileName)
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "PUT"
        req.setValue(token, forHTTPHeaderField: "X-Bee-Token")
        req.setValue("audio/aac", forHTTPHeaderField: "Content-Type")

        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.uploadTask(with: req, from: body) { _, resp, error in
            if error == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 25)
        return ok
    }

    private func handleMinutesTrigger(target: DiscoveredMac, token: String) {
        switch triggerMinutesSync(baseURL: target.baseURL, token: token) {
        case .success(let info):
            onStatusChange?(.online(host: target.displayName, lastSyncedAt: lastSyncedAt))
            if info.sessions > 0 {
                onLog?("SYNC", "已触发 \(target.displayName) 生成纪要（\(info.days) 天 · \(info.sessions) 场）")
            } else {
                onLog?("SYNC", "已核对 \(target.displayName)，所有历史与今日纪要均已是最新")
            }
            onManualSyncFeedback?(MacManualSyncFeedback(kind: .triggeredMinutes(days: info.days, sessions: info.sessions)))
        case .failure(let err):
            onStatusChange?(.offline(reason: "触发纪要失败"))
            onLog?("SYNC", "触发 Mac 生成纪要失败：\(err.localizedDescription)")
            onManualSyncFeedback?(MacManualSyncFeedback(kind: .failed("触发失败")))
        }
    }

    private func triggerMinutesSync(baseURL: URL, token: String) -> Result<(days: Int, sessions: Int), Error> {
        let url = baseURL.appendingPathComponent("v1/trigger")
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-Bee-Token")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let body = Data("{}".utf8)

        let sem = DispatchSemaphore(value: 0)
        var result: Result<(days: Int, sessions: Int), Error> = .failure(URLError(.timedOut))
        session.uploadTask(with: req, from: body) { data, resp, error in
            defer { sem.signal() }
            if let error {
                result = .failure(error)
                return
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                result = .failure(NSError(
                    domain: "MacLanSync",
                    code: code,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"]
                ))
                return
            }
            do {
                let decoded = try JSONDecoder().decode(TriggerResponse.self, from: data)
                let days = decoded.pending_dates?.count ?? 0
                let sessions = decoded.pending_sessions ?? 0
                result = .success((days: days, sessions: sessions))
            } catch {
                result = .failure(error)
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return result
    }

    private func uploadBookmarksSync(baseURL: URL, token: String, data: Data) -> Bool {
        let url = baseURL.appendingPathComponent("v1/bookmarks")
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "PUT"
        req.setValue(token, forHTTPHeaderField: "X-Bee-Token")
        req.setValue("application/x-ndjson; charset=utf-8", forHTTPHeaderField: "Content-Type")

        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.uploadTask(with: req, from: data) { _, resp, error in
            if error == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return ok
    }

    private func uploadMeetingsSync(baseURL: URL, token: String, data: Data) -> Bool {
        let url = baseURL.appendingPathComponent("v1/meetings")
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "PUT"
        req.setValue(token, forHTTPHeaderField: "X-Bee-Token")
        req.setValue("application/x-ndjson; charset=utf-8", forHTTPHeaderField: "Content-Type")

        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.uploadTask(with: req, from: data) { _, resp, error in
            if error == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return ok
    }
}
