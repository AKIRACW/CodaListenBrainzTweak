import SwiftUI
import UIKit
import Foundation
import Combine

// MARK: - Entry point for Objective-C

@objc(CodaLBSettingsHost)
final class CodaLBSettingsHost: NSObject {
    @objc static func makeController() -> UIViewController {
        let host = UIHostingController(rootView: CodaLBRootView())
        host.title = "ListenBrainz"
        host.view.backgroundColor = UIColor.systemGroupedBackground
        return host
    }
}

private var LBManager: CodaLBManager { CodaLBManager.lbShared() }

private func lbRGB(_ hex: Int, _ alpha: Double = 1.0) -> Color {
    Color(red: Double((hex >> 16) & 0xFF) / 255.0,
          green: Double((hex >> 8) & 0xFF) / 255.0,
          blue: Double(hex & 0xFF) / 255.0,
          opacity: alpha)
}

private func lbHexColor(_ hex: Int, _ alpha: CGFloat = 1.0) -> UIColor {
    UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha)
}

private func lbFormatCount(_ value: Int) -> String {
    if value >= 10000 {
        return String(format: "%.1f万", Double(value) / 10000.0)
    }
    let f = NumberFormatter()
    f.numberStyle = .decimal
    return f.string(from: NSNumber(value: value)) ?? "\(value)"
}

private func lbShortDate(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M/d HH:mm"
    return f.string(from: date)
}

// MARK: - ListenBrainz mark

private struct ListenBrainzMarkView: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 27.0, size.height / 30.0)
            let ox = (size.width - 27.0 * scale) / 2.0
            let oy = (size.height - 30.0 * scale) / 2.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * scale, y: oy + y * scale)
            }
            var left = Path()
            left.move(to: pt(13, 1))
            left.addLine(to: pt(1, 8))
            left.addLine(to: pt(1, 22))
            left.addLine(to: pt(13, 29))
            left.closeSubpath()
            context.fill(left, with: .color(lbRGB(0x353070)))

            var right = Path()
            right.move(to: pt(14, 1))
            right.addLine(to: pt(26, 8))
            right.addLine(to: pt(26, 22))
            right.addLine(to: pt(14, 29))
            right.closeSubpath()
            context.fill(right, with: .color(lbRGB(0xEB743B)))
        }
    }
}

// MARK: - Settings model

@MainActor
private final class CodaLBSettingsModel: ObservableObject {
    @Published var token: String = ""
    @Published var userName: String = ""
    @Published var isEnabled: Bool = true
    @Published var playingNowEnabled: Bool = true
    @Published var logEnabled: Bool = true
    @Published var showFloatingButton: Bool = true
    @Published var thresholdPercent: Double = 50
    @Published var statusText: String = ""
    @Published var validationMessage: String?
    @Published var validationOK: Bool = false
    @Published var validating: Bool = false
    @Published var revealToken: Bool = false

    init() {
        reload()
    }

    func reload() {
        let m = LBManager
        token = m.token
        userName = m.userName
        isEnabled = m.isEnabled
        playingNowEnabled = m.playingNowEnabled
        logEnabled = m.logEnabled
        showFloatingButton = m.showFloatingButton
        thresholdPercent = min(100.0, max(1.0, m.thresholdPercent))
        statusText = m.statusText
    }

    func refreshStatus() {
        let m = LBManager
        let nextStatus = m.statusText
        if statusText != nextStatus {
            statusText = nextStatus
        }
        let nextUser = m.userName
        if userName != nextUser && !validating {
            userName = nextUser
        }
    }

    func setEnabled(_ value: Bool) {
        let m = LBManager
        m.isEnabled = value
        isEnabled = value
        refreshStatus()
    }

    func setPlayingNowEnabled(_ value: Bool) {
        let m = LBManager
        m.playingNowEnabled = value
        playingNowEnabled = value
    }

    func setLogEnabled(_ value: Bool) {
        let m = LBManager
        m.logEnabled = value
        logEnabled = value
        refreshStatus()
    }

    func setShowFloatingButton(_ value: Bool) {
        let m = LBManager
        m.showFloatingButton = value
        showFloatingButton = value
    }

    func setThresholdPercent(_ value: Double) {
        let rounded = min(100.0, max(1.0, value.rounded()))
        let m = LBManager
        m.thresholdPercent = rounded
        thresholdPercent = rounded
    }

    func validateToken() {
        let raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            validationOK = false
            validationMessage = "请输入 ListenBrainz User Token。"
            return
        }
        validating = true
        validationOK = false
        validationMessage = nil
        LBManager.validateAndSaveToken(raw) { [weak self] ok, message in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.validating = false
                self.validationOK = ok
                self.validationMessage = message
                self.reload()
            }
        }
    }

    func close() {
        LBManager.settingsDidClose()
    }
}

// MARK: - Root settings view

private struct CodaLBRootView: View {
    @StateObject private var model = CodaLBSettingsModel()
    @Environment(\.dismiss) private var dismiss
    private let timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                dataSection
                reportSection
                floatingSection
                statusSection
                footerSection
            }
            .navigationTitle("ListenBrainz 播放上报")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("完成") {
                        dismiss()
                        Task {
                            try? await Task.sleep(nanoseconds: 350_000_000)
                            model.close()
                        }
                    }
                }
            }
        }
        .onReceive(timer) { _ in
            model.refreshStatus()
        }
    }

    private var accountSection: some View {
        Section {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(lbRGB(0xF1F3F8))
                        .frame(width: 40, height: 40)
                    ListenBrainzMarkView()
                        .frame(width: 20, height: 22)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.userName.isEmpty ? "未配置账号" : model.userName)
                        .font(.headline)
                    Text(model.userName.isEmpty ? "校验 Token 后显示用户名" : "已登录 ListenBrainz")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Group {
                    if model.revealToken {
                        TextField("粘贴 User Token", text: $model.token)
                    } else {
                        SecureField("粘贴 User Token", text: $model.token)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .font(.system(.subheadline, design: .monospaced))

                Button {
                    model.revealToken.toggle()
                } label: {
                    Image(systemName: model.revealToken ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
            }

            Button {
                model.validateToken()
            } label: {
                HStack(spacing: 8) {
                    if model.validating {
                        ProgressView().scaleEffect(0.8)
                    }
                    Text(model.validating ? "正在校验…" : "校验并保存 Token")
                }
            }
            .disabled(model.validating)

            if let message = model.validationMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(model.validationOK ? .green : .red)
            }
        } header: {
            Text("ListenBrainz 账号")
        } footer: {
            Text("Token 可在 listenbrainz.org/settings 的 User token 一栏获取。")
        }
    }

    private var dataSection: some View {
        Section("收听数据") {
            NavigationLink {
                CodaLBStatsView()
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white)
                            .frame(width: 38, height: 38)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.8)
                            )
                        ListenBrainzMarkView()
                            .frame(width: 19, height: 21)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("收听洞察")
                            .font(.body.weight(.semibold))
                        Text("查看 ListenBrainz 收听统计、排行与趋势")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var reportSection: some View {
        Section("上报设置") {
            Toggle("自动上报", isOn: Binding(
                get: { model.isEnabled },
                set: { model.setEnabled($0) }
            ))
            Toggle("发送 playing_now", isOn: Binding(
                get: { model.playingNowEnabled },
                set: { model.setPlayingNowEnabled($0) }
            ))
            Toggle("记录调试日志", isOn: Binding(
                get: { model.logEnabled },
                set: { model.setLogEnabled($0) }
            ))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("上报门槛")
                    Spacer()
                    Text("\(Int(model.thresholdPercent))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(value: Binding(
                    get: { model.thresholdPercent },
                    set: { model.setThresholdPercent($0) }
                ), in: 1...100, step: 1)
                Text("达到 曲长 × \(Int(model.thresholdPercent))%（最高 240 秒）后提交 single")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var floatingSection: some View {
        Section {
            Toggle("显示悬浮球", isOn: Binding(
                get: { model.showFloatingButton },
                set: { model.setShowFloatingButton($0) }
            ))
        } header: {
            Text("悬浮球")
        } footer: {
            Text("关闭悬浮球后，仍可在 Coda 前台任意位置三指长按约 0.8 秒打开本设置。")
        }
    }

    private var statusSection: some View {
        Section("播放状态") {
            Text(model.statusText.isEmpty ? "暂无状态" : model.statusText)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            NavigationLink {
                CodaLBLogsView()
            } label: {
                Label("调试日志", systemImage: "doc.text.magnifyingglass")
            }
        }
    }

    private var footerSection: some View {
        Section {
            Text("CodaListenBrainz v1.4.0 · 三指长按任意位置进入设置")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .listRowBackground(Color.clear)
        }
    }
}

// MARK: - Logs

private struct CodaLBLogsView: View {
    @State private var text: String = ""
    @State private var copied: Bool = false
    private let logChanged = NotificationCenter.default.publisher(
        for: Notification.Name("CodaLBLogDidChangeNotification")
    )

    var body: some View {
        Group {
            if text.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 34))
                        .foregroundStyle(.tertiary)
                    Text("暂无调试日志")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemGroupedBackground))
            } else {
                ScrollView {
                    Text(text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }
        .navigationTitle("调试日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text.isEmpty)

                Button(role: .destructive) {
                    LBManager.clearLogs()
                    text = LBManager.logsText
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(text.isEmpty)
            }
        }
        .onAppear {
            text = LBManager.logsText
        }
        .onReceive(logChanged) { _ in
            text = LBManager.logsText
        }
    }
}

// MARK: - Stats models

private struct LBArtist: Codable, Identifiable, Hashable {
    let name: String
    let count: Int
    var id: String { name }
}

private struct LBTrack: Codable, Identifiable, Hashable {
    let track: String
    let artist: String
    let release: String?
    let count: Int
    var id: String { "\(track)|\(artist)" }
}

private struct LBDay: Codable, Identifiable, Hashable {
    let date: Date
    let label: String
    let count: Int
    var id: String { "\(label)|\(date.timeIntervalSince1970)" }
}

private struct LBListen: Codable, Identifiable, Hashable {
    let listenedAt: Date
    let artist: String
    let track: String
    let release: String?
    var id: String { "\(listenedAt.timeIntervalSince1970)|\(track)|\(artist)" }
}

private struct LBStatsCache: Codable {
    var username: String
    var fetchedAt: Date
    var totalListens: Int
    var topArtists: [LBArtist]
    var topRecordings: [LBTrack]
    var dailyActivity: [LBDay]
    var recentListens: [LBListen]
    var officialArtists: Bool
    var officialRecordings: Bool
    var officialActivity: Bool

    var sourceLabel: String {
        if officialArtists || officialRecordings || officialActivity {
            return "ListenBrainz 官方统计"
        }
        return "最近收听记录估算"
    }
}

private enum LBStatsError: LocalizedError {
    case badResponse(Int)

    var errorDescription: String? {
        switch self {
        case .badResponse(let code):
            return "HTTP \(code)"
        }
    }
}

// MARK: - Stats store

@MainActor
private final class CodaLBStatsStore: ObservableObject {
    @Published var cache: LBStatsCache?
    @Published var isRefreshing: Bool = false
    @Published var errorMessage: String?

    init() {
        loadCache()
    }

    var username: String {
        LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasToken: Bool {
        !LBManager.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("CodaListenBrainz", isDirectory: true)
    }

    private func cacheURL(for user: String) -> URL {
        let safe = user.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return cacheDirectory.appendingPathComponent("stats-\(safe).json")
    }

    func loadCache() {
        let user = username
        guard !user.isEmpty else {
            cache = nil
            return
        }
        let url = cacheURL(for: user)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LBStatsCache.self, from: data),
              decoded.username == user else {
            cache = nil
            return
        }
        cache = decoded
    }

    private func saveCache(_ value: LBStatsCache) {
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            try data.write(to: cacheURL(for: value.username), options: .atomic)
            cache = value
        } catch {
            cache = value
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        let user = username
        guard hasToken else {
            errorMessage = "请先在设置中配置并校验 ListenBrainz Token。"
            return
        }
        guard !user.isEmpty else {
            errorMessage = "尚未获取到 ListenBrainz 用户名，请先校验 Token。"
            return
        }

        isRefreshing = true
        errorMessage = nil
        defer { isRefreshing = false }

        let headers = Self.requestHeaders(token: LBManager.token)
        async let listensA = Self.loadListens(user: user, headers: headers)
        async let countA = Self.loadListenCount(user: user, headers: headers)
        async let artistsA = Self.loadArtists(user: user, headers: headers)
        async let recordingsA = Self.loadRecordings(user: user, headers: headers)
        async let activityA = Self.loadActivity(user: user, headers: headers)

        let listens = await listensA
        let countOpt = await countA
        let artistsOpt = await artistsA
        let recordingsOpt = await recordingsA
        let activityOpt = await activityA

        if listens.isEmpty && countOpt == nil && artistsOpt == nil &&
            recordingsOpt == nil && activityOpt == nil {
            errorMessage = "更新失败：无法连接 ListenBrainz，请检查网络或 Token 后重试。"
            return
        }

        let officialArtists = (artistsOpt?.isEmpty == false)
        let officialRecordings = (recordingsOpt?.isEmpty == false)
        let officialActivity = (activityOpt?.isEmpty == false)

        let topArtists = officialArtists ? artistsOpt! : Self.computeArtists(from: listens)
        let topRecordings = officialRecordings ? recordingsOpt! : Self.computeTracks(from: listens)
        let daily = officialActivity
            ? Self.normalizeDays(activityOpt!)
            : Self.computeRecentDays(from: listens, days: 14)
        let total = countOpt ?? max(listens.count, topArtists.reduce(0) { $0 + $1.count })

        let value = LBStatsCache(
            username: user,
            fetchedAt: Date(),
            totalListens: total,
            topArtists: Array(topArtists.prefix(10)),
            topRecordings: Array(topRecordings.prefix(10)),
            dailyActivity: Array(daily.suffix(31)),
            recentListens: listens,
            officialArtists: officialArtists,
            officialRecordings: officialRecordings,
            officialActivity: officialActivity
        )
        saveCache(value)
    }

    // MARK: Networking

    private static func requestHeaders(token: String) -> [String: String] {
        var headers: [String: String] = [
            "Accept": "application/json",
            "User-Agent": "CodaListenBrainzTweak/1.4.0"
        ]
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            headers["Authorization"] = "Token \(trimmed)"
        }
        return headers
    }

    private static func encodedUser(_ user: String) -> String {
        user.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? user
    }

    private static func request(_ url: URL, headers: [String: String]) async throws -> (Int, Data) {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20.0
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, data)
    }

    private static func jsonDict(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func loadListens(user: String, headers: [String: String]) async -> [LBListen] {
        do { return try await fetchListens(user: user, headers: headers) } catch { return [] }
    }

    private static func loadListenCount(user: String, headers: [String: String]) async -> Int? {
        do { return try await fetchListenCount(user: user, headers: headers) } catch { return nil }
    }

    private static func loadArtists(user: String, headers: [String: String]) async -> [LBArtist]? {
        do { return try await fetchArtists(user: user, headers: headers) } catch { return nil }
    }

    private static func loadRecordings(user: String, headers: [String: String]) async -> [LBTrack]? {
        do { return try await fetchRecordings(user: user, headers: headers) } catch { return nil }
    }

    private static func loadActivity(user: String, headers: [String: String]) async -> [LBDay]? {
        do { return try await fetchActivity(user: user, headers: headers) } catch { return nil }
    }

    private static func fetchListens(user: String, headers: [String: String]) async throws -> [LBListen] {
        guard let url = URL(string: "https://api.listenbrainz.org/1/user/\(encodedUser(user))/listens?count=100") else {
            throw LBStatsError.badResponse(0)
        }
        let (status, data) = try await request(url, headers: headers)
        guard status == 200, let root = jsonDict(data),
              let payload = root["payload"] as? [String: Any],
              let raw = payload["listens"] as? [[String: Any]] else {
            throw LBStatsError.badResponse(status)
        }
        var result: [LBListen] = []
        for item in raw {
            guard let ts = (item["listened_at"] as? NSNumber)?.doubleValue, ts > 0 else { continue }
            guard let meta = item["track_metadata"] as? [String: Any] else { continue }
            let track = (meta["track_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let artist = (meta["artist_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if track.isEmpty && artist.isEmpty { continue }
            let releaseRaw = (meta["release_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let release = (releaseRaw?.isEmpty == false) ? releaseRaw : nil
            result.append(LBListen(
                listenedAt: Date(timeIntervalSince1970: ts),
                artist: artist.isEmpty ? "未知歌手" : artist,
                track: track.isEmpty ? "未知歌曲" : track,
                release: release
            ))
        }
        result.sort { $0.listenedAt > $1.listenedAt }
        return result
    }

    private static func fetchListenCount(user: String, headers: [String: String]) async throws -> Int {
        guard let url = URL(string: "https://api.listenbrainz.org/1/user/\(encodedUser(user))/listen-count") else {
            throw LBStatsError.badResponse(0)
        }
        let (status, data) = try await request(url, headers: headers)
        guard status == 200, let root = jsonDict(data),
              let payload = root["payload"] as? [String: Any],
              let count = (payload["count"] as? NSNumber)?.intValue else {
            throw LBStatsError.badResponse(status)
        }
        return count
    }

    private static func fetchArtists(user: String, headers: [String: String]) async throws -> [LBArtist]? {
        guard let url = URL(string: "https://api.listenbrainz.org/1/stats/user/\(encodedUser(user))/artists?range=all_time&count=10") else {
            return nil
        }
        let (status, data) = try await request(url, headers: headers)
        if status == 204 || status == 404 { return nil }
        guard status == 200, let root = jsonDict(data),
              let payload = root["payload"] as? [String: Any],
              let raw = payload["artists"] as? [[String: Any]] else {
            throw LBStatsError.badResponse(status)
        }
        var list: [LBArtist] = []
        for item in raw {
            let name = (item["artist_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let count = (item["listen_count"] as? NSNumber)?.intValue ?? 0
            if !name.isEmpty && count > 0 {
                list.append(LBArtist(name: name, count: count))
            }
        }
        return list.isEmpty ? nil : list
    }

    private static func fetchRecordings(user: String, headers: [String: String]) async throws -> [LBTrack]? {
        guard let url = URL(string: "https://api.listenbrainz.org/1/stats/user/\(encodedUser(user))/recordings?range=all_time&count=10") else {
            return nil
        }
        let (status, data) = try await request(url, headers: headers)
        if status == 204 || status == 404 { return nil }
        guard status == 200, let root = jsonDict(data),
              let payload = root["payload"] as? [String: Any],
              let raw = payload["recordings"] as? [[String: Any]] else {
            throw LBStatsError.badResponse(status)
        }
        var list: [LBTrack] = []
        for item in raw {
            let track = (item["track_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let artist = (item["artist_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let releaseRaw = (item["release_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = (item["listen_count"] as? NSNumber)?.intValue ?? 0
            if !track.isEmpty && count > 0 {
                list.append(LBTrack(
                    track: track,
                    artist: artist.isEmpty ? "未知歌手" : artist,
                    release: (releaseRaw?.isEmpty == false) ? releaseRaw : nil,
                    count: count
                ))
            }
        }
        return list.isEmpty ? nil : list
    }

    private static func fetchActivity(user: String, headers: [String: String]) async throws -> [LBDay]? {
        guard let url = URL(string: "https://api.listenbrainz.org/1/stats/user/\(encodedUser(user))/listening-activity?range=month") else {
            return nil
        }
        let (status, data) = try await request(url, headers: headers)
        if status == 204 || status == 404 { return nil }
        guard status == 200, let root = jsonDict(data),
              let payload = root["payload"] as? [String: Any],
              let raw = payload["listening_activity"] as? [[String: Any]] else {
            throw LBStatsError.badResponse(status)
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "M/d"
        var list: [LBDay] = []
        for item in raw {
            guard let ts = (item["from_ts"] as? NSNumber)?.doubleValue, ts > 0 else { continue }
            let count = (item["listen_count"] as? NSNumber)?.intValue ?? 0
            let date = Date(timeIntervalSince1970: ts)
            list.append(LBDay(date: date, label: f.string(from: date), count: count))
        }
        list.sort { $0.date < $1.date }
        return list.isEmpty ? nil : list
    }

    // MARK: Local fallbacks

    private static func computeArtists(from listens: [LBListen]) -> [LBArtist] {
        var counts: [String: Int] = [:]
        for l in listens {
            counts[l.artist, default: 0] += 1
        }
        return counts.map { LBArtist(name: $0.key, count: $0.value) }
            .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count }
    }

    private static func computeTracks(from listens: [LBListen]) -> [LBTrack] {
        struct Acc {
            let track: String
            let artist: String
            let release: String?
            var count: Int
        }
        var map: [String: Acc] = [:]
        for l in listens {
            let key = "\(l.track)|\(l.artist)"
            if var acc = map[key] {
                acc.count += 1
                map[key] = acc
            } else {
                map[key] = Acc(track: l.track, artist: l.artist, release: l.release, count: 1)
            }
        }
        return map.values.map { LBTrack(track: $0.track, artist: $0.artist, release: $0.release, count: $0.count) }
            .sorted { $0.count == $1.count ? $0.track < $1.track : $0.count > $1.count }
    }

    private static func computeRecentDays(from listens: [LBListen], days: Int) -> [LBDay] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d"
        var result: [LBDay] = []
        for offset in 0..<days {
            guard let date = cal.date(byAdding: .day, value: -(days - 1 - offset), to: today) else { continue }
            let start = cal.startOfDay(for: date)
            let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
            let count = listens.filter { $0.listenedAt >= start && $0.listenedAt < end }.count
            result.append(LBDay(date: date, label: f.string(from: date), count: count))
        }
        return result
    }

    private static func normalizeDays(_ days: [LBDay]) -> [LBDay] {
        let sorted = days.sorted { $0.date < $1.date }
        return Array(sorted.suffix(31))
    }
}

// MARK: - Stats view

private struct CodaLBStatsView: View {
    @StateObject private var store = CodaLBStatsStore()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [lbRGB(0xEDF4FF), lbRGB(0xF8FAFF), lbRGB(0xF6F8FC)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    pageHeader

                    if let error = store.errorMessage {
                        errorBanner(error)
                    }

                    if let cache = store.cache {
                        cacheHeader(cache)
                        if cache.recentListens.isEmpty && cache.topArtists.isEmpty && cache.totalListens == 0 {
                            noDataCard(cache)
                        } else {
                            TimeInsightCard(cache: cache)
                            ListenerTagCard(cache: cache)
                            TrendCard(cache: cache)
                            artistRankingCard(cache)
                            trackRankingCard(cache)
                            recentListensCard(cache)
                        }
                    } else {
                        emptyCard
                    }

                    Text("数据来自 ListenBrainz · 仅手动更新，默认展示本地缓存")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 6)
                        .padding(.bottom, 20)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        .navigationTitle("收听洞察")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    if store.isRefreshing {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(store.isRefreshing)
                .accessibilityLabel("更新收听数据")
            }
        }
    }

    private var pageHeader: some View {
        VStack(spacing: 3) {
            Text("我的 ListenBrainz 收听数据")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            if let cache = store.cache {
                Text("缓存更新于 \(lbShortDate(cache.fetchedAt))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func cacheHeader(_ cache: LBStatsCache) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .font(.caption)
            Text("本地缓存")
                .font(.caption.weight(.semibold))
            Text("·")
                .foregroundStyle(.tertiary)
            Text(cache.sourceLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if store.isRefreshing {
                ProgressView().scaleEffect(0.65)
                Text("更新中…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(lbRGB(0x3F78D8))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.85))
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(lbRGB(0xFFF7E8))
        )
    }

    private var emptyCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(lbRGB(0xEEF3FF))
                    .frame(width: 64, height: 64)
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(lbRGB(0x3F78D8))
            }
            Text("暂无缓存数据")
                .font(.headline)
            Text(store.hasToken
                 ? "点击右上角更新按钮，手动获取 ListenBrainz 收听统计。"
                 : "请先返回设置校验 ListenBrainz Token，再点击更新获取数据。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Task { await store.refresh() }
            } label: {
                HStack(spacing: 6) {
                    if store.isRefreshing {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(store.isRefreshing ? "正在更新…" : "更新数据")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Capsule().fill(lbRGB(0x3F78D8)))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(store.isRefreshing)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
        )
    }

    private func noDataCard(_ cache: LBStatsCache) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "music.note.list")
                .font(.system(size: 28))
                .foregroundStyle(lbRGB(0x3F78D8))
            Text("暂无收听记录")
                .font(.headline)
            Text("累计收听 \(cache.totalListens) 次，当前缓存里还没有最近收听明细。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
        .padding(.horizontal, 18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
        )
    }

    private func artistRankingCard(_ cache: LBStatsCache) -> some View {
        LBRankingCard(
            title: "最常听的歌手",
            subtitle: cache.sourceLabel,
            rows: cache.topArtists.prefix(5).enumerated().map { idx, artist in
                LBRankRow(rank: idx + 1, title: artist.name, subtitle: nil, count: artist.count)
            }
        )
    }

    private func trackRankingCard(_ cache: LBStatsCache) -> some View {
        LBRankingCard(
            title: "最常听的歌曲",
            subtitle: cache.sourceLabel,
            rows: cache.topRecordings.prefix(5).enumerated().map { idx, track in
                LBRankRow(rank: idx + 1, title: track.track, subtitle: track.artist, count: track.count)
            }
        )
    }

    private func recentListensCard(_ cache: LBStatsCache) -> some View {
        RecentListensCard(listens: Array(cache.recentListens.prefix(8)))
    }
}

// MARK: - Time insight card (reference image 1)

private struct LBTimeSlot: Identifiable {
    let id: Int
    let name: String
    let rangeText: String
    let icon: String
    let color: Color
    let count: Int
    let share: Double

    var percent: Int { Int((share * 100.0).rounded()) }

    static func make(from listens: [LBListen]) -> [LBTimeSlot] {
        var counts = [0, 0, 0, 0]
        let cal = Calendar.current
        for l in listens {
            let hour = cal.component(.hour, from: l.listenedAt)
            let idx: Int
            if hour < 6 { idx = 3 }
            else if hour < 12 { idx = 0 }
            else if hour < 18 { idx = 1 }
            else { idx = 2 }
            counts[idx] += 1
        }
        let total = listens.count
        let defs: [(String, String, String, Int)] = [
            ("早晨", "06–12 点", "sunrise.fill", 0x4C7DF0),
            ("下午", "12–18 点", "sun.max.fill", 0x39B56A),
            ("晚间", "18–24 点", "moon.stars.fill", 0x7C4DFF),
            ("深夜", "00–06 点", "moon.fill", 0xE8546B)
        ]
        return (0..<4).map { i in
            LBTimeSlot(
                id: i,
                name: defs[i].0,
                rangeText: defs[i].1,
                icon: defs[i].2,
                color: lbRGB(defs[i].3),
                count: counts[i],
                share: total > 0 ? Double(counts[i]) / Double(total) : 0
            )
        }
    }
}

private struct TimeInsightCard: View {
    let cache: LBStatsCache
    @State private var selectedID: Int = 0
    @State private var didChooseInitial: Bool = false

    private var slots: [LBTimeSlot] { LBTimeSlot.make(from: cache.recentListens) }
    private var selectedSlot: LBTimeSlot {
        slots.first(where: { $0.id == selectedID }) ?? slots[0]
    }
    private var topSlot: LBTimeSlot {
        slots.max(by: { $0.count < $1.count }) ?? slots[0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            donut
            legend
            detailCard
            tipBanner
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.05), radius: 18, x: 0, y: 8)
        )
        .onAppear {
            if !didChooseInitial {
                selectedID = topSlot.id
                didChooseInitial = true
            }
        }
        .onChange(of: cache.fetchedAt) { _ in
            selectedID = topSlot.id
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("你习惯在什么时候听歌")
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(lbRGB(0x151A24))
                Text("结合最近 \(cache.recentListens.count) 次收听 · 按本地时段归类")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Text("最近记录")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(lbRGB(0x2D8B57))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(lbRGB(0xE8F5EC)))
        }
    }

    private var donut: some View {
        ZStack {
            Circle()
                .stroke(lbRGB(0xEDF0F6), lineWidth: 22)
                .frame(width: 176, height: 176)

            if !cache.recentListens.isEmpty {
                let gap = 0.006
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    let start = slots.prefix(index).reduce(0.0) { $0 + $1.share }
                    let end = start + slot.share
                    if slot.share > 0 {
                        let from = min(1.0, start + gap)
                        let to = max(from, min(1.0, end - gap))
                        Circle()
                            .trim(from: CGFloat(from), to: CGFloat(to))
                            .stroke(slot.color, style: StrokeStyle(lineWidth: 22, lineCap: .butt))
                            .frame(width: 176, height: 176)
                            .rotationEffect(.degrees(-90))
                    }
                }
            }

            VStack(spacing: 3) {
                if cache.recentListens.isEmpty {
                    Text("—")
                        .font(.system(size: 38, weight: .heavy, design: .rounded))
                        .foregroundStyle(lbRGB(0x151A24))
                    Text("暂无记录")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(selectedSlot.percent)%")
                        .font(.system(size: 38, weight: .heavy, design: .rounded))
                        .foregroundStyle(lbRGB(0x151A24))
                        .monospacedDigit()
                    Text(selectedSlot.name)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(lbRGB(0x151A24))
                    Text("\(selectedSlot.count) 次收听")
                        .font(.caption)
                        .foregroundStyle(selectedSlot.color)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
    }

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(slots) { slot in
                Button {
                    selectedID = slot.id
                } label: {
                    let selected = slot.id == selectedSlot.id
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(slot.color)
                                .frame(width: 9, height: 9)
                            Text(slot.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(lbRGB(0x1C2430))
                            Spacer(minLength: 2)
                            Text("\(slot.percent)%")
                                .font(.headline.weight(.heavy))
                                .foregroundStyle(selected ? slot.color : lbRGB(0x1C2430))
                                .monospacedDigit()
                        }
                        HStack {
                            Text("\(slot.count) 次")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Spacer()
                            Text(slot.rangeText)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .fill(selected ? slot.color.opacity(0.08) : lbRGB(0xF1F3F8))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .stroke(selected ? slot.color.opacity(0.45) : Color.clear, lineWidth: 1.3)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var detailCard: some View {
        let slot = selectedSlot
        let topArtist = cache.topArtists.first?.name ?? "暂无数据"
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(slot.color.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: slot.icon)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(slot.color)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(slot.name)听歌 · 收听画像")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(lbRGB(0x1C2430))
                    Text("主力歌手 \(topArtist)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                metricBox(label: "收听次数", value: "\(slot.count)", unit: "次")
                metricBox(label: "时段占比", value: "\(slot.percent)", unit: "%")
                metricBox(label: "累计收听", value: lbFormatCount(cache.totalListens), unit: "次")
            }

            Text(insightText(slot: slot, topArtist: topArtist))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
                .overlay(lbRGB(0xE7EAF0))

            Text("仅依据 ListenBrainz 最近 \(cache.recentListens.count) 次收听记录按本地时间统计，不代表全部历史。")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(lbRGB(0xF2F4F8))
        )
    }

    private func metricBox(label: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 17, weight: .heavy, design: .rounded))
                    .foregroundStyle(lbRGB(0x1C2430))
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                Text(unit)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white)
        )
    }

    private func insightText(slot: LBTimeSlot, topArtist: String) -> String {
        let name = slot.name
        let artist = topArtist == "暂无数据" ? "你常听的歌手" : topArtist
        switch slot.id {
        case 0:
            return "你常在早晨打开音乐，\(name)时段的 \(slot.count) 次收听里有不少 \(artist) 的作品，适合用轻快节奏开启一天。"
        case 1:
            return "下午是你稳定的收听时段，共 \(slot.count) 次记录；\(artist) 出现的频率最高，适合作为工作或通勤背景。"
        case 2:
            return "晚间是你最活跃的收听时间段之一，共 \(slot.count) 次记录；\(artist) 是你这段时间最常听的歌手。"
        default:
            return "深夜仍保持听歌习惯，共 \(slot.count) 次记录；\(artist) 陪你度过较晚的时段，注意适当降低音量。"
        }
    }

    private var tipBanner: some View {
        let top = topSlot
        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(lbRGB(0x2FA35B))
                .font(.subheadline)
            Text("「\(top.name)」是你最活跃的收听时段，共 \(top.count) 次，占最近记录的 \(top.percent)%。")
                .font(.caption)
                .foregroundStyle(lbRGB(0x2F6B47))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(lbRGB(0xEAF6EE))
        )
    }
}

// MARK: - Listener tag card (reference image 2 top)

private struct ListenerTagCard: View {
    let cache: LBStatsCache

    private var slots: [LBTimeSlot] { LBTimeSlot.make(from: cache.recentListens) }
    private var topSlot: LBTimeSlot {
        slots.max(by: { $0.count < $1.count }) ?? slots[0]
    }
    private var topArtist: String {
        cache.topArtists.first?.name ?? "暂无数据"
    }
    private var personaTitle: String {
        switch topSlot.id {
        case 0: return "晨间唤醒派"
        case 1: return "午后漫步者"
        case 2: return "晚间音乐玩家"
        default: return "深夜耳机党"
        }
    }
    private var personaSubtitle: String {
        "ListenBrainz · \(topSlot.name)偏好"
    }
    private var personaDescription: String {
        if cache.recentListens.isEmpty {
            return "还没有足够的收听记录，更新后会自动生成你的收听标签。"
        }
        return "你最常在\(topSlot.name)听歌，最近 \(cache.recentListens.count) 次记录里 \(topSlot.name)占 \(topSlot.percent)%；\(topArtist) 是你最常听的歌手。"
    }
    private var radarValues: [CGFloat] {
        let maxCount = max(1, slots.map { $0.count }.max() ?? 1)
        return slots.map { CGFloat($0.count) / CGFloat(maxCount) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("我的收听标签")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(lbRGB(0x2F3745))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(lbRGB(0xF0F2F7)))
                Text("近 \(min(cache.recentListens.count, 100)) 次")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 9) {
                    Text(personaTitle)
                        .font(.title2.weight(.heavy))
                        .foregroundStyle(lbRGB(0x12161E))
                    Text(personaSubtitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(lbRGB(0x3F78D8))
                    Text(personaDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            tagChip("# \(topSlot.name) \(topSlot.percent)%")
                            tagChip("# \(topArtist)", minScale: 0.55)
                        }
                        HStack(spacing: 6) {
                            tagChip("# 累计 \(lbFormatCount(cache.totalListens)) 次")
                            tagChip("# 听歌时段")
                        }
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                RadarChartView(
                    values: radarValues,
                    labels: ["早晨", "下午", "晚间", "深夜"],
                    colors: slots.map { $0.color }
                )
                .frame(width: 120, height: 126)
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.05), radius: 18, x: 0, y: 8)
        )
    }

    private func tagChip(_ text: String, minScale: CGFloat = 0.75) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(lbRGB(0x343C4A))
            .lineLimit(1)
            .minimumScaleFactor(minScale)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(lbRGB(0xEFEFF4)))
    }
}

private struct RadarChartView: View {
    let values: [CGFloat]
    let labels: [String]
    let colors: [Color]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let center = CGPoint(x: w / 2.0, y: h / 2.0)
            let radius = min(w, h) * 0.31

            ZStack {
                Canvas { context, _ in
                    // Grid diamonds.
                    for level in [CGFloat(0.34), CGFloat(0.67), CGFloat(1.0)] {
                        var path = Path()
                        for i in 0..<4 {
                            let angle = -CGFloat.pi / 2.0 + CGFloat(i) * CGFloat.pi / 2.0
                            let pt = CGPoint(
                                x: center.x + cos(angle) * radius * level,
                                y: center.y + sin(angle) * radius * level
                            )
                            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                        }
                        path.closeSubpath()
                        context.stroke(path, with: .color(lbRGB(0xD9DEE8)), lineWidth: 0.8)
                    }

                    // Axes.
                    for i in 0..<4 {
                        let angle = -CGFloat.pi / 2.0 + CGFloat(i) * CGFloat.pi / 2.0
                        let pt = CGPoint(
                            x: center.x + cos(angle) * radius,
                            y: center.y + sin(angle) * radius
                        )
                        var path = Path()
                        path.move(to: center)
                        path.addLine(to: pt)
                        context.stroke(path, with: .color(lbRGB(0xE1E5ED)), lineWidth: 0.6)
                    }

                    // Data polygon.
                    var data = Path()
                    var points: [CGPoint] = []
                    for i in 0..<4 {
                        let value = i < values.count ? max(0, min(1, values[i])) : 0
                        let angle = -CGFloat.pi / 2.0 + CGFloat(i) * CGFloat.pi / 2.0
                        let pt = CGPoint(
                            x: center.x + cos(angle) * radius * value,
                            y: center.y + sin(angle) * radius * value
                        )
                        points.append(pt)
                        if i == 0 { data.move(to: pt) } else { data.addLine(to: pt) }
                    }
                    data.closeSubpath()
                    context.fill(data, with: .color(lbRGB(0x3F78D8, 0.16)))
                    context.stroke(data, with: .color(lbRGB(0x3F78D8)), lineWidth: 1.5)

                    for (i, pt) in points.enumerated() {
                        let color = i < colors.count ? colors[i] : lbRGB(0x3F78D8)
                        let rect = CGRect(x: pt.x - 3.0, y: pt.y - 3.0, width: 6.0, height: 6.0)
                        context.fill(Path(ellipseIn: rect), with: .color(color))
                    }
                }

                if labels.count >= 4 {
                    Text(labels[0])
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .position(x: w / 2.0, y: 8)
                    Text(labels[1])
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .position(x: w - 13, y: h / 2.0)
                    Text(labels[2])
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .position(x: w / 2.0, y: h - 8)
                    Text(labels[3])
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .position(x: 13, y: h / 2.0)
                }
            }
        }
    }
}

// MARK: - Trend card (reference image 2 bottom)

private struct TrendCard: View {
    let cache: LBStatsCache

    private var days: [LBDay] {
        Array(cache.dailyActivity.suffix(14))
    }

    private var current7: Int {
        days.suffix(7).reduce(0) { $0 + $1.count }
    }

    private var previous7: Int {
        let prefix = days.dropLast(min(7, days.count))
        return prefix.suffix(7).reduce(0) { $0 + $1.count }
    }

    private var deltaText: String {
        guard !days.isEmpty else { return "—" }
        if previous7 == 0 {
            return current7 > 0 ? "新增 \(current7) 次" : "持平"
        }
        let pct = Double(current7 - previous7) / Double(previous7) * 100.0
        let sign = pct >= 0 ? "+" : ""
        return "\(sign)\(Int(pct.rounded()))%"
    }

    private var rangeText: String {
        guard days.count >= 2 else { return "暂无趋势数据" }
        let prev = Array(days.dropLast(min(7, days.count))).suffix(7)
        let cur = Array(days.suffix(7))
        if prev.isEmpty || cur.isEmpty { return "共 \(days.count) 天" }
        return "\(prev.first?.label ?? "")–\(prev.last?.label ?? "") → \(cur.first?.label ?? "")–\(cur.last?.label ?? "")"
    }

    private var averageDaily: Double {
        guard !days.isEmpty else { return 0 }
        let total = days.reduce(0) { $0 + $1.count }
        return Double(total) / Double(days.count)
    }

    private var yearText: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy"
        return f.string(from: cache.fetchedAt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(yearText) 年收听趋势")
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(lbRGB(0x151A24))
                Text("近 \(days.count) 天每日收听次数 · 默认展示缓存")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 9) {
                statTile(label: "近 7 天", value: "\(current7)", unit: "次", color: lbRGB(0x2D9C55))
                statTile(label: "日均", value: String(format: "%.1f", averageDaily), unit: "次", color: lbRGB(0x3F78D8))
                statTile(label: "累计", value: lbFormatCount(cache.totalListens), unit: "次", color: lbRGB(0x151A24))
            }

            VStack(spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("较上期")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(lbRGB(0x1C2430))
                    Spacer()
                    Text(rangeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("7 天收听变化")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(deltaText)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(current7 >= previous7 ? lbRGB(0x2D9C55) : lbRGB(0xC04D4D))
                        .monospacedDigit()
                }
            }

            DailyTrendChart(days: days)
                .frame(height: 188)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(lbRGB(0xF2F4F8))
                )

            HStack(spacing: 16) {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(lbRGB(0x2D9C55))
                        .frame(width: 8, height: 8)
                    Text("每日收听（次）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 5) {
                    Capsule()
                        .fill(lbRGB(0x3F78D8))
                        .frame(width: 12, height: 2)
                    Text("3 日均值")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if cache.officialActivity {
                    Text("官方 activity")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.05), radius: 18, x: 0, y: 8)
        )
    }

    private func statTile(label: String, value: String, unit: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.system(size: 21, weight: .heavy, design: .rounded))
                    .foregroundStyle(color)
                    .minimumScaleFactor(0.65)
                    .lineLimit(1)
                Text(unit)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(lbRGB(0xF2F4F8))
        )
    }
}

private struct DailyTrendChart: View {
    let days: [LBDay]

    var body: some View {
        Canvas { context, size in
            guard !days.isEmpty else { return }
            let left: CGFloat = 24
            let right: CGFloat = 8
            let top: CGFloat = 10
            let bottom: CGFloat = 22
            let plotW = max(1, size.width - left - right)
            let plotH = max(1, size.height - top - bottom)
            let maxCount = max(1, days.map { $0.count }.max() ?? 1)
            let yMax = Double(maxCount) * 1.18

            // Horizontal grid lines and y-axis labels.
            let gridLevels = [0.0, yMax / 2.0, yMax]
            for (idx, value) in gridLevels.enumerated() {
                let ratio = CGFloat(value / yMax)
                let y = top + plotH * (1.0 - ratio)
                var line = Path()
                line.move(to: CGPoint(x: left, y: y))
                line.addLine(to: CGPoint(x: size.width - right, y: y))
                context.stroke(
                    line,
                    with: .color(lbRGB(0xDDE2EA)),
                    style: StrokeStyle(lineWidth: 0.8, dash: idx == 1 ? [3, 3] : [])
                )
                let label = Text("\(Int(value.rounded()))")
                    .font(.system(size: 8))
                    .foregroundColor(lbRGB(0x8A93A3))
                context.draw(label, at: CGPoint(x: left - 10, y: y))
            }

            let count = days.count
            let slot = plotW / CGFloat(max(count, 1))
            let barW = min(12.0, max(4.0, slot * 0.46))
            var points: [CGPoint] = []

            for (i, day) in days.enumerated() {
                let cx = left + slot * CGFloat(i) + slot / 2.0
                let height = max(1.5, CGFloat(Double(day.count) / yMax) * plotH)
                let rect = CGRect(
                    x: cx - barW / 2.0,
                    y: top + plotH - height,
                    width: barW,
                    height: height
                )
                let isLast = (i == count - 1)
                let fill = isLast ? lbRGB(0x2D9C55) : lbRGB(0xCDD4DF)
                context.fill(Path(roundedRect: rect, cornerRadius: 3.5), with: .color(fill))
                points.append(CGPoint(x: cx, y: top + plotH - height))

                if i % 3 == 0 || isLast {
                    let label = Text(day.label)
                        .font(.system(size: 8))
                        .foregroundColor(lbRGB(0x7E8796))
                    context.draw(label, at: CGPoint(x: cx, y: size.height - 8))
                }
            }

            // 3-day moving average line.
            if count >= 2 {
                var maValues: [Double] = []
                for i in 0..<count {
                    let start = max(0, i - 2)
                    let slice = days[start...i]
                    let avg = Double(slice.reduce(0) { $0 + $1.count }) / Double(slice.count)
                    maValues.append(avg)
                }
                var line = Path()
                for (i, value) in maValues.enumerated() {
                    let cx = left + slot * CGFloat(i) + slot / 2.0
                    let y = top + plotH - CGFloat(value / yMax) * plotH
                    let pt = CGPoint(x: cx, y: y)
                    if i == 0 { line.move(to: pt) } else { line.addLine(to: pt) }
                }
                context.stroke(
                    line,
                    with: .color(lbRGB(0x3F78D8)),
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                )
                if let last = points.last {
                    let r = CGRect(x: last.x - 2.8, y: last.y - 2.8, width: 5.6, height: 5.6)
                    context.fill(Path(ellipseIn: r), with: .color(lbRGB(0x3F78D8)))
                }
            }
        }
    }
}

// MARK: - Ranking / recent cards

private struct LBRankRow: Identifiable {
    let id = UUID()
    let rank: Int
    let title: String
    let subtitle: String?
    let count: Int
}

private struct LBRankingCard: View {
    let title: String
    let subtitle: String
    let rows: [LBRankRow]

    private var maxCount: Int {
        max(1, rows.map { $0.count }.max() ?? 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(lbRGB(0x151A24))
                Spacer()
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            if rows.isEmpty {
                Text("暂无排行数据")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else {
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(row.rank)")
                            .font(.system(size: 13, weight: .heavy, design: .rounded))
                            .foregroundStyle(row.rank <= 3 ? lbRGB(0x3F78D8) : lbRGB(0x98A0AE))
                            .frame(width: 18, alignment: .center)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(row.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(lbRGB(0x1C2430))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(row.count) 次")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            if let sub = row.subtitle, !sub.isEmpty {
                                Text(sub)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(lbRGB(0xF0F2F7))
                                    Capsule()
                                        .fill(lbRGB(0x4C7DF0).opacity(row.rank == 1 ? 0.95 : 0.55))
                                        .frame(width: max(4, g.size.width * CGFloat(row.count) / CGFloat(maxCount)))
                                }
                            }
                            .frame(height: 5)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.05), radius: 18, x: 0, y: 8)
        )
    }
}

private struct RecentListensCard: View {
    let listens: [LBListen]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("最近收听")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(lbRGB(0x151A24))
                Spacer()
                Text("ListenBrainz")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if listens.isEmpty {
                Text("暂无最近收听记录")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(Array(listens.enumerated()), id: \.element.id) { _, item in
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(lbRGB(0xEEF3FF))
                                .frame(width: 32, height: 32)
                            Image(systemName: "music.note")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(lbRGB(0x3F78D8))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.track)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(lbRGB(0x1C2430))
                                .lineLimit(1)
                            Text(item.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text(lbShortDate(item.listenedAt))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                    if item.id != listens.last?.id {
                        Divider().overlay(lbRGB(0xEEF0F4))
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.05), radius: 18, x: 0, y: 8)
        )
    }
}