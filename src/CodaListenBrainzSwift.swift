import SwiftUI
import UIKit
import Foundation
import Combine
import CryptoKit
import ImageIO

private var LBManager: CodaLBManager { CodaLBManager.lbShared() }

/// Clamp a server-supplied numeric value to a safe Int range. A hostile or
/// corrupt payload (1e100, "inf", NaN via lbDouble) must never trap an
/// Int(...) conversion and take the host app down with it. Private to this
/// file (the Manager file defines lbDouble but no clamp helper), so the
/// name cannot collide across the module.
private func lbIntClampedSwift(_ value: Any?, lower: Int = -1_000_000_000,
                               upper: Int = 1_000_000_000) -> Int {
    let d = lbDouble(value)
    guard d.isFinite else { return 0 }
    return Int(min(max(d, Double(lower)), Double(upper)))
}

/// Copy text without syncing it to the user's other devices via Universal
/// Clipboard, and let it expire from the pasteboard after 10 minutes
/// (logs / playlist text can contain listening history).
private func lbCopyLocalOnly(_ text: String) {
    UIPasteboard.general.setItems(
        [[UIPasteboard.typeAutomatic: text]],
        options: [.localOnly: true,
                  .expirationDate: Date().addingTimeInterval(600)])
}

private func lbHexColor(_ hex: Int, _ alpha: CGFloat = 1.0) -> UIColor {
    UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha)
}

/// Maps the palette's fixed light-mode hexes to dark-mode equivalents.
private func lbDarkVariant(for hex: Int) -> Int {
    switch hex {
    // Text
    case 0x12161E: return 0xF5F8FD
    case 0x151A24: return 0xF2F5FA
    case 0x1C2430: return 0xE9EEF7
    case 0x2B3140: return 0xDDE4EF
    case 0x2F3745: return 0xDCE3EE
    case 0x343C4A: return 0xE3E9F2
    // Accents and semantic status colors
    case 0x3F78D8: return 0x6B9BFF
    case 0x4C7DF0: return 0x7BA4FF
    case 0x4B3FA8: return 0x6B5FD6
    case 0x39B56A: return 0x55D488
    case 0x2D9C55: return 0x4FD07C
    case 0x2D8B57: return 0x58D08A
    case 0x2FA35B: return 0x54D488
    case 0x2F6B47: return 0xA6E6BC
    case 0xC04D4D: return 0xFF7E7E
    case 0xB26B00: return 0xFFC46B
    case 0x7A5200: return 0xFFD9A0
    case 0x7C4DFF: return 0x9C7BFF
    case 0xE8546B: return 0xFF7D92
    case 0x98A0AE: return 0x8E99AC
    // ListenBrainz mark on the dark logo tile
    case 0x353070: return 0x9A92F0
    case 0xEB743B: return 0xF58A4C
    // Page background gradient
    case 0xEDF4FF: return 0x0C1220
    case 0xF8FAFF: return 0x141B2B
    case 0xF6F8FC: return 0x0D131E
    // Secondary fills / soft badges
    case 0xF1F3F8, 0xF2F4F8, 0xF0F2F7: return 0x232A37
    case 0xEFEFF4: return 0x262C39
    case 0xEEF3FF: return 0x18243A
    // Borders, dividers, chart grids and tracks
    case 0xEDF0F6: return 0x2C3647
    case 0xE7EAF0: return 0x343D4E
    case 0xEEF0F4: return 0x2E3644
    case 0xD5DAE5: return 0x3A4456
    case 0xD9DEE8: return 0x343D4E
    case 0xE1E5ED: return 0x2E3746
    case 0xDDE2EA: return 0x303949
    // Soft status banners
    case 0xE8F5EC: return 0x163323
    case 0xEAF6EE: return 0x153022
    case 0xFFF7E8: return 0x34281A
    case 0xFFF3D9: return 0x3A2C15
    // Chart bars and axis labels
    case 0xCDD4DF: return 0x4B566A
    case 0x8A93A3, 0x7E8796: return 0x9AA6B8
    default: return hex
    }
}

private func lbRGB(_ hex: Int, _ alpha: Double = 1.0) -> Color {
    Color(uiColor: UIColor { traits in
        let resolved = traits.userInterfaceStyle == .dark ? lbDarkVariant(for: hex) : hex
        return lbHexColor(resolved, CGFloat(alpha))
    })
}

private func lbDynamicColor(light: Int, dark: Int, lightAlpha: CGFloat = 1.0, darkAlpha: CGFloat = 1.0) -> Color {
    Color(uiColor: UIColor { traits in
        let darkMode = traits.userInterfaceStyle == .dark
        return lbHexColor(darkMode ? dark : light, darkMode ? darkAlpha : lightAlpha)
    })
}

/// Semantic surfaces that adapt to the system light/dark appearance.
private enum LBTheme {
    /// Card / sheet surface.
    static let card = lbDynamicColor(light: 0xFFFFFF, dark: 0x1B212C)
    /// Slightly raised surface nested inside a card.
    static let raised = lbDynamicColor(light: 0xFFFFFF, dark: 0x2C3647)
    /// Logo tile: white in light mode, raised dark surface in dark mode
    /// (the mark itself brightens via lbDarkVariant). A near-white tile in
    /// dark mode was glaring and hid the white .primary entry icons.
    static let logoTile = lbDynamicColor(light: 0xFFFFFF, dark: 0x2A2F3A)
    /// Brand-orange entry icon, brightened in dark mode.
    static let entryIcon = lbDynamicColor(light: 0xEB743B, dark: 0xF58A4C)
    /// Strong blue behind white text (keeps enough contrast in dark mode).
    static let accentFill = lbDynamicColor(light: 0x3F78D8, dark: 0x3A66C8)
    static let cardShadow = Color(uiColor: UIColor { traits in
        UIColor.black.withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.38 : 0.05)
    })
}

private let lbShortDateTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "M/d HH:mm"
    return f
}()

/// Decode an image file/data downsampled to at most `maxPixel` on the long
/// edge (ImageIO thumbnail), so a huge cover never lands in memory at full
/// resolution. Returns nil for unreadable/oversized input.
private func lbDownsampledImage(data: Data, maxPixel: Int = 512) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return lbThumbnail(from: source, maxPixel: maxPixel)
}

private func lbDownsampledImage(atPath path: String, maxPixel: Int = 512) -> UIImage? {
    let url = URL(fileURLWithPath: path)
    // Local files are trusted more than downloads, but still cap the size.
    if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
       let size = attributes[.size] as? NSNumber,
       size.int64Value > 20 * 1024 * 1024 {
        return nil
    }
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return lbThumbnail(from: source, maxPixel: maxPixel)
}

private func lbThumbnail(from source: CGImageSource, maxPixel: Int) -> UIImage? {
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        return nil
    }
    return UIImage(cgImage: cg)
}

private func lbListenTime(_ ts: Int) -> String {
    lbShortDateTimeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
}

/// Kick off Coda's local cover index scan in the background at plugin
/// start so the first track change does not wait on index building.
/// Non-blocking; the scan runs on a utility queue.
func lbPrewarmCodaArtworkIndex() {
    CodaLocalArtwork.shared.reload()
}

/// Loads Coda's local cover first, then races ListenBrainz metadata/Cover
/// Art Archive against the iTunes artwork search (small size tier, urgent
/// so list-page loads never crowd out the floating ball).
func lbLoadFloatingCover(track: String, artist: String, album: String,
                         bypassNegativeCache: Bool = false,
                         completion: @escaping (UIImage?, String) -> Void) {
    let cleanTrack = track.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
    let query = cleanAlbum.isEmpty ? "\(cleanArtist) \(cleanTrack)" : "\(cleanArtist) \(cleanAlbum)"
    let kind: LBArtworkKind = cleanAlbum.isEmpty ? .track : .album
    let token = LBManager.token
    _ = Task.detached(priority: .utility) {
        var image: UIImage?
        var source = "无"
        // On a retry, re-scan Coda's local cache in the background: the
        // cover file for the currently playing track often lands on disk
        // after playback starts, so a later attempt can hit it locally.
        if bypassNegativeCache { CodaLocalArtwork.shared.reload() }
        if let path = CodaLocalArtwork.shared.localCover(track: cleanTrack, artist: cleanArtist, album: cleanAlbum) {
            image = lbDownsampledImage(atPath: path, maxPixel: LBArtworkSize.small.maxPixel)
            if image != nil { source = "Coda 本机缓存" }
        }
        if image == nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let loaded = await LBArtworkLoader.shared.loadWithSource(
                source: nil, fallbackQuery: query, kind: kind,
                artist: cleanArtist, release: cleanAlbum, track: cleanTrack,
                token: token, size: .small, urgent: true,
                bypassNegativeCache: bypassNegativeCache)
            image = loaded.0
            source = loaded.1
        }
        DispatchQueue.main.async {
            completion(image, source)
        }
    }
}

// MARK: - ListenBrainz mark

/// Official ListenBrainz logo (listenbrainz.org favicon-256.png,
/// downscaled to 120px and palette-quantized, embedded as base64
/// because the dylib ships without a resource bundle). Used only to
/// identify the ListenBrainz service in the account row.
private enum LBLogoImage {
    static let image: UIImage? = {
        let chunks: [String] = [
        "iVBORw0KGgoAAAANSUhEUgAAAHgAAAB4CAMAAAAOusbgAAAA/1BMVEUAAADrdDs1MHA3LXE0L2/mczgAAH9/fwDnbTb/VVVVVVX/",
        "fwA5OXTpcjr/AAA0Lm01MHHtdTvtdDvudTsAAP81MHLpcjo1MXLrczv/qlX//wA1L3A0MHAAAFU0Lm42MHBVAFW/fz81L3A0MHDb",
        "bS3Wdjk/H19VVap/AH+qVVX/f38AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABHAb4L",
        "AAAAQHRSTlMA/f4V7hUCAhYDAwINLQEv126pywG1TW2QAwGSkwNOKwMEYFcPDQgDAgMCAAAAAAAAAAAAAAAAAAAAAAAAAAAA+tlE",
        "IgAAAghJREFUeNrt29tygjAQBuBNFDxgkSpWRau21Z7e/wG7gFVrKCQxYafTzYW337CZP17kDwAvzRWG+W/vs213iDRABDDIWma3",
        "6xFAsLhDujV2l8JoLWUHYSEWB4jbodNHgJdEym4JC3GPI+/5d3HA4xmyZ1hMHwCeYu+bO1rJYp1hISaetzp8h9d5bl7DOO8+RJEv",
        "9+24ueoXH+e9zHxFaHZiFdjXvDFCnbW8XAqM0dq7jlYeoefk4nOr4TJakYcIySbYabRwc8c/p1wDu9tq/BfqnCKkA+O8A8hunXeK",
        "U94kFWwd7CBa1xHShG+d9+58PprCGK3ANlppqEbIAMatjq3+tSojZASLKc57GTuJkBlcbvXSRYRMYZz3Xv8oq4mQOVweZZnulGeN",
        "rDasG61hbYSs4CJaDXSI/0LzRONzzWDc6o/ardadsjlcRGsQ/87qTdkCrt3q5gjdAuO8D9UfvEkMWBsYo6UeZHhkdE1YK1iIAHoq",
        "LM2WFdxnmGGGGWaYYYYZZphhhhlmmGGGGWaYYYYZZphhhhn+dzDN9Q/ZhRfhFR/hpSbVNS7hxTXdVT1hOYGwjkFXQCGs3BCWjAhr",
        "VXRFMsLqHGFZkK4eSVgINazATty2y41Kv2779EQ1Z8JiN2GVnbC8T/dcgfCBBuGTFOURTtDWI5zvaK3af3Z0pCkeWgHd07K/u74A",
        "/EJUyUGAGqoAAAAASUVORK5CYII="
        ]
        guard let data = Data(base64Encoded: chunks.joined()) else { return nil }
        return UIImage(data: data, scale: 3.0)
    }()
}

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
    @Published var dragQuickControls: Bool = true
    @Published var floatingMaterial: String = kLBFloatingMaterialVinyl
    @Published var thresholdPercent: Double = 50
    @Published var statusText: String = ""
    @Published var validationMessage: String?
    @Published var validationOK: Bool = false
    @Published var validating: Bool = false
    @Published var revealToken: Bool = false
    @Published var tokenStoredInsecurely: Bool = false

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
        dragQuickControls = m.dragQuickControlsEnabled
        floatingMaterial = m.floatingMaterial
        thresholdPercent = min(100.0, max(1.0, m.thresholdPercent))
        statusText = m.statusText
        tokenStoredInsecurely = m.tokenStoredInsecurely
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
        if tokenStoredInsecurely != m.tokenStoredInsecurely {
            tokenStoredInsecurely = m.tokenStoredInsecurely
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

    func setDragQuickControls(_ value: Bool) {
        let m = LBManager
        m.dragQuickControlsEnabled = value
        dragQuickControls = value
    }

    func setFloatingMaterial(_ value: String) {
        let m = LBManager
        m.floatingMaterial = value
        floatingMaterial = m.floatingMaterial
    }

    func commitThreshold() {
        let rounded = min(100.0, max(1.0, thresholdPercent.rounded()))
        thresholdPercent = rounded
        let m = LBManager
        if abs(m.thresholdPercent - rounded) > 0.001 {
            m.thresholdPercent = rounded
        }
    }

    func clearAccount() {
        LBManager.clearToken()
        reload()
        token = ""
        userName = ""
        validationOK = true
        validationMessage = "已清除本地保存的 ListenBrainz Token 与待重试记录。"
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
                // On failure keep the typed token so a typo can be fixed
                // in place; reload() would overwrite it with the old
                // saved token. Success reloads to pick up the account.
                if ok { self.reload() }
            }
        }
    }

    func close() {
        LBManager.settingsDidClose()
    }
}

// MARK: - Root settings view

struct CodaLBRootView: View {
    @StateObject private var model = CodaLBSettingsModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                dataSection
                reportSection
                floatingSection
                LBStatusSection()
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
    }

    private var accountSection: some View {
        Section {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 40, height: 40)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.8)
                        )
                    if let logo = LBLogoImage.image {
                        Image(uiImage: logo)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                    } else {
                        ListenBrainzMarkView()
                            .frame(width: 20, height: 22)
                    }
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

            if !model.token.isEmpty || !model.userName.isEmpty {
                Button(role: .destructive) {
                    model.clearAccount()
                } label: {
                    Label("清除 Token / 退出账号", systemImage: "trash")
                }
            }

            if model.tokenStoredInsecurely {
                Label("Token 未能存入钥匙串，已以明文保存在本机（UserDefaults）。请勿在不可信设备上使用，建议清除后重新校验保存。",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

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
        Section("ListenBrainz") {
            dataEntry(english: "Listens", icon: "list.bullet.rectangle",
                      detail: "最近收听与正在播放，可标记 Love / Hate") {
                CodaLBListensView()
            }
            dataEntry(english: "Stats", icon: "chart.bar.xaxis",
                      detail: "收听统计、排行、封面与趋势") {
                CodaLBStatsView()
            }
            dataEntry(english: "Taste", icon: "heart.text.square",
                      detail: "标记为 Loved / Hated 的歌曲") {
                CodaLBTasteView()
            }
            dataEntry(english: "Playlists", icon: "music.note.list",
                      detail: "我的歌单与曲目") {
                CodaLBPlaylistsView(createdFor: false)
            }
            dataEntry(english: "Created for You", icon: "sparkles",
                      detail: "ListenBrainz 为你生成的歌单") {
                CodaLBPlaylistsView(createdFor: true)
            }
        }
    }

    private func dataEntry<Destination: View>(english: String, icon: String,
                                              detail: String,
                                              @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(LBTheme.logoTile)
                        .frame(width: 38, height: 38)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.8)
                        )
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(LBTheme.entryIcon)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(english)
                        .font(.body.weight(.semibold))
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                Slider(value: $model.thresholdPercent, in: 1...100, step: 1, onEditingChanged: { editing in
                    if !editing { model.commitThreshold() }
                })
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
            Toggle("拖动快捷控制", isOn: Binding(
                get: { model.dragQuickControls },
                set: { model.setDragQuickControls($0) }
            ))
            Picker("外圈材质", selection: Binding(
                get: { model.floatingMaterial },
                set: { model.setFloatingMaterial($0) }
            )) {
                Text("黑胶唱片").tag(kLBFloatingMaterialVinyl)
                Text("透明玻璃").tag(kLBFloatingMaterialFrosted)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("悬浮球")
        } footer: {
            Text("悬浮控件就是一张旋转的唱片，中心唱片标显示当前专辑封面并随盘面一起旋转。黑胶唱片：黑色盘面、细沟槽与斜向光泽；透明玻璃唱片：半透明彩胶盘面，颜色取自当前封面主色，能透出下层界面。音乐播放时匀速旋转，暂停时停转。拖动唱片时周围会出现上一曲 / 下一曲 / 播放暂停三个快捷按钮，把唱片拖到按钮上松开即可触发，唱片会回到原位；不拖到按钮上松开则照常吸边。关闭悬浮球后，仍可在 Coda 前台任意位置三指长按约 0.8 秒打开本设置。")
        }
    }

    private var footerSection: some View {
        Section {
            Text("CodaListenBrainz v\(kLBVersion) · SwiftUI 收听洞察 / 三指长按或悬浮球打开设置")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .listRowBackground(Color.clear)
        }
    }
}

private struct LBStatusSection: View {
    @State private var statusText: String = ""
    private let timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        Section("播放状态") {
            Text(statusText.isEmpty ? "暂无状态" : statusText)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            NavigationLink {
                CodaLBLogsView()
            } label: {
                Label("调试日志", systemImage: "doc.text.magnifyingglass")
            }
        }
        .onAppear {
            statusText = LBManager.statusText
        }
        .onReceive(timer) { _ in
            let next = LBManager.statusText
            if next != statusText {
                statusText = next
            }
        }
    }
}

// MARK: - Logs

private struct LBExportFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct CodaLBLogsView: View {
    @State private var text: String = ""
    @State private var copied: Bool = false
    @State private var exportFile: LBExportFile?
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
                    lbCopyLocalOnly(text)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .disabled(text.isEmpty)

                Button {
                    exportFile = LBManager.makeLogExportFile().map { LBExportFile(url: $0) }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(text.isEmpty)
                .accessibilityLabel("导出日志")

                Button(role: .destructive) {
                    LBManager.clearLogs()
                    text = LBManager.logsText
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(text.isEmpty)
            }
        }
        .sheet(item: $exportFile) { file in
            LBActivityShareView(items: [file.url])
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

private enum LBTimeRange: String, Codable, CaseIterable, Identifiable, Sendable {
    case week = "this_week"
    case month = "this_month"
    case year = "this_year"
    case lastWeek = "last_week"
    case lastMonth = "last_month"
    case lastYear = "last_year"
    case all = "all_time"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: return "本周"
        case .month: return "本月"
        case .year: return "今年"
        case .lastWeek: return "上周"
        case .lastMonth: return "上月"
        case .lastYear: return "去年"
        case .all: return "全部"
        }
    }

    var englishTitle: String {
        switch self {
        case .week: return "This Week"
        case .month: return "This Month"
        case .year: return "This Year"
        case .lastWeek: return "Last Week"
        case .lastMonth: return "Last Month"
        case .lastYear: return "Last Year"
        case .all: return "All Time"
        }
    }

    private static func mondayStart(of date: Date, calendar: Calendar) -> Date {
        let day = calendar.startOfDay(for: date)
        let weekday = calendar.component(.weekday, from: day) // 1 = Sunday ... 7 = Saturday
        let daysSinceMonday = (weekday + 5) % 7
        return calendar.date(byAdding: .day, value: -daysSinceMonday, to: day) ?? day
    }

    /// Period boundaries use the device time zone (`Calendar.current`);
    /// ListenBrainz's web UI may bucket by the account time zone instead, so
    /// day/week/month totals can differ slightly around midnight. The stats
    /// footer states this convention to the user.
    func interval(now: Date = Date()) -> (start: Date?, end: Date?) {
        let cal = Calendar.current
        let nowStart = cal.startOfDay(for: now)
        switch self {
        case .all:
            return (nil, nil)
        case .week:
            let start = Self.mondayStart(of: now, calendar: cal)
            return (start, now)
        case .month:
            let start = cal.date(from: cal.dateComponents([.year, .month], from: now))!
            return (start, now)
        case .year:
            let start = cal.date(from: cal.dateComponents([.year], from: now))!
            return (start, now)
        case .lastWeek:
            let thisWeekStart = Self.mondayStart(of: now, calendar: cal)
            let start = cal.date(byAdding: .day, value: -7, to: thisWeekStart)!
            return (start, thisWeekStart)
        case .lastMonth:
            let thisMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: now))!
            let start = cal.date(byAdding: .month, value: -1, to: thisMonthStart)!
            return (start, thisMonthStart)
        case .lastYear:
            let thisYearStart = cal.date(from: cal.dateComponents([.year], from: now))!
            let start = cal.date(byAdding: .year, value: -1, to: thisYearStart)!
            return (start, thisYearStart)
        }
    }

    func contains(_ timestamp: Int, now: Date = Date()) -> Bool {
        guard timestamp > 0 else { return false }
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        if self == .all { return date <= now }
        let (start, end) = interval(now: now)
        if let start = start, date < start { return false }
        if let end = end, date >= end { return false }
        return true
    }

    func chartUnit(now: Date = Date()) -> LBChartUnit {
        switch self {
        case .year, .lastYear: return .month
        case .all: return .year
        default: return .day
        }
    }

    var averageLabel: String {
        switch chartUnit() {
        case .day: return "每天平均"
        case .month: return "每月平均"
        case .year: return "每年平均"
        }
    }

    var chartUnitLabel: String {
        switch chartUnit() {
        case .day: return "天"
        case .month: return "月"
        case .year: return "年"
        }
    }
}

private enum LBChartUnit {
    case day, month, year
}

private struct LBArtist: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let count: Int
    var imageURL: String?
    var id: String { name }
}

private struct LBAlbum: Codable, Identifiable, Hashable, Sendable {
    let release: String
    let artist: String
    let count: Int
    var coverURL: String?
    var sampleTrack: String? = nil
    var id: String { "\(release.count):\(release)|\(artist)" }
}

private struct LBTrack: Codable, Identifiable, Hashable, Sendable {
    let track: String
    let artist: String
    let release: String
    let count: Int
    var coverURL: String?
    var id: String { "\(track.count):\(track)|\(artist)" }
}

private struct LBDay: Codable, Identifiable, Hashable, Sendable {
    let day: String
    let count: Int
    var id: String { day }
}

private struct LBListen: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let listenedAt: Int
    let track: String
    let artist: String
    let release: String
    let duration: Double
    var releaseMBID: String?
    var artistMBID: String?
    var releaseYear: Int?
    var genres: [String]?
    var coverURL: String? = nil
}

private struct LBWeekdayHour: Codable, Hashable, Sendable {
    let weekday: Int
    let hour: Int
    let count: Int
}

private struct LBDecadeCount: Codable, Identifiable, Hashable, Sendable {
    let decade: String
    let count: Int
    var id: String { decade }
}

private struct LBGenreCount: Codable, Identifiable, Hashable, Sendable {
    let genre: String
    let count: Int
    var id: String { genre }
}

private struct LBEvolutionSeries: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let values: [Int]
    var id: String { name }
}

/// Aggregation key for (title, artist) pairs. A struct key avoids the
/// collisions a "\(title)|\(artist)" string key has when a name itself
/// contains "|".
private struct LBNamePairKey: Hashable, Sendable {
    let first: String
    let second: String
}

/// Identity of one listen for pagination de-duplication. Includes every
/// distinguishing field the API may provide so distinct listens in the same
/// second are kept; truly identical repeats are handled by counting
/// multiplicities per page (see fetchAllListens).
private struct LBListenDedupKey: Hashable, Sendable {
    let listenedAt: Int
    let track: String
    let artist: String
    let release: String
    let recordingMSID: String
    let trackMBID: String
    let releaseMBID: String
    let durationMillis: Int
}

private struct LBStatsCache: Codable, Sendable {
    let username: String
    let range: LBTimeRange
    let generatedAt: Date
    let totalListens: Int
    let firstListenedAt: Int?
    let lastListenedAt: Int?
    let topArtists: [LBArtist]
    let topRecordings: [LBTrack]
    let dailyActivity: [LBDay]
    let hourlyCounts: [Int]
    let recentListens: [LBListen]
    let topAlbums: [LBAlbum]
    let weekdayHourCounts: [LBWeekdayHour]
    let decadeCounts: [LBDecadeCount]
    let genreCounts: [LBGenreCount]
    let evolutionLabels: [String]
    let evolutionSeries: [LBEvolutionSeries]
    let isTruncated: Bool
    /// Period interval this cache was built for (nil for all_time and for
    /// caches written before these fields existed; both are tolerated).
    let rangeStart: Date?
    let rangeEnd: Date?

    enum CodingKeys: String, CodingKey {
        case username, range, generatedAt, totalListens, firstListenedAt, lastListenedAt
        case topArtists, topRecordings, dailyActivity, hourlyCounts, recentListens
        case topAlbums, weekdayHourCounts, decadeCounts, genreCounts, evolutionLabels, evolutionSeries
        case isTruncated, rangeStart, rangeEnd
    }

    init(username: String,
         range: LBTimeRange,
         generatedAt: Date,
         totalListens: Int,
         firstListenedAt: Int?,
         lastListenedAt: Int?,
         topArtists: [LBArtist],
         topRecordings: [LBTrack],
         dailyActivity: [LBDay],
         hourlyCounts: [Int],
         recentListens: [LBListen],
         topAlbums: [LBAlbum] = [],
         weekdayHourCounts: [LBWeekdayHour] = [],
         decadeCounts: [LBDecadeCount] = [],
         genreCounts: [LBGenreCount] = [],
         evolutionLabels: [String] = [],
         evolutionSeries: [LBEvolutionSeries] = [],
         isTruncated: Bool = false,
         rangeStart: Date? = nil,
         rangeEnd: Date? = nil) {
        self.username = username
        self.range = range
        self.generatedAt = generatedAt
        self.totalListens = totalListens
        self.firstListenedAt = firstListenedAt
        self.lastListenedAt = lastListenedAt
        self.topArtists = topArtists
        self.topRecordings = topRecordings
        self.dailyActivity = dailyActivity
        self.hourlyCounts = hourlyCounts
        self.recentListens = recentListens
        self.topAlbums = topAlbums
        self.weekdayHourCounts = weekdayHourCounts
        self.decadeCounts = decadeCounts
        self.genreCounts = genreCounts
        self.evolutionLabels = evolutionLabels
        self.evolutionSeries = evolutionSeries
        self.isTruncated = isTruncated
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
    }

    /// True when this cache describes an earlier period than the range's
    /// current period (e.g. a "this week" cache viewed next week), so the UI
    /// must not present it as the current period. Old caches without
    /// rangeStart/rangeEnd fall back to the interval at generation time.
    var isFromPreviousPeriod: Bool {
        if range == .all { return false }
        let current = range.interval()
        let storedStart = rangeStart ?? range.interval(now: generatedAt).start
        if let storedStart = storedStart, let currentStart = current.start,
           storedStart != currentStart {
            return true
        }
        // For last_* ranges the interval end is the current period's start;
        // compare it too (this_* ends move with `now`, so they are ignored).
        switch range {
        case .lastWeek, .lastMonth, .lastYear:
            let storedEnd = rangeEnd ?? range.interval(now: generatedAt).end
            if let storedEnd = storedEnd, let currentEnd = current.end,
               storedEnd != currentEnd {
                return true
            }
        default:
            break
        }
        return false
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        username = try c.decode(String.self, forKey: .username)
        range = try c.decode(LBTimeRange.self, forKey: .range)
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        totalListens = try c.decode(Int.self, forKey: .totalListens)
        firstListenedAt = try c.decodeIfPresent(Int.self, forKey: .firstListenedAt)
        lastListenedAt = try c.decodeIfPresent(Int.self, forKey: .lastListenedAt)
        topArtists = try c.decodeIfPresent([LBArtist].self, forKey: .topArtists) ?? []
        topRecordings = try c.decodeIfPresent([LBTrack].self, forKey: .topRecordings) ?? []
        dailyActivity = try c.decodeIfPresent([LBDay].self, forKey: .dailyActivity) ?? []
        hourlyCounts = try c.decodeIfPresent([Int].self, forKey: .hourlyCounts) ?? Array(repeating: 0, count: 24)
        recentListens = try c.decodeIfPresent([LBListen].self, forKey: .recentListens) ?? []
        topAlbums = try c.decodeIfPresent([LBAlbum].self, forKey: .topAlbums) ?? []
        weekdayHourCounts = try c.decodeIfPresent([LBWeekdayHour].self, forKey: .weekdayHourCounts) ?? []
        decadeCounts = try c.decodeIfPresent([LBDecadeCount].self, forKey: .decadeCounts) ?? []
        genreCounts = try c.decodeIfPresent([LBGenreCount].self, forKey: .genreCounts) ?? []
        evolutionLabels = try c.decodeIfPresent([String].self, forKey: .evolutionLabels) ?? []
        evolutionSeries = try c.decodeIfPresent([LBEvolutionSeries].self, forKey: .evolutionSeries) ?? []
        isTruncated = try c.decodeIfPresent(Bool.self, forKey: .isTruncated) ?? false
        rangeStart = try c.decodeIfPresent(Date.self, forKey: .rangeStart)
        rangeEnd = try c.decodeIfPresent(Date.self, forKey: .rangeEnd)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(username, forKey: .username)
        try c.encode(range, forKey: .range)
        try c.encode(generatedAt, forKey: .generatedAt)
        try c.encode(totalListens, forKey: .totalListens)
        try c.encodeIfPresent(firstListenedAt, forKey: .firstListenedAt)
        try c.encodeIfPresent(lastListenedAt, forKey: .lastListenedAt)
        try c.encode(topArtists, forKey: .topArtists)
        try c.encode(topRecordings, forKey: .topRecordings)
        try c.encode(dailyActivity, forKey: .dailyActivity)
        try c.encode(hourlyCounts, forKey: .hourlyCounts)
        try c.encode(recentListens, forKey: .recentListens)
        try c.encode(topAlbums, forKey: .topAlbums)
        try c.encode(weekdayHourCounts, forKey: .weekdayHourCounts)
        try c.encode(decadeCounts, forKey: .decadeCounts)
        try c.encode(genreCounts, forKey: .genreCounts)
        try c.encode(evolutionLabels, forKey: .evolutionLabels)
        try c.encode(evolutionSeries, forKey: .evolutionSeries)
        try c.encode(isTruncated, forKey: .isTruncated)
        try c.encodeIfPresent(rangeStart, forKey: .rangeStart)
        try c.encodeIfPresent(rangeEnd, forKey: .rangeEnd)
    }
}

// MARK: - v1.x cache compatibility

private struct LBLegacyArtist: Codable, Sendable {
    let name: String
    let count: Int
}

private struct LBLegacyTrack: Codable, Sendable {
    let track: String
    let artist: String
    let release: String?
    let count: Int
}

private struct LBLegacyDay: Codable, Sendable {
    let date: Date
    let label: String
    let count: Int
}

private struct LBLegacyListen: Codable, Sendable {
    let uid: String
    let listenedAt: Date
    let artist: String
    let track: String
    let release: String?
}

private struct LBLegacyStatsCache: Codable, Sendable {
    let username: String
    let range: String
    let fetchedAt: Date
    let totalListens: Int
    let topArtists: [LBLegacyArtist]
    let topRecordings: [LBLegacyTrack]
    let dailyActivity: [LBLegacyDay]
    let hourlyCounts: [Int]
    let recentListens: [LBLegacyListen]

    func converted() -> LBStatsCache {
        let art = CodaLocalArtwork.shared
        let artists = topArtists.map {
            LBArtist(name: $0.name, count: $0.count, imageURL: art.localArtistCover($0.name))
        }
        let tracks = topRecordings.map { t -> LBTrack in
            let release = t.release ?? ""
            return LBTrack(track: t.track, artist: t.artist, release: release, count: t.count,
                           coverURL: art.localCover(track: t.track, artist: t.artist, album: release))
        }
        let listens = recentListens.map { l -> LBListen in
            let release = l.release ?? ""
            return LBListen(id: l.uid, listenedAt: Int(l.listenedAt.timeIntervalSince1970),
                            track: l.track, artist: l.artist, release: release, duration: 0,
                            releaseMBID: nil, artistMBID: nil, releaseYear: nil, genres: nil)
        }
        let days = dailyActivity.map { LBDay(day: $0.label, count: $0.count) }
        let first = recentListens.map { Int($0.listenedAt.timeIntervalSince1970) }.min()
        let last = recentListens.map { Int($0.listenedAt.timeIntervalSince1970) }.max()
        let convertedRange = LBTimeRange(rawValue: range) ?? .month
        let interval = convertedRange.interval(now: fetchedAt)
        return LBStatsCache(username: username, range: convertedRange,
                            generatedAt: fetchedAt, totalListens: totalListens,
                            firstListenedAt: first, lastListenedAt: last,
                            topArtists: artists, topRecordings: tracks,
                            dailyActivity: days, hourlyCounts: hourlyCounts, recentListens: listens,
                            rangeStart: interval.start, rangeEnd: interval.end)
    }
}

private enum LBStatsError: LocalizedError {
    case missingToken
    case missingUser
    case badResponse(Int)
    case empty

    var errorDescription: String? {
        switch self {
        case .missingToken: return "尚未配置 ListenBrainz Token，请先到设置页登录。"
        case .missingUser: return "尚未获取到 ListenBrainz 用户名，请先完成 Token 校验。"
        case .badResponse(let code): return "ListenBrainz 接口返回 HTTP \(code)。"
        case .empty: return "没有获取到任何 ListenBrainz 收听记录。"
        }
    }
}

// MARK: - Coda local artwork cache reader

/// Index of Coda's locally cached covers. Scanning the playback history /
/// listening logs can be slow, so the index is built on a background queue
/// into a fresh value and swapped in under a short lock; readers only copy
/// the current snapshot (dictionaries are copy-on-write) and never block
/// behind a scan. Lookups require an artist match: bare track-name or
/// album-name keys were removed because they matched other artists' covers.
private final class CodaLocalArtwork: @unchecked Sendable {
    static let shared = CodaLocalArtwork()

    private struct Index {
        var trackCovers: [LBNamePairKey: String] = [:]
        var albumCovers: [LBNamePairKey: String] = [:]
        var artistCovers: [String: String] = [:]
        var imageDirs: [URL] = []
    }

    private let lock = NSLock()
    private var index = Index()
    private var loaded = false
    private var scanning = false
    private var reloadPending = false
    private let scanQueue = DispatchQueue(label: "CodaListenBrainz.localArtworkScan", qos: .utility)

    private init() {}

    /// Re-scan in the background; returns immediately. If a scan is already
    /// running, one more scan is queued after it so the result is not stale.
    func reload() {
        lock.lock()
        if scanning {
            reloadPending = true
            lock.unlock()
            return
        }
        scanning = true
        lock.unlock()
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            self.self.install(Self.scanIndex())
            self.finishScan()
        }
    }

    /// Scan and install before returning. Call only from a background
    /// thread (stats refresh / legacy-cache conversion); the scan itself is
    /// serialized on scanQueue so it cannot race an async reload.
    func reloadSynchronously() {
        scanQueue.sync {
            self.install(Self.scanIndex())
        }
    }

    private func install(_ newIndex: Index) {
        lock.lock()
        index = newIndex
        loaded = true
        lock.unlock()
    }

    private func finishScan() {
        lock.lock()
        scanning = false
        let again = reloadPending
        reloadPending = false
        lock.unlock()
        if again { reload() }
    }

    /// Current snapshot; kicks off the first scan in the background instead
    /// of blocking the caller (early lookups may miss and fall back to the
    /// network chain, later ones hit the index).
    private func snapshot() -> Index {
        lock.lock()
        let current = index
        let needsLoad = !loaded && !scanning
        lock.unlock()
        if needsLoad { reload() }
        return current
    }

    private static func norm(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    /// Normalized artist keys to try: the full credit first, then each
    /// credited artist split on common separators, so "A" can match an index
    /// entry stored under "A/B" (and vice versa) without ever dropping the
    /// artist requirement entirely.
    private static func artistKeys(for artist: String) -> [String] {
        let full = norm(artist)
        guard !full.isEmpty else { return [] }
        var keys = [full]
        var parts = [artist]
        for separator in ["/", "&", ",", "、", ";"] {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        for part in parts {
            let key = norm(part)
            if !key.isEmpty && !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    private static func scanIndex() -> Index {
        var result = Index()
        let fm = FileManager.default
        let bundleID = Bundle.main.bundleIdentifier ?? "wow.caicai.coda"

        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let candidates = [caches.appendingPathComponent(bundleID).appendingPathComponent("images"),
                              caches.appendingPathComponent("wow.caicai.coda").appendingPathComponent("images")]
            for c in candidates where fm.fileExists(atPath: c.path) && !result.imageDirs.contains(c) {
                result.imageDirs.append(c)
            }
            if let subdirs = try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for d in subdirs {
                    let img = d.appendingPathComponent("images")
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: img.path, isDirectory: &isDir), isDir.boolValue, !result.imageDirs.contains(img) {
                        result.imageDirs.append(img)
                    }
                }
            }
        }

        var supportDirs: [URL] = []
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            for name in [bundleID, "wow.caicai.coda"] {
                let d = support.appendingPathComponent(name)
                if !supportDirs.contains(d) { supportDirs.append(d) }
            }
            if let subdirs = try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for d in subdirs {
                    let history = d.appendingPathComponent("playback-history.json")
                    let log = d.appendingPathComponent("ListeningLog")
                    if fm.fileExists(atPath: history.path) || fm.fileExists(atPath: log.path) {
                        if !supportDirs.contains(d) { supportDirs.append(d) }
                    }
                }
            }
        }

        for dir in supportDirs {
            if let data = try? Data(contentsOf: dir.appendingPathComponent("playback-history.json")),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for entry in arr {
                    if let track = entry["track"] as? [String: Any] { ingest(track, into: &result) }
                }
            }
            let logDir = dir.appendingPathComponent("ListeningLog")
            if let files = try? fm.contentsOfDirectory(at: logDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for file in files where file.pathExtension.lowercased() == "json" {
                    if let data = try? Data(contentsOf: file),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let tracks = obj["tracks"] as? [[String: Any]] {
                        for track in tracks { ingest(track, into: &result) }
                    }
                }
            }
        }
        return result
    }

    private static func ingest(_ track: [String: Any], into index: inout Index) {
        guard let album = track["album"] as? [String: Any] else { return }
        let trackName = (track["name"] as? String) ?? ""
        let albumName = (album["name"] as? String) ?? ""
        let picUrl = (album["picUrl"] as? String) ?? (album["coverURL"] as? String) ?? ""
        guard !picUrl.isEmpty else { return }
        var artists: [String] = []
        if let arr = track["artists"] as? [[String: Any]] {
            artists = arr.compactMap { $0["name"] as? String }
        }
        // Artist is mandatory for track/album keys; also index each credited
        // artist individually so single-artist lookups still match.
        let keys = artistKeys(for: artists.joined(separator: "/"))
        guard !keys.isEmpty else { return }
        if !trackName.isEmpty {
            for key in keys {
                index.trackCovers[LBNamePairKey(first: norm(trackName), second: key)] = picUrl
            }
        }
        if !albumName.isEmpty {
            for key in keys {
                index.albumCovers[LBNamePairKey(first: norm(albumName), second: key)] = picUrl
            }
        }
        for a in artists where !a.isEmpty {
            if index.artistCovers[norm(a)] == nil { index.artistCovers[norm(a)] = picUrl }
        }
        let artistJoined = artists.joined(separator: "/")
        if !artistJoined.isEmpty && index.artistCovers[norm(artistJoined)] == nil {
            index.artistCovers[norm(artistJoined)] = picUrl
        }
    }

    private static func md5(_ s: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func localFile(for picUrl: String, imageDirs: [URL]) -> URL? {
        let fm = FileManager.default
        if picUrl.hasPrefix("file://"), let u = URL(string: picUrl), fm.fileExists(atPath: u.path) {
            return u
        }
        if picUrl.hasPrefix("/") && fm.fileExists(atPath: picUrl) {
            return URL(fileURLWithPath: picUrl)
        }
        // http/https here only derive Coda's on-disk cache filename (MD5 of
        // the URL); nothing is downloaded over http.
        guard let rawURL = URL(string: picUrl), let scheme = rawURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        var candidates: [String] = [rawURL.absoluteString]
        var base = URLComponents(url: rawURL, resolvingAgainstBaseURL: false)
        if base?.scheme == "http" { base?.scheme = "https" }
        if var b = base {
            b.fragment = nil
            b.queryItems = b.queryItems?.filter { $0.name != "param" }
            if b.queryItems?.isEmpty == true { b.queryItems = nil }
            if let bu = b.url { candidates.append(bu.absoluteString) }
            for size in [240, 300, 384, 500, 600] {
                var c = b
                var items = c.percentEncodedQuery?.split(separator: "&").map(String.init).filter {
                    $0.components(separatedBy: "=").first?.removingPercentEncoding != "param"
                } ?? []
                items.append("param=\(size)y\(size)")
                c.percentEncodedQuery = items.joined(separator: "&")
                if let u = c.url { candidates.append(u.absoluteString) }
            }
        }
        for cand in candidates {
            let h = md5(cand)
            for dir in imageDirs {
                let f = dir.appendingPathComponent(h)
                if fm.fileExists(atPath: f.path) { return f }
            }
        }
        return nil
    }

    func localCover(track: String, artist: String, album: String) -> String? {
        let idx = snapshot()
        let keys = Self.artistKeys(for: artist)
        guard !keys.isEmpty else { return nil }
        var pic: String?
        if !album.isEmpty {
            for key in keys {
                pic = idx.albumCovers[LBNamePairKey(first: Self.norm(album), second: key)]
                if pic != nil { break }
            }
        }
        if pic == nil && !track.isEmpty {
            for key in keys {
                pic = idx.trackCovers[LBNamePairKey(first: Self.norm(track), second: key)]
                if pic != nil { break }
            }
        }
        if let p = pic, let file = Self.localFile(for: p, imageDirs: idx.imageDirs) { return file.path }
        return nil
    }

    func localCover(album: String, artist: String) -> String? {
        let idx = snapshot()
        var pic: String?
        for key in Self.artistKeys(for: artist) {
            pic = idx.albumCovers[LBNamePairKey(first: Self.norm(album), second: key)]
            if pic != nil { break }
        }
        if let p = pic, let file = Self.localFile(for: p, imageDirs: idx.imageDirs) { return file.path }
        return nil
    }

    func localArtistCover(_ artist: String) -> String? {
        let idx = snapshot()
        if let p = idx.artistCovers[Self.norm(artist)],
           let file = Self.localFile(for: p, imageDirs: idx.imageDirs) { return file.path }
        return nil
    }
}

// MARK: - Artwork loader

private enum LBArtworkKind: String {
    case artist, album, track
}

/// Target size tier: the 64pt floating ball fetches small covers, data
/// pages keep higher resolution. Cache keys include the tier so a small
/// image never satisfies a large request (or vice versa).
private enum LBArtworkSize: String {
    case small, large
    var caaSuffix: String { self == .small ? "front-250" : "front-500" }
    var iTunesPixels: Int { self == .small ? 300 : 600 }
    var maxPixel: Int { self == .small ? 256 : 512 }
}

private actor LBArtworkLoader {
    static let shared = LBArtworkLoader()

    /// Bounded memory cache: at most ~120 covers / ~32 MB of decoded pixels.
    private let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private var inFlight: [String: Task<(UIImage?, String), Never>] = [:]
    private var negativeCache: [String: Date] = [:]
    private let session: URLSession
    private let directory: URL
    private let negativeTTL: TimeInterval = 600

    /// List pages can request dozens of covers at once; cap concurrent
    /// non-urgent loads so they do not crowd each other (or the floating
    /// ball, whose requests are urgent and bypass the gate).
    private var activeListLoads = 0
    private var listWaiters: [CheckedContinuation<Void, Never>] = []
    private let maxConcurrentListLoads = 4

    /// Persistent metadata-lookup results (normalized artist|release|track
    /// -> MBIDs) so repeat plays skip the lookup request entirely. Stores
    /// no token. Capped and expired like the artwork disk cache.
    private struct MappingEntry: Codable {
        var releaseMBID: String
        var releaseGroupMBID: String?
        var caaReleaseMBID: String?
        var updatedAt: Double
    }
    private var mappingCache: [String: MappingEntry] = [:]
    private let mappingFile: URL
    private let mappingMaxEntries = 2000
    private let mappingTTL: TimeInterval = 180 * 86400

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12.0
        cfg.timeoutIntervalForResource = 20.0
        session = URLSession(configuration: cfg)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let base = caches.appendingPathComponent("CodaListenBrainz")
        directory = base.appendingPathComponent("artwork")
        mappingFile = base.appendingPathComponent("mbid-mapping.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: mappingFile),
           let decoded = try? JSONDecoder().decode([String: MappingEntry].self, from: data) {
            let cutoff = Date().timeIntervalSince1970 - mappingTTL
            var pruned = decoded.filter { $0.value.updatedAt > cutoff }
            if pruned.count > mappingMaxEntries {
                let sorted = pruned.sorted { $0.value.updatedAt > $1.value.updatedAt }
                pruned = Dictionary(uniqueKeysWithValues: Array(sorted.prefix(mappingMaxEntries)))
            }
            mappingCache = pruned
        }
        let dir = directory
        _ = Task.detached(priority: .utility) {
            Self.cleanupDirectory(dir)
        }
    }

    nonisolated private static func cleanupDirectory(_ directory: URL) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return }
        let now = Date()
        var kept: [(URL, Date)] = []
        for file in files {
            let mod = (try? file.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? Date.distantPast
            if now.timeIntervalSince(mod) > 30 * 86400 {
                try? fm.removeItem(at: file)
            } else {
                kept.append((file, mod))
            }
        }
        let maxFiles = 400
        if kept.count > maxFiles {
            let sorted = kept.sorted { $0.1 < $1.1 }
            for item in sorted.prefix(kept.count - maxFiles) {
                try? fm.removeItem(at: item.0)
            }
        }
    }

    // MARK: Concurrency gate (list loads)

    private func acquireListSlot() async {
        if activeListLoads < maxConcurrentListLoads {
            activeListLoads += 1
            return
        }
        await withCheckedContinuation { continuation in
            listWaiters.append(continuation)
        }
        // Slot ownership transferred from the releaser; count unchanged.
    }

    private func releaseListSlot() {
        if listWaiters.isEmpty {
            activeListLoads = max(0, activeListLoads - 1)
        } else {
            listWaiters.removeFirst().resume()
        }
    }

    // MARK: Mapping cache

    private static func normalizedKeyPart(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                  locale: Locale(identifier: "zh_CN"))
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private func mappingKey(artist: String, release: String, recording: String) -> String {
        [artist, release, recording].map(Self.normalizedKeyPart).joined(separator: "|")
    }

    private func saveMappingCache() {
        guard let data = try? JSONEncoder().encode(mappingCache) else { return }
        let file = mappingFile
        _ = Task.detached(priority: .utility) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func storeMapping(key: String, entry: MappingEntry) {
        mappingCache[key] = entry
        let cutoff = Date().timeIntervalSince1970 - mappingTTL
        mappingCache = mappingCache.filter { $0.value.updatedAt > cutoff }
        if mappingCache.count > mappingMaxEntries {
            let sorted = mappingCache.sorted { $0.value.updatedAt > $1.value.updatedAt }
            mappingCache = Dictionary(uniqueKeysWithValues: Array(sorted.prefix(mappingMaxEntries)))
        }
        saveMappingCache()
    }

    private func removeMapping(key: String) {
        if mappingCache.removeValue(forKey: key) != nil {
            saveMappingCache()
        }
    }

    // MARK: Image cache

    private func hashKey(_ s: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func isNegative(_ key: String) -> Bool {
        guard let ts = negativeCache[key] else { return false }
        if Date().timeIntervalSince(ts) > negativeTTL {
            negativeCache.removeValue(forKey: key)
            return false
        }
        return true
    }

    private func markNegative(_ key: String) {
        let now = Date()
        negativeCache[key] = now
        if negativeCache.count > 256 {
            negativeCache = negativeCache.filter { now.timeIntervalSince($0.value) <= negativeTTL }
            if negativeCache.count > 256 { negativeCache.removeAll() }
        }
    }

    private func memorySet(_ image: UIImage, for key: String) {
        let pixels = image.cgImage.map { $0.width * $0.height } ?? Int(image.size.width * image.size.height)
        memory.setObject(image, forKey: key as NSString, cost: max(1, pixels * 4))
    }

    private func diskURL(for key: String) -> URL {
        directory.appendingPathComponent(hashKey(key) + ".img")
    }

    private func cachedImage(for key: String) -> UIImage? {
        if let img = memory.object(forKey: key as NSString) { return img }
        let disk = diskURL(for: key)
        // Downsample on read too: disk entries written by older versions may
        // be full-resolution.
        if let img = lbDownsampledImage(atPath: disk.path) {
            memorySet(img, for: key)
            return img
        }
        return nil
    }

    private func storeImage(_ image: UIImage, for key: String) {
        memorySet(image, for: key)
        if let data = image.jpegData(compressionQuality: 0.9) {
            try? data.write(to: diskURL(for: key), options: .atomic)
        }
    }

    /// Download a response body with a hard byte cap. The declared length
    /// is checked before the body is read; the actual size is checked
    /// after. URLSession buffers the body in chunks internally, which is
    /// far cheaper than appending AsyncBytes one byte at a time. A body
    /// that lies about its length is still rejected by the post-check
    /// (it is only buffered, never decoded or cached).
    private func fetchData(_ request: URLRequest, maxBytes: Int) async -> (Data, HTTPURLResponse)? {
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: request)
        } catch {
            return nil
        }
        guard let http = resp as? HTTPURLResponse else { return nil }
        if http.expectedContentLength > Int64(maxBytes) { return nil }
        if data.count > maxBytes { return nil }
        return (data, http)
    }

    /// Fetch a remote cover: https only, at most 5 MB on the wire, decoded
    /// downsampled to the size tier's pixel cap.
    private func fetchRemoteImage(_ url: URL, size: LBArtworkSize) async -> UIImage? {
        guard url.scheme?.lowercased() == "https" else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15.0
        req.setValue("CodaListenBrainzTweak/\(kLBVersion)", forHTTPHeaderField: "User-Agent")
        guard let (data, http) = await fetchData(req, maxBytes: 5 * 1024 * 1024),
              (200..<300).contains(http.statusCode) else { return nil }
        return lbDownsampledImage(data: data, maxPixel: size.maxPixel)
    }

    /// Cover Art Archive candidate URLs in preference order: the release
    /// with known art (caa_release_mbid) or the matched release, then the
    /// other release id, then the release-group (same album, other
    /// editions often carry the cover the matched edition lacks).
    private func caaCandidateURLs(releaseMBID: String, caaReleaseMBID: String?,
                                  releaseGroupMBID: String?, size: LBArtworkSize) -> [URL] {
        var strings: [String] = []
        func add(_ s: String) {
            if !strings.contains(s) { strings.append(s) }
        }
        let caa = (caaReleaseMBID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let primary = caa.isEmpty ? releaseMBID : caa
        if !primary.isEmpty {
            add("https://coverartarchive.org/release/\(primary)/\(size.caaSuffix)")
        }
        if !releaseMBID.isEmpty && releaseMBID != primary {
            add("https://coverartarchive.org/release/\(releaseMBID)/\(size.caaSuffix)")
        }
        let rg = (releaseGroupMBID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rg.isEmpty {
            add("https://coverartarchive.org/release-group/\(rg)/\(size.caaSuffix)")
        }
        if size == .large {
            // front-500 thumbnails occasionally missing while front-250
            // exists; only reached when the larger candidates failed.
            for s in Array(strings) where s.contains("front-500") {
                add(s.replacingOccurrences(of: "front-500", with: "front-250"))
            }
        }
        return strings.compactMap { URL(string: $0) }
    }

    private func fetchCAA(releaseMBID: String, caaReleaseMBID: String?,
                          releaseGroupMBID: String?, size: LBArtworkSize) async -> UIImage? {
        for url in caaCandidateURLs(releaseMBID: releaseMBID, caaReleaseMBID: caaReleaseMBID,
                                    releaseGroupMBID: releaseGroupMBID, size: size) {
            if Task.isCancelled { return nil }
            if let img = await fetchRemoteImage(url, size: size) { return img }
        }
        return nil
    }

    /// One lane of the online race. Side effects (negative cache, image
    /// store) are left to the caller so a lane cancelled after losing the
    /// race cannot poison caches; the mapping cache is the exception, as a
    /// resolved mapping stays useful even if iTunes won this time.
    private struct LBLaneResult {
        var image: UIImage?
        var negativeWorthy: Bool
        var usedMapping: Bool
    }

    /// Resolve MBIDs (persistent mapping cache first, then ListenBrainz
    /// metadata lookup with release metadata so release_group_mbid /
    /// caa_release_mbid are available), then fetch the Cover Art Archive
    /// image. Caller guarantees artist/recording/token are non-empty and
    /// has already checked image/negative caches.
    private func listenBrainzCover(artist: String, release: String, recording: String,
                                   token: String, size: LBArtworkSize) async -> LBLaneResult {
        let mKey = mappingKey(artist: artist, release: release, recording: recording)
        if let entry = mappingCache[mKey],
           Date().timeIntervalSince1970 - entry.updatedAt <= mappingTTL {
            let img = await fetchCAA(releaseMBID: entry.releaseMBID,
                                     caaReleaseMBID: entry.caaReleaseMBID,
                                     releaseGroupMBID: entry.releaseGroupMBID, size: size)
            return LBLaneResult(image: img, negativeWorthy: img == nil, usedMapping: true)
        }

        var comps = URLComponents(string: "https://api.listenbrainz.org/1/metadata/lookup/")
        var items = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "recording_name", value: recording),
            // Plain lookup returns no release_group_mbid/caa_release_mbid;
            // release metadata adds both (nested under metadata.release).
            URLQueryItem(name: "metadata", value: "true"),
            URLQueryItem(name: "inc", value: "release")
        ]
        if !release.isEmpty {
            items.append(URLQueryItem(name: "release_name", value: release))
        }
        comps?.queryItems = items
        guard let lookupURL = comps?.url else {
            return LBLaneResult(image: nil, negativeWorthy: true, usedMapping: false)
        }
        var req = URLRequest(url: lookupURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 12.0
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("CodaListenBrainzTweak/\(kLBVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("Token \(token)", forHTTPHeaderField: "Authorization")

        guard let (data, http) = await fetchData(req, maxBytes: 1024 * 1024) else {
            return LBLaneResult(image: nil, negativeWorthy: true, usedMapping: false)
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            // Do not cache auth failures; the token may be updated shortly.
            return LBLaneResult(image: nil, negativeWorthy: false, usedMapping: false)
        }
        guard (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mbid = (obj["release_mbid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !mbid.isEmpty else {
            return LBLaneResult(image: nil, negativeWorthy: true, usedMapping: false)
        }
        // release_group_mbid / caa_release_mbid may sit at top level or
        // nested in the release metadata; accept either shape.
        let releaseMeta = ((obj["metadata"] as? [String: Any])?["release"] as? [String: Any])
            ?? (obj["release"] as? [String: Any]) ?? [:]
        func metaString(_ key: String) -> String? {
            let raw = (obj[key] as? String) ?? (releaseMeta[key] as? String)
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty == false) ? trimmed : nil
        }
        let entry = MappingEntry(releaseMBID: mbid,
                                 releaseGroupMBID: metaString("release_group_mbid"),
                                 caaReleaseMBID: metaString("caa_release_mbid"),
                                 updatedAt: Date().timeIntervalSince1970)
        storeMapping(key: mKey, entry: entry)
        let img = await fetchCAA(releaseMBID: entry.releaseMBID,
                                 caaReleaseMBID: entry.caaReleaseMBID,
                                 releaseGroupMBID: entry.releaseGroupMBID, size: size)
        return LBLaneResult(image: img, negativeWorthy: img == nil, usedMapping: false)
    }

    private enum LaneOutcome {
        case listenBrainz(LBLaneResult)
        case iTunes(UIImage?)
    }

    private struct RaceResult {
        var image: UIImage?
        var source: String = ""
        var storeKey: String = ""
        var lbResult: LBLaneResult?
        var iTunesFailed = false
    }

    /// Adjust a Cover Art Archive source URL to the requested size tier
    /// (page coverURLs are built as front-250; large pages upgrade to
    /// front-500, the floating ball downgrades to front-250).
    private func sizeAdjustedSource(_ source: String, size: LBArtworkSize) -> String {
        guard source.contains("coverartarchive.org") else { return source }
        switch size {
        case .large:
            return source.replacingOccurrences(of: "/front-250", with: "/front-500")
        case .small:
            return source.replacingOccurrences(of: "/front-500", with: "/front-250")
        }
    }

    private func readImage(source: String?, fallbackQuery: String?, kind: LBArtworkKind,
                           artist: String, release: String, track: String, token: String,
                           size: LBArtworkSize,
                           bypassNegativeCache: Bool = false) async -> (UIImage?, String) {
        if let source = source, !source.isEmpty {
            let effective = sizeAdjustedSource(source, size: size)
            let srcKey = "src:\(size.rawValue):" + effective
            if bypassNegativeCache || !isNegative(srcKey) {
                if let img = cachedImage(for: srcKey) { return (img, "封面缓存") }
                if effective.hasPrefix("/") || effective.hasPrefix("file://") {
                    let path = effective.hasPrefix("file://") ? (URL(string: effective)?.path ?? effective) : effective
                    if let img = lbDownsampledImage(atPath: path, maxPixel: size.maxPixel) {
                        memorySet(img, for: srcKey)
                        return (img, "本机文件")
                    }
                } else if let url = URL(string: effective), let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" {
                    // Never download covers over plain http: upgrade to
                    // https and let the fallback chain handle failures.
                    var secureURL: URL? = url
                    if scheme == "http" {
                        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                        comps?.scheme = "https"
                        secureURL = comps?.url
                    }
                    if let secureURL = secureURL, let img = await fetchRemoteImage(secureURL, size: size) {
                        storeImage(img, for: srcKey)
                        return (img, "封面 URL")
                    }
                    markNegative(srcKey)
                }
            }
        }

        // Online chain: ListenBrainz/CAA and iTunes race in parallel; the
        // first qualified cover wins and cancels the other lane. Negative
        // cache entries are written only when every lane that ran failed.
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = (fallbackQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedArtist = artist.isEmpty && kind == .artist ? query : artist
        let canLB = !artist.isEmpty && !track.isEmpty && !cleanToken.isEmpty
        let canITunes = !query.isEmpty
            && !expectedArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard canLB || canITunes else { return (nil, "无可用查询") }

        let lbKey = "lb:\(size.rawValue):\(artist.lowercased())|\(release.lowercased())|\(track.lowercased())"
        let qKey = "q:\(size.rawValue):\(kind.rawValue):\(query)"
        if canLB, let img = cachedImage(for: lbKey) { return (img, "封面缓存") }
        if canITunes, let img = cachedImage(for: qKey) { return (img, "封面缓存") }

        let lbEligible = canLB && (bypassNegativeCache || !isNegative(lbKey))
        let iTunesEligible = canITunes && (bypassNegativeCache || !isNegative(qKey))
        guard lbEligible || iTunesEligible else { return (nil, "负缓存") }
        let racing = lbEligible && iTunesEligible

        let race: RaceResult = await withTaskGroup(of: LaneOutcome.self) { group in
            if lbEligible {
                group.addTask {
                    .listenBrainz(await self.listenBrainzCover(artist: artist, release: release,
                                                               recording: track, token: cleanToken,
                                                               size: size))
                }
            }
            if iTunesEligible {
                group.addTask {
                    .iTunes(await self.searchArtwork(query: query, kind: kind,
                                                     expectedArtist: expectedArtist,
                                                     expectedAlbum: release,
                                                     expectedTrack: track, size: size))
                }
            }
            var result = RaceResult()
            for await outcome in group {
                switch outcome {
                case .listenBrainz(let lane):
                    result.lbResult = lane
                    if let img = lane.image, result.image == nil {
                        result.image = img
                        result.source = racing ? "ListenBrainz/Cover Art Archive（竞速胜出）"
                                               : "ListenBrainz/Cover Art Archive"
                        result.storeKey = lbKey
                        group.cancelAll()
                    }
                case .iTunes(let img):
                    if let img = img, result.image == nil {
                        result.image = img
                        result.source = racing ? "iTunes Search（竞速胜出）" : "iTunes Search"
                        result.storeKey = qKey
                        group.cancelAll()
                    } else if img == nil {
                        result.iTunesFailed = true
                    }
                }
            }
            return result
        }

        if let img = race.image {
            storeImage(img, for: race.storeKey)
            return (img, race.source)
        }
        if let lane = race.lbResult, lane.negativeWorthy {
            markNegative(lbKey)
            // A cached mapping that keeps yielding no art may be stale or
            // wrong; a bypassing retry (floating ball) drops it so the
            // next attempt re-runs the lookup instead of failing forever.
            if bypassNegativeCache && lane.usedMapping {
                removeMapping(key: mappingKey(artist: artist, release: release, recording: track))
            }
        }
        if race.iTunesFailed {
            markNegative(qKey)
        }
        return (nil, "在线封面链未命中")
    }

    func load(source: String?, fallbackQuery: String?, kind: LBArtworkKind,
              artist: String = "", release: String = "", track: String = "",
              token: String = "", size: LBArtworkSize = .large,
              urgent: Bool = false) async -> UIImage? {
        await loadWithSource(source: source, fallbackQuery: fallbackQuery, kind: kind,
                             artist: artist, release: release, track: track, token: token,
                             size: size, urgent: urgent).0
    }

    func loadWithSource(source: String?, fallbackQuery: String?, kind: LBArtworkKind,
                        artist: String = "", release: String = "", track: String = "",
                        token: String = "", size: LBArtworkSize = .large,
                        urgent: Bool = false,
                        bypassNegativeCache: Bool = false) async -> (UIImage?, String) {
        let trimmedSource = (source ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedQuery = (fallbackQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRelease = release.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTrack = track.trimmingCharacters(in: .whitespacesAndNewlines)
        let mergeKey: String
        if !trimmedSource.isEmpty {
            mergeKey = "src:\(size.rawValue):" + sizeAdjustedSource(trimmedSource, size: size)
        } else if !cleanArtist.isEmpty && !cleanTrack.isEmpty {
            mergeKey = "lb:\(size.rawValue):\(cleanArtist.lowercased())|\(cleanRelease.lowercased())|\(cleanTrack.lowercased())"
        } else if !trimmedQuery.isEmpty {
            mergeKey = "q:\(size.rawValue):\(kind.rawValue):\(trimmedQuery)"
        } else {
            return (nil, "无可用查询")
        }
        if let task = inFlight[mergeKey] {
            let merged = await task.value
            // A bypassing caller (floating-ball retry) must not be stuck
            // with a merged failure from an earlier non-bypass attempt.
            if merged.0 != nil || !bypassNegativeCache { return merged }
        }
        let task = Task<(UIImage?, String), Never> { [self] in
            if !urgent { await self.acquireListSlot() }
            let result = await self.readImage(source: trimmedSource.isEmpty ? nil : trimmedSource,
                                              fallbackQuery: trimmedQuery.isEmpty ? nil : trimmedQuery,
                                              kind: kind,
                                              artist: cleanArtist, release: cleanRelease, track: cleanTrack,
                                              token: token, size: size,
                                              bypassNegativeCache: bypassNegativeCache)
            if !urgent { await self.releaseListSlot() }
            return result
        }
        inFlight[mergeKey] = task
        let result = await task.value
        inFlight[mergeKey] = nil
        return result
    }

    /// Loose artist comparison for validating iTunes results: normalized
    /// equality, or containment for names long enough to be distinctive.
    /// Credited-artist lists are split so "A" matches "A & B".
    private func artistMatches(_ candidate: String, expected: String) -> Bool {
        func norm(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                          locale: Locale(identifier: "zh_CN"))
                .filter { $0.isLetter || $0.isNumber }
                .lowercased()
        }
        func parts(_ value: String) -> [String] {
            var pieces = [value]
            for separator in ["/", "&", ",", "、", ";"] {
                pieces = pieces.flatMap { $0.components(separatedBy: separator) }
            }
            return pieces.map(norm).filter { !$0.isEmpty }
        }
        let expectedParts = parts(expected)
        guard !expectedParts.isEmpty else { return false }
        for candidatePart in parts(candidate) {
            for expectedPart in expectedParts {
                if candidatePart == expectedPart { return true }
                let shorter = min(candidatePart.count, expectedPart.count)
                if shorter >= 3,
                   candidatePart.contains(expectedPart) || expectedPart.contains(candidatePart) {
                    return true
                }
            }
        }
        return false
    }

    /// Title normalization for album/track validation: fold case/width,
    /// drop bracketed segments and feat. credits, drop version suffixes
    /// ("- Single", "- Deluxe Edition", trailing "Remastered"...) so
    /// edition differences do not reject the right cover.
    private static func normalizedTitle(_ s: String) -> String {
        var t = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                          locale: Locale(identifier: "zh_CN")).lowercased()
        for pair in [("(", ")"), ("[", "]"), ("【", "】"), ("（", "）")] {
            while let open = t.range(of: pair.0),
                  let close = t.range(of: pair.1, range: open.lowerBound..<t.endIndex) {
                t.removeSubrange(open.lowerBound..<close.upperBound)
            }
        }
        for marker in [" feat.", " feat ", " featuring ", " ft.", " ft "] {
            if let r = t.range(of: marker) {
                t = String(t[..<r.lowerBound])
            }
        }
        if let r = t.range(of: " - ") {
            let suffix = String(t[r.upperBound...])
            let keywords = ["single", "ep", "deluxe", "remaster", "explicit", "clean",
                            "bonus", "edition", "version", "live", "acoustic",
                            "instrumental", "remix", "sped", "slowed", "anniversary",
                            "expanded", "mono", "stereo", "radio edit"]
            if keywords.contains(where: { suffix.contains($0) }) {
                t = String(t[..<r.lowerBound])
            }
        }
        var tokens = t.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let tailWords: Set<String> = ["deluxe", "remastered", "remaster", "explicit", "clean",
                                      "bonus", "edition", "version", "anniversary",
                                      "expanded", "single", "ep"]
        while tokens.count > 1, let last = tokens.last, tailWords.contains(last) {
            tokens.removeLast()
        }
        return tokens.joined()
    }

    /// Loose title similarity: exact after normalization, containment with
    /// a length-ratio guard (so "Love" does not match "Love Story"), or
    /// character-bigram Dice for longer titles with small edits.
    private func titlesSimilar(_ a: String, _ b: String) -> Bool {
        let x = Self.normalizedTitle(a)
        let y = Self.normalizedTitle(b)
        if x.isEmpty || y.isEmpty { return false }
        if x == y { return true }
        let shorter = min(x.count, y.count)
        let longer = max(x.count, y.count)
        if x.contains(y) || y.contains(x) {
            return shorter >= 4 || Double(shorter) / Double(longer) >= 0.6
        }
        guard longer >= 5 else { return false }
        func bigrams(_ s: String) -> Set<String> {
            let chars = Array(s)
            guard chars.count >= 2 else { return [s] }
            return Set((0..<(chars.count - 1)).map { String(chars[$0...($0 + 1)]) })
        }
        let bx = bigrams(x)
        let by = bigrams(y)
        let dice = 2.0 * Double(bx.intersection(by).count) / Double(bx.count + by.count)
        return dice >= 0.62
    }

    private func searchArtwork(query: String, kind: LBArtworkKind, expectedArtist: String,
                               expectedAlbum: String, expectedTrack: String,
                               size: LBArtworkSize) async -> UIImage? {
        // Without a known artist the result cannot be validated, and an
        // unvalidated first hit is too often another artist's cover.
        guard !expectedArtist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var comps = URLComponents(string: "https://itunes.apple.com/search")
        let entity = (kind == .track) ? "song" : "album"
        comps?.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "8")
        ]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12.0
        guard let (data, http) = await fetchData(req, maxBytes: 1024 * 1024),
              (200..<300).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { return nil }
        // Artist must match; when album (or track) info is known it must
        // also be similar, so the same artist's other album does not win.
        // Exact title matches outrank loose ones.
        var best: (score: Int, art: String)?
        for r in results {
            guard let resultArtist = r["artistName"] as? String,
                  artistMatches(resultArtist, expected: expectedArtist),
                  let s = r["artworkUrl100"] as? String, !s.isEmpty else { continue }
            var score = 1
            let collection = (r["collectionName"] as? String) ?? ""
            let trackName = (r["trackName"] as? String) ?? ""
            if !expectedAlbum.isEmpty && !collection.isEmpty {
                if Self.normalizedTitle(collection) == Self.normalizedTitle(expectedAlbum) {
                    score = 3
                } else if titlesSimilar(collection, expectedAlbum) {
                    score = 2
                } else {
                    continue
                }
            } else if kind == .track && !expectedTrack.isEmpty && !trackName.isEmpty {
                if Self.normalizedTitle(trackName) == Self.normalizedTitle(expectedTrack) {
                    score = 3
                } else if titlesSimilar(trackName, expectedTrack) {
                    score = 2
                } else {
                    continue
                }
            }
            if best == nil || score > (best?.score ?? 0) {
                best = (score, s)
                if score == 3 { break }
            }
        }
        guard var artURLString = best?.art else { return nil }
        let pixels = size.iTunesPixels
        if artURLString.contains("100x100bb") {
            artURLString = artURLString.replacingOccurrences(of: "100x100bb", with: "\(pixels)x\(pixels)bb")
        } else if artURLString.contains("100x100") {
            artURLString = artURLString.replacingOccurrences(of: "100x100", with: "\(pixels)x\(pixels)")
        }
        guard let artURL = URL(string: artURLString) else { return nil }
        // fetchRemoteImage enforces https, the 5 MB cap and downsampling.
        return await fetchRemoteImage(artURL, size: size)
    }
}

// MARK: - Stats store

@MainActor
private final class CodaLBStatsStore: ObservableObject {
    @Published var cache: LBStatsCache?
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var refreshedAt: Date?
    @Published var range: LBTimeRange

    private static let rangeDefaultsKey = "CodaLBStatsRange"

    init() {
        if let raw = UserDefaults.standard.string(forKey: Self.rangeDefaultsKey),
           let r = LBTimeRange(rawValue: raw) {
            range = r
        } else {
            range = .month
        }
        loadCache()
    }

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("CodaListenBrainz")
    }

    private func cacheURL(for range: LBTimeRange) -> URL {
        cacheURL(username: LBManager.userName, range: range)
    }

    /// Cache file for a specific account, independent of who is signed in
    /// now (a refresh finishing after an account switch must not write into
    /// the new account's files).
    private func cacheURL(username: String, range: LBTimeRange) -> URL {
        let rawName = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = rawName.isEmpty ? "anonymous" : rawName.replacingOccurrences(of: "/", with: "_")
        return cacheDirectory.appendingPathComponent("stats-v2-\(safe)-\(range.rawValue).json")
    }

    var hasToken: Bool {
        !LBManager.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasUser: Bool {
        !LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var cacheMatchesCurrentUser: Bool {
        guard let c = cache else { return false }
        let name = LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || c.username == name
    }

    func selectRange(_ newRange: LBTimeRange) {
        range = newRange
        UserDefaults.standard.set(newRange.rawValue, forKey: Self.rangeDefaultsKey)
        loadCache()
    }

    /// Bumped on every loadCache so a slow legacy conversion cannot
    /// overwrite a newer range/account selection.
    private var cacheLoadGeneration = 0

    func loadCache() {
        errorMessage = nil
        cacheLoadGeneration += 1
        let generation = cacheLoadGeneration
        let requestedRange = range
        let requestedUser = LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = cacheURL(for: requestedRange)
        if let data = try? Data(contentsOf: url) {
            if let decoded = try? JSONDecoder().decode(LBStatsCache.self, from: data) {
                cache = decoded
                refreshedAt = decoded.generatedAt
                return
            }
            if let legacy = try? JSONDecoder().decode(LBLegacyStatsCache.self, from: data) {
                // Converting a v1 cache scans Coda's local artwork index;
                // do it off the main thread and publish back on it.
                cache = nil
                refreshedAt = nil
                Task.detached(priority: .userInitiated) { [weak self] in
                    CodaLocalArtwork.shared.reloadSynchronously()
                    let converted = legacy.converted()
                    await MainActor.run {
                        guard let self = self,
                              self.cacheLoadGeneration == generation,
                              self.range == requestedRange,
                              LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines) == requestedUser
                        else { return }
                        self.cache = converted
                        self.refreshedAt = converted.generatedAt
                    }
                }
                return
            }
        }
        cache = nil
        refreshedAt = nil
    }

    private func writeCache(_ value: LBStatsCache) {
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            try data.write(to: cacheURL(username: value.username, range: value.range), options: .atomic)
        } catch {
            errorMessage = "写入本地缓存失败：\(error.localizedDescription)"
        }
    }

    func refresh() async {
        if isLoading { return }
        guard hasToken else {
            errorMessage = LBStatsError.missingToken.localizedDescription
            return
        }
        guard hasUser else {
            errorMessage = LBStatsError.missingUser.localizedDescription
            return
        }
        // Pin the account this refresh belongs to. If the token is saved or
        // cleared (accountGeneration changes) or the user name changes while
        // fetching, the result is discarded: no cache write, no UI update.
        let user = LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = LBManager.token.trimmingCharacters(in: .whitespacesAndNewlines)
        let startGeneration = LBManager.accountGeneration
        func accountUnchanged() -> Bool {
            LBManager.accountGeneration == startGeneration &&
                LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines) == user
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let (builtList, emptyResult) = try await Task.detached(priority: .userInitiated) {
                let result = try await Self.fetchAllListens(user: user, token: token)
                CodaLocalArtwork.shared.reloadSynchronously()
                let now = Date()
                var list: [LBStatsCache] = []
                for r in LBTimeRange.allCases {
                    list.append(Self.buildCache(username: user, range: r, listens: result.listens,
                                                now: now, isTruncated: result.truncated))
                }
                return (list, result.listens.isEmpty)
            }.value
            guard accountUnchanged() else { return }
            var built: [LBTimeRange: LBStatsCache] = [:]
            for value in builtList { built[value.range] = value }
            for (_, value) in built {
                self.writeCache(value)
            }
            self.cache = built[self.range]
            self.refreshedAt = self.cache?.generatedAt
            if emptyResult {
                self.errorMessage = "没有获取到 ListenBrainz 收听记录，请确认账号是否已有 scrobble。"
            } else if built[self.range]?.isTruncated == true {
                self.errorMessage = "收听记录超过 10 万条，本次仅统计最近 10 万条。"
            }
        } catch {
            guard accountUnchanged() else { return }
            self.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    nonisolated private static func requestHeaders(token: String) -> [String: String] {
        var headers = [
            "Accept": "application/json",
            "User-Agent": "CodaListenBrainzTweak/\(kLBVersion)"
        ]
        if !token.isEmpty {
            headers["Authorization"] = "Token \(token)"
        }
        return headers
    }

    nonisolated private static func fetchAllListens(user: String, token: String) async throws -> (listens: [LBListen], truncated: Bool) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20.0
        cfg.timeoutIntervalForResource = 35.0
        let session = URLSession(configuration: cfg)
        let authHeaders = requestHeaders(token: token)
        let anonymousHeaders = requestHeaders(token: "")
        let encodedUser = user.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? user
        var all: [LBListen] = []
        // Multiplicity of each dedup key accepted so far. Pages overlap at
        // the boundary second (max_ts = oldest + 1; max_ts is exclusive,
        // matching the Listens page), so a key seen
        // k times before is skipped for its first k occurrences in the next
        // page and accepted beyond that: same-second listens that were cut
        // off by the previous page limit are recovered, identical repeats
        // within one page are all kept, and overlap copies are dropped.
        var acceptedCounts: [LBListenDedupKey: Int] = [:]
        var previousPageKeys: [LBListenDedupKey] = []
        var maxTs: Int?
        let maxPages = 100
        var truncated = false

        for page in 0..<maxPages {
            var comps = URLComponents(string: "https://api.listenbrainz.org/1/user/\(encodedUser)/listens")
            var items = [URLQueryItem(name: "count", value: "1000")]
            if let maxTs = maxTs { items.append(URLQueryItem(name: "max_ts", value: String(maxTs))) }
            comps?.queryItems = items
            guard let url = comps?.url else { throw LBStatsError.badResponse(0) }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.allHTTPHeaderFields = token.isEmpty ? anonymousHeaders : authHeaders

            var data: Data
            var http: HTTPURLResponse
            do {
                (data, http) = try await fetchPage(session: session, request: req)
                if !token.isEmpty && (http.statusCode == 401 || http.statusCode == 403) {
                    var anon = req
                    anon.allHTTPHeaderFields = anonymousHeaders
                    (data, http) = try await fetchPage(session: session, request: anon)
                }
            } catch {
                throw error
            }
            guard (200..<300).contains(http.statusCode) else { throw LBStatsError.badResponse(http.statusCode) }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LBStatsError.badResponse(http.statusCode)
            }
            let payload = root["payload"] as? [String: Any] ?? [:]
            let rawListens = payload["listens"] as? [[String: Any]] ?? []
            if rawListens.isEmpty { break }

            // Parse the page first so an identical repeat page (no progress
            // possible) can be detected before anything is accepted twice.
            var pageEntries: [(key: LBListenDedupKey, listen: LBListen)] = []
            var oldestTs: Int?
            for raw in rawListens {
                let rawTimestamp = lbDouble(raw["listened_at"])
                guard rawTimestamp > 0, rawTimestamp < 4_102_444_800 else { continue } // before 2100
                let listenedAt = Int(rawTimestamp)
                if let prevOldest = oldestTs {
                    if listenedAt < prevOldest { oldestTs = listenedAt }
                } else {
                    oldestTs = listenedAt
                }
                let meta = raw["track_metadata"] as? [String: Any] ?? [:]
                let info = meta["additional_info"] as? [String: Any] ?? [:]
                let trackName = (meta["track_name"] as? String) ?? ""
                let artistName = (meta["artist_name"] as? String) ?? ""
                guard !trackName.isEmpty || !artistName.isEmpty else { continue }
                let release = (meta["release_name"] as? String) ?? ""
                let releaseMBID = (meta["release_mbid"] as? String) ?? (info["release_mbid"] as? String)
                let artistMBID: String? = {
                    if let arr = meta["artist_mbids"] as? [Any], let first = arr.first {
                        return (first as? String) ?? String(describing: first)
                    }
                    if let arr = info["artist_mbids"] as? [Any], let first = arr.first {
                        return (first as? String) ?? String(describing: first)
                    }
                    return (meta["artist_mbid"] as? String) ?? (info["artist_mbid"] as? String)
                }()
                let releaseYear: Int? = {
                    if let v = info["release_year"] { let n = lbIntClampedSwift(v, lower: 0, upper: 9999); if n > 0 { return n } }
                    if let v = meta["release_year"] { let n = lbIntClampedSwift(v, lower: 0, upper: 9999); if n > 0 { return n } }
                    return nil
                }()
                var genres: [String] = []
                if let g = info["genres"] as? [Any] {
                    for x in g { if let s = x as? String, !s.isEmpty { genres.append(s) } }
                }
                if genres.isEmpty, let g = meta["genres"] as? [Any] {
                    for x in g { if let s = x as? String, !s.isEmpty { genres.append(s) } }
                }
                if genres.isEmpty, let tags = info["tags"] as? [Any] {
                    for x in tags {
                        if let s = x as? String, !s.isEmpty { genres.append(s) }
                        else if let d = x as? [String: Any], let s = d["tag"] as? String, !s.isEmpty { genres.append(s) }
                    }
                }
                let duration = lbDouble(info["duration"])
                let recordingMSID = (meta["recording_msid"] as? String)
                    ?? (info["recording_msid"] as? String) ?? ""
                let trackMBID = (meta["track_mbid"] as? String)
                    ?? (info["track_mbid"] as? String)
                    ?? (meta["recording_mbid"] as? String)
                    ?? (info["recording_mbid"] as? String) ?? ""
                let key = LBListenDedupKey(listenedAt: listenedAt, track: trackName,
                                           artist: artistName, release: release,
                                           recordingMSID: recordingMSID, trackMBID: trackMBID,
                                           releaseMBID: releaseMBID ?? "",
                                           durationMillis: Int((min(max(duration.isFinite ? duration : 0, 0), 86400) * 1000).rounded()))
                // Length-prefixed so names containing "|" cannot collide;
                // release and recording identity are included so two
                // same-second listens of the same track/artist from
                // different releases do not share a ForEach identity.
                // The occurrence suffix is filled in when accepted.
                let baseID = "\(listenedAt)|\(trackName.count):\(trackName)|\(artistName.count):\(artistName)|\(release.count):\(release)|\(recordingMSID)|\(trackMBID)"
                pageEntries.append((key: key, listen: LBListen(
                    id: baseID, listenedAt: listenedAt, track: trackName,
                    artist: artistName, release: release, duration: duration,
                    releaseMBID: releaseMBID, artistMBID: artistMBID,
                    releaseYear: releaseYear, genres: genres.isEmpty ? nil : genres)))
            }

            let pageKeys = pageEntries.map { $0.key }
            if !pageKeys.isEmpty && pageKeys == previousPageKeys {
                // Same page again: max_ts cannot advance past this second.
                if rawListens.count >= 1000 { truncated = true }
                break
            }
            previousPageKeys = pageKeys

            var pageCounts: [LBListenDedupKey: Int] = [:]
            var priorCounts: [LBListenDedupKey: Int] = [:]
            for entry in pageEntries {
                pageCounts[entry.key, default: 0] += 1
                if priorCounts[entry.key] == nil {
                    priorCounts[entry.key] = acceptedCounts[entry.key] ?? 0
                }
                // First `prior` occurrences are the overlap with earlier
                // pages; anything beyond is a genuinely additional listen.
                guard pageCounts[entry.key]! > priorCounts[entry.key]! else { continue }
                let occurrence = acceptedCounts[entry.key, default: 0]
                acceptedCounts[entry.key] = occurrence + 1
                let listen = entry.listen
                all.append(LBListen(id: "\(entry.listen.id)#\(occurrence)",
                                  listenedAt: listen.listenedAt, track: listen.track,
                                  artist: listen.artist, release: listen.release,
                                  duration: listen.duration, releaseMBID: listen.releaseMBID,
                                  artistMBID: listen.artistMBID, releaseYear: listen.releaseYear,
                                  genres: listen.genres, coverURL: listen.coverURL))
            }

            if rawListens.count < 1000 { break }
            guard let oldest = oldestTs, oldest > 0 else { break }
            if let prev = maxTs, oldest + 1 >= prev {
                // A full page within a single second: cannot page further.
                truncated = true
                break
            }
            // max_ts is exclusive (< max_ts), so oldest + 1 re-includes
            // the boundary second: listens sharing it that fell beyond
            // the page limit are recovered and the overlap copies are
            // dropped by the multiplicity reconciliation above. (Using
            // oldest here silently skipped the rest of that second.)
            maxTs = oldest + 1
            if page == maxPages - 1 { truncated = true }
        }
        return (all, truncated)
    }

    nonisolated private static func fetchPage(session: URLSession, request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                let (data, resp) = try await session.data(for: request)
                guard let http = resp as? HTTPURLResponse else { throw LBStatsError.badResponse(0) }
                if http.statusCode == 429 || (500..<600).contains(http.statusCode) {
                    if attempt < 2 {
                        try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                        continue
                    }
                }
                return (data, http)
            } catch let error as LBStatsError {
                throw error
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                    continue
                }
            }
        }
        throw lastError ?? LBStatsError.badResponse(0)
    }

    // MARK: Build cache

    /// Count descending, then (title, artist) ascending for stable ties.
    nonisolated private static func pairCountOrder(_ a: (key: LBNamePairKey, value: Int),
                                                   _ b: (key: LBNamePairKey, value: Int)) -> Bool {
        if a.value != b.value { return a.value > b.value }
        if a.key.first != b.key.first { return a.key.first < b.key.first }
        return a.key.second < b.key.second
    }

    nonisolated private static func buildCache(username: String, range: LBTimeRange, listens: [LBListen], now: Date,
                                   isTruncated: Bool) -> LBStatsCache {
        let filtered = listens.filter { range.contains($0.listenedAt, now: now) }
        let cal = Calendar.current

        var artistCounts: [String: Int] = [:]
        // Struct keys: a "title|artist" string key merges distinct pairs
        // when a title or artist itself contains "|".
        var albumCounts: [LBNamePairKey: Int] = [:]
        var albumMBID: [LBNamePairKey: String] = [:]
        var albumSampleTrack: [LBNamePairKey: String] = [:]
        var trackCounts: [LBNamePairKey: Int] = [:]
        var trackRelease: [LBNamePairKey: String] = [:]
        var trackMBID: [LBNamePairKey: String] = [:]
        var hourly = Array(repeating: 0, count: 24)
        var hourMap: [Int: Int] = [:]
        var decadeCounts: [Int: Int] = [:]
        var genreCounts: [String: Int] = [:]
        let localArt = CodaLocalArtwork.shared

        for l in filtered {
            if !l.artist.isEmpty { artistCounts[l.artist, default: 0] += 1 }
            if !l.release.isEmpty {
                let aKey = LBNamePairKey(first: l.release, second: l.artist)
                albumCounts[aKey, default: 0] += 1
                if albumMBID[aKey] == nil, let m = l.releaseMBID, !m.isEmpty { albumMBID[aKey] = m }
                if (albumSampleTrack[aKey]?.isEmpty ?? true) && !l.track.isEmpty {
                    albumSampleTrack[aKey] = l.track
                }
            }
            if !l.track.isEmpty {
                let tKey = LBNamePairKey(first: l.track, second: l.artist)
                trackCounts[tKey, default: 0] += 1
                if trackRelease[tKey] == nil || (trackRelease[tKey]?.isEmpty ?? true) { trackRelease[tKey] = l.release }
                if trackMBID[tKey] == nil, let m = l.releaseMBID, !m.isEmpty { trackMBID[tKey] = m }
            }
            let date = Date(timeIntervalSince1970: TimeInterval(l.listenedAt))
            let hour = cal.component(.hour, from: date)
            if hour >= 0 && hour < 24 { hourly[hour] += 1 }
            let wd = cal.component(.weekday, from: date)
            let mondayIndex = (wd + 5) % 7
            hourMap[mondayIndex * 24 + hour, default: 0] += 1
            if let y = l.releaseYear, y >= 1900 {
                let d = (y / 10) * 10
                decadeCounts[d, default: 0] += 1
            }
            if let gs = l.genres {
                for g in gs { if !g.isEmpty { genreCounts[g, default: 0] += 1 } }
            }
        }

        let topArtistNames = artistCounts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(10).map { $0.key }
        let topArtists: [LBArtist] = topArtistNames.map { name in
            let count = artistCounts[name] ?? 0
            return LBArtist(name: name, count: count, imageURL: localArt.localArtistCover(name))
        }

        let topAlbums: [LBAlbum] = albumCounts.sorted { Self.pairCountOrder($0, $1) }
            .prefix(10).map { key, count in
                let release = key.first
                let artist = key.second
                var cover = localArt.localCover(album: release, artist: artist)
                if cover == nil, let m = albumMBID[key] {
                    cover = "https://coverartarchive.org/release/\(m)/front-250"
                }
                return LBAlbum(release: release, artist: artist, count: count, coverURL: cover,
                               sampleTrack: albumSampleTrack[key])
            }

        let topTracks: [LBTrack] = trackCounts.sorted { Self.pairCountOrder($0, $1) }
            .prefix(10).map { key, count in
                let track = key.first
                let artist = key.second
                let release = trackRelease[key] ?? ""
                var cover = localArt.localCover(track: track, artist: artist, album: release)
                if cover == nil, let m = trackMBID[key] {
                    cover = "https://coverartarchive.org/release/\(m)/front-250"
                }
                return LBTrack(track: track, artist: artist, release: release, count: count, coverURL: cover)
            }

        // Chart buckets
        let unit = range.chartUnit(now: now)
        let (start, end) = range.interval(now: now)
        var bucketDates: [Date] = []
        if unit == .day {
            let s = cal.startOfDay(for: start ?? now)
            let cutoff = end ?? now
            var d = s
            var guardCount = 0
            while d < cutoff && guardCount < 800 {
                bucketDates.append(d)
                guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
                d = next
                guardCount += 1
            }
            if bucketDates.isEmpty { bucketDates = [s] }
        } else if unit == .month {
            let s = cal.date(from: cal.dateComponents([.year, .month], from: start ?? now))!
            var d = s
            var guardCount = 0
            while d < (end ?? now) && guardCount < 200 {
                bucketDates.append(d)
                guard let next = cal.date(byAdding: .month, value: 1, to: d) else { break }
                d = next
                guardCount += 1
            }
            if bucketDates.isEmpty { bucketDates = [s] }
        } else {
            let years = filtered.compactMap { l -> Int? in
                let y = cal.component(.year, from: Date(timeIntervalSince1970: TimeInterval(l.listenedAt)))
                return y > 0 ? y : nil
            }
            let thisYear = cal.component(.year, from: now)
            let minYear = min(years.min() ?? thisYear, thisYear)
            let maxYear = thisYear
            var y = minYear
            while y <= maxYear {
                if let d = cal.date(from: DateComponents(year: y, month: 1, day: 1)) { bucketDates.append(d) }
                y += 1
            }
            if bucketDates.isEmpty, let d = cal.date(from: DateComponents(year: thisYear, month: 1, day: 1)) {
                bucketDates.append(d)
            }
        }

        let bucketDF = DateFormatter()
        bucketDF.locale = Locale(identifier: "zh_CN")
        switch unit {
        case .day: bucketDF.dateFormat = "M/d"
        case .month: bucketDF.dateFormat = "M月"
        case .year: bucketDF.dateFormat = "yyyy"
        }
        let labels = bucketDates.map { bucketDF.string(from: $0) }
        var bucketIndex: [String: Int] = [:]
        for (i, d) in bucketDates.enumerated() {
            let key: String
            switch unit {
            case .day: key = "d" + String(cal.component(.year, from: d)) + "-" + String(cal.component(.month, from: d)) + "-" + String(cal.component(.day, from: d))
            case .month: key = "m" + String(cal.component(.year, from: d)) + "-" + String(cal.component(.month, from: d))
            case .year: key = "y" + String(cal.component(.year, from: d))
            }
            bucketIndex[key] = i
        }
        func bucketKey(_ date: Date) -> String {
            switch unit {
            case .day: return "d" + String(cal.component(.year, from: date)) + "-" + String(cal.component(.month, from: date)) + "-" + String(cal.component(.day, from: date))
            case .month: return "m" + String(cal.component(.year, from: date)) + "-" + String(cal.component(.month, from: date))
            case .year: return "y" + String(cal.component(.year, from: date))
            }
        }
        var bucketCounts = Array(repeating: 0, count: bucketDates.count)
        for l in filtered {
            let date = Date(timeIntervalSince1970: TimeInterval(l.listenedAt))
            if let idx = bucketIndex[bucketKey(date)], idx < bucketCounts.count {
                bucketCounts[idx] += 1
            }
        }
        let daily = zip(labels, bucketCounts).map { LBDay(day: $0.0, count: $0.1) }

        // Weekday/hour grid
        var weekdayHour: [LBWeekdayHour] = []
        for w in 0..<7 {
            for h in 0..<24 {
                let c = hourMap[w * 24 + h] ?? 0
                if c > 0 { weekdayHour.append(LBWeekdayHour(weekday: w, hour: h, count: c)) }
            }
        }

        let decades = decadeCounts.sorted { $0.key < $1.key }.map { LBDecadeCount(decade: "\($0.key)s", count: $0.value) }
        let genres = genreCounts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(8).map { LBGenreCount(genre: $0.key, count: $0.value) }

        // Artist evolution for top 5 artists
        let evoArtists = Array(topArtistNames.prefix(5))
        var evoValues: [String: [Int]] = [:]
        for a in evoArtists { evoValues[a] = Array(repeating: 0, count: bucketDates.count) }
        for l in filtered where evoValues[l.artist] != nil {
            let date = Date(timeIntervalSince1970: TimeInterval(l.listenedAt))
            if let idx = bucketIndex[bucketKey(date)], var arr = evoValues[l.artist], idx < arr.count {
                arr[idx] += 1
                evoValues[l.artist] = arr
            }
        }
        let evoSeries = evoArtists.map { LBEvolutionSeries(name: $0, values: evoValues[$0] ?? []) }

        let recent: [LBListen] = filtered.sorted { $0.listenedAt > $1.listenedAt }.prefix(12).map { l in
            var copy = l
            if copy.coverURL == nil || copy.coverURL?.isEmpty == true {
                var cover = localArt.localCover(track: l.track, artist: l.artist, album: l.release)
                if cover == nil, let m = l.releaseMBID, !m.isEmpty {
                    cover = "https://coverartarchive.org/release/\(m)/front-250"
                }
                copy.coverURL = cover
            }
            return copy
        }
        let firstTs = filtered.map(\.listenedAt).min()
        let lastTs = filtered.map(\.listenedAt).max()

        return LBStatsCache(username: username, range: range, generatedAt: now,
                            totalListens: filtered.count, firstListenedAt: firstTs, lastListenedAt: lastTs,
                            topArtists: topArtists, topRecordings: topTracks, dailyActivity: daily,
                            hourlyCounts: hourly, recentListens: recent,
                            topAlbums: topAlbums, weekdayHourCounts: weekdayHour,
                            decadeCounts: decades, genreCounts: genres,
                            evolutionLabels: labels, evolutionSeries: evoSeries,
                            isTruncated: isTruncated,
                            rangeStart: start, rangeEnd: end)
    }
}

// MARK: - Stats theme & shared components

private enum LBV2Theme {
    static let page = lbDynamicColor(light: 0xF3F4F7, dark: 0x0D0F13)
    static let card = lbDynamicColor(light: 0xFFFFFF, dark: 0x17191E)
    static let cardSoft = lbDynamicColor(light: 0xF7F8FA, dark: 0x1E2127)
    static let border = lbDynamicColor(light: 0xE3E5EA, dark: 0x2B2E36)
    static let primary = lbDynamicColor(light: 0x16181D, dark: 0xF2F3F5)
    static let secondary = lbDynamicColor(light: 0x6D717B, dark: 0x9A9FA9)
    static let grid = lbDynamicColor(light: 0xE6E8ED, dark: 0x2A2D34)
    // Chart/data colors brighten in dark mode so bars, areas and donut
    // slices stay distinguishable on the dark card.
    static let accent = lbDynamicColor(light: 0x7A5CE6, dark: 0x9C7BFF)
    /// Deeper accent behind white text (selected range pill, update
    /// button): the brightened dark accent would fail white-text contrast.
    static let accentFill = lbDynamicColor(light: 0x6A4BD8, dark: 0x6A4BD8)
    static let orange = lbDynamicColor(light: 0xF58240, dark: 0xFF9A57)
    static let yellow = lbDynamicColor(light: 0xF9C24D, dark: 0xFFD166)
    static let teal = lbDynamicColor(light: 0x26AEA0, dark: 0x3FD0C0)
    static let pink = lbDynamicColor(light: 0xEB578A, dark: 0xFF7DAD)
    static let palette: [Color] = [orange, accent, teal, pink, yellow,
                                   lbDynamicColor(light: 0x598CF2, dark: 0x7BA4FF),
                                   lbDynamicColor(light: 0xA673D9, dark: 0xBE93F5)]
    /// Soft orange banner fill; stronger in dark mode where 0.12 alpha
    /// nearly disappears against the dark page.
    static let warningBanner = lbDynamicColor(light: 0xF58240, dark: 0xF58240,
                                              lightAlpha: 0.12, darkAlpha: 0.22)
}


private struct LBCardBox<Content: View>: View {
    let title: String
    let subtitle: String?
    let content: Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(LBV2Theme.primary)
                    .frame(maxWidth: .infinity)
                if let subtitle = subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(LBV2Theme.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            content
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LBV2Theme.card)
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LBV2Theme.border, lineWidth: 0.7))
        )
    }
}

private struct LBTruncatedBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12))
                .foregroundColor(.orange)
            Text("收听记录超过 10 万条，本次统计仅基于最近 10 万条记录。")
                .font(.system(size: 11))
                .foregroundColor(LBV2Theme.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(LBV2Theme.warningBanner))
    }
}

private struct LBArtworkView: View {
    let source: String?
    let query: String?
    let kind: LBArtworkKind
    var corner: CGFloat = 8
    var artist: String = ""
    var release: String = ""
    var track: String = ""
    var fallbackTitle: String? = nil
    var fallbackSubtitle: String? = nil
    @State private var image: UIImage?
    @State private var didFinishLoading = false

    var body: some View {
        ZStack {
            LBV2Theme.cardSoft
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if didFinishLoading, let title = fallbackTitle,
                      !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: 3) {
                    Image(systemName: "music.note")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(LBV2Theme.secondary.opacity(0.65))
                    Text(title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(LBV2Theme.primary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.78)
                    if let sub = fallbackSubtitle,
                       !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(sub)
                            .font(.system(size: 8.5))
                            .foregroundColor(LBV2Theme.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            } else {
                Image(systemName: kind == .artist ? "music.mic" : "music.note")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(LBV2Theme.secondary.opacity(0.7))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous)
            .stroke(LBV2Theme.border, lineWidth: 0.6))
        .task(id: "\(source ?? "")|\(artist)|\(release)|\(track)|\(query ?? "")|\(corner)") {
            image = nil
            didFinishLoading = false
            let token = await MainActor.run { LBManager.token }
            let loaded = await LBArtworkLoader.shared.load(source: source, fallbackQuery: query, kind: kind,
                                                           artist: artist, release: release, track: track,
                                                           token: token)
            // The task id changed while loading: this result belongs to
            // the previous track and must not overwrite the new cover.
            guard !Task.isCancelled else { return }
            image = loaded
            didFinishLoading = true
        }
    }
}

// MARK: - Dashboard (Listens / Taste / Playlists / Created for You)

private func lbRelativeTime(_ ts: Int) -> String {
    guard ts > 0 else { return "" }
    let seconds = Int(Date().timeIntervalSince1970) - ts
    if seconds < 60 { return "刚刚" }
    if seconds < 3600 { return "\(seconds / 60) 分钟前" }
    if seconds < 86400 { return "\(seconds / 3600) 小时前" }
    if seconds < 86400 * 30 { return "\(seconds / 86400) 天前" }
    return lbListenTime(ts)
}

private func lbStripHTML(_ html: String) -> String {
    var text = html
    for tag in ["<p>", "</p>", "<br>", "<br/>", "<br />"] {
        text = text.replacingOccurrences(of: tag, with: "\n")
    }
    while let open = text.range(of: "<"), let close = text.range(of: ">", range: open.lowerBound..<text.endIndex) {
        text.removeSubrange(open.lowerBound..<close.upperBound)
    }
    return text
        .replacingOccurrences(of: "&amp;", with: "&")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&#39;", with: "'")
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
}

private struct LBTrackItem: Identifiable, Hashable {
    let id: String
    var track: String
    var artist: String
    var release: String
    var listenedAt: Int = 0
    var recordingMSID: String = ""
    var recordingMBID: String = ""
    var releaseMBID: String = ""
    var coverURL: String? = nil
    var durationMillis: Int = 0

    var feedbackKey: String {
        if !recordingMBID.isEmpty { return "mbid:\(recordingMBID.lowercased())" }
        if !recordingMSID.isEmpty { return "msid:\(recordingMSID.lowercased())" }
        return "name:\(track.lowercased())|\(artist.lowercased())"
    }
}

private struct LBPlaylistItem: Identifiable, Hashable {
    let id: String // playlist mbid
    var title: String
    var creator: String
    var annotation: String
    var dateText: String
    var trackCount: Int? = nil
}

private enum LBAPIError: LocalizedError {
    case http(Int, String)
    case badResponse
    case noIdentity
    var errorDescription: String? {
        switch self {
        case .http(let code, let message):
            return message.isEmpty ? "ListenBrainz 请求失败（HTTP \(code)）" : "ListenBrainz 请求失败（HTTP \(code)）：\(message)"
        case .badResponse:
            return "ListenBrainz 返回了无法解析的数据"
        case .noIdentity:
            return "这首歌没有 recording MBID/MSID，元数据查询也没匹配到，无法标记"
        }
    }
}

/// Minimal ListenBrainz API client for the dashboard pages. Token is only
/// sent in the Authorization header and never logged.
private enum LBAPI {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15.0
        cfg.timeoutIntervalForResource = 30.0
        return URLSession(configuration: cfg)
    }()

    static func request(path: String, query: [URLQueryItem] = [], method: String = "GET",
                        body: [String: Any]? = nil, token: String) async throws -> [String: Any] {
        var comps = URLComponents(string: "https://api.listenbrainz.org" + path)
        if !query.isEmpty { comps?.queryItems = query }
        guard let url = comps?.url else { throw LBAPIError.badResponse }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("CodaListenBrainzTweak/\(kLBVersion)", forHTTPHeaderField: "User-Agent")
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            req.setValue("Token \(cleanToken)", forHTTPHeaderField: "Authorization")
        }
        if let body = body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else { throw LBAPIError.badResponse }
                // Respect the rate limit: if this was the last allowed
                // request in the window, wait for the reset before any
                // follow-up call the caller makes.
                if let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining"),
                   Int(remaining) == 0,
                   let resetIn = http.value(forHTTPHeaderField: "X-RateLimit-Reset-In"),
                   let seconds = Double(resetIn), seconds > 0, seconds <= 10 {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                }
                if http.statusCode == 429 || (500..<600).contains(http.statusCode), attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                    continue
                }
                guard (200..<300).contains(http.statusCode) else {
                    var message = ""
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        message = (obj["error"] as? String) ?? ""
                    }
                    throw LBAPIError.http(http.statusCode, message)
                }
                if data.isEmpty { return [:] }
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw LBAPIError.badResponse
                }
                return obj
            } catch let error as LBAPIError {
                throw error
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                }
            }
        }
        throw lastError ?? LBAPIError.badResponse
    }

    static func encodedUser(_ user: String) -> String {
        user.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? user
    }

    /// Parse one listen object (listens / playing-now payloads).
    static func parseListen(_ raw: [String: Any], occurrence: Int = 0) -> LBTrackItem? {
        let meta = raw["track_metadata"] as? [String: Any] ?? [:]
        let info = meta["additional_info"] as? [String: Any] ?? [:]
        let mapping = meta["mbid_mapping"] as? [String: Any] ?? [:]
        let track = (meta["track_name"] as? String) ?? ""
        let artist = (meta["artist_name"] as? String) ?? ""
        guard !track.isEmpty || !artist.isEmpty else { return nil }
        let release = (meta["release_name"] as? String) ?? ""
        let listenedAt = lbIntClampedSwift(raw["listened_at"], lower: 0, upper: 4_102_444_800)
        let msid = (raw["recording_msid"] as? String)
            ?? (meta["recording_msid"] as? String)
            ?? (info["recording_msid"] as? String) ?? ""
        let mbid = (mapping["recording_mbid"] as? String)
            ?? (meta["recording_mbid"] as? String)
            ?? (info["recording_mbid"] as? String)
            ?? (meta["track_mbid"] as? String)
            ?? (info["track_mbid"] as? String) ?? ""
        let releaseMBID = (mapping["release_mbid"] as? String)
            ?? (meta["release_mbid"] as? String)
            ?? (info["release_mbid"] as? String) ?? ""
        var cover: String? = nil
        if let caaRelease = mapping["caa_release_mbid"] as? String, !caaRelease.isEmpty {
            cover = "https://coverartarchive.org/release/\(caaRelease)/front-250"
        } else if !releaseMBID.isEmpty {
            cover = "https://coverartarchive.org/release/\(releaseMBID)/front-250"
        }
        let id = "\(listenedAt)|\(msid)|\(mbid)|\(track.count):\(track)|\(artist.count):\(artist)#\(occurrence)"
        return LBTrackItem(id: id, track: track, artist: artist, release: release,
                           listenedAt: listenedAt, recordingMSID: msid,
                           recordingMBID: mbid, releaseMBID: releaseMBID, coverURL: cover)
    }

    /// Batch feedback lookup. Returns score by lowercased mbid/msid.
    static func feedbackScores(user: String, items: [LBTrackItem], token: String) async -> [String: Int] {
        let msids = Array(Set(items.map { $0.recordingMSID.lowercased() }.filter { !$0.isEmpty }))
        let mbids = Array(Set(items.map { $0.recordingMBID.lowercased() }.filter { !$0.isEmpty }))
        guard !msids.isEmpty || !mbids.isEmpty else { return [:] }
        var body: [String: Any] = [:]
        if !msids.isEmpty { body["recording_msids"] = msids }
        if !mbids.isEmpty { body["recording_mbids"] = mbids }
        guard let root = try? await request(
            path: "/1/feedback/user/\(encodedUser(user))/get-feedback-for-recordings",
            method: "POST", body: body, token: token) else { return [:] }
        var scores: [String: Int] = [:]
        for entry in (root["feedback"] as? [[String: Any]]) ?? [] {
            let score = lbIntClampedSwift(entry["score"], lower: -1, upper: 1)
            if let mbid = entry["recording_mbid"] as? String, !mbid.isEmpty {
                scores["mbid:\(mbid.lowercased())"] = score
            }
            if let msid = entry["recording_msid"] as? String, !msid.isEmpty {
                scores["msid:\(msid.lowercased())"] = score
            }
        }
        return scores
    }

    /// Submit love/hate/clear. Feedback accepts recording_mbid OR
    /// recording_msid; when a listen has neither, resolve the MBID through
    /// the metadata lookup first and fail loudly if that finds nothing.
    static func submitFeedback(item: LBTrackItem, score: Int, token: String) async throws {
        var mbid = item.recordingMBID
        let msid = item.recordingMSID
        if mbid.isEmpty && msid.isEmpty {
            var query = [
                URLQueryItem(name: "artist_name", value: item.artist),
                URLQueryItem(name: "recording_name", value: item.track)
            ]
            if !item.release.isEmpty {
                query.append(URLQueryItem(name: "release_name", value: item.release))
            }
            let root = try await request(path: "/1/metadata/lookup/", query: query, token: token)
            mbid = (root["recording_mbid"] as? String) ?? ""
            if mbid.isEmpty { throw LBAPIError.noIdentity }
        }
        var body: [String: Any] = ["score": score]
        if !mbid.isEmpty { body["recording_mbid"] = mbid }
        if !msid.isEmpty { body["recording_msid"] = msid }
        _ = try await request(path: "/1/feedback/recording-feedback",
                              method: "POST", body: body, token: token)
    }

    /// Fill in title/artist/release/cover for items that only carry a
    /// recording MBID (e.g. feedback entries without track_metadata) via
    /// one batched POST /1/metadata/recording/ per chunk. Items that
    /// already have a real title and artist are left untouched; failures
    /// keep the placeholder instead of dropping the row.
    static func enrichMissingMetadata(_ items: [LBTrackItem], token: String) async -> [LBTrackItem] {
        func needsMetadata(_ item: LBTrackItem) -> Bool {
            !item.recordingMBID.isEmpty &&
                (item.artist.isEmpty || item.track.isEmpty || item.track.hasPrefix("Recording "))
        }
        let mbids = Array(Set(items.filter(needsMetadata).map { $0.recordingMBID.lowercased() }))
        guard !mbids.isEmpty else { return items }
        var resolved: [String: LBTrackItem] = [:]
        for chunkStart in stride(from: 0, to: mbids.count, by: 25) {
            let chunk = Array(mbids[chunkStart..<min(chunkStart + 25, mbids.count)])
            guard let root = try? await request(
                path: "/1/metadata/recording/", method: "POST",
                body: ["recording_mbids": chunk, "inc": "artist release"],
                token: token) else { continue }
            for (mbid, value) in root {
                guard let dict = value as? [String: Any] else { continue }
                let recording = dict["recording"] as? [String: Any] ?? [:]
                let artistDict = dict["artist"] as? [String: Any] ?? [:]
                let releaseDict = dict["release"] as? [String: Any] ?? [:]
                let caa = (releaseDict["caa_release_mbid"] as? String) ?? ""
                let releaseMBID = (releaseDict["mbid"] as? String) ?? ""
                resolved[mbid.lowercased()] = LBTrackItem(
                    id: "meta:\(mbid.lowercased())",
                    track: (recording["name"] as? String) ?? "",
                    artist: (artistDict["name"] as? String)
                        ?? (releaseDict["album_artist_name"] as? String) ?? "",
                    release: (releaseDict["name"] as? String) ?? "",
                    recordingMBID: mbid,
                    releaseMBID: releaseMBID,
                    coverURL: caa.isEmpty ? nil : "https://coverartarchive.org/release/\(caa)/front-250")
            }
        }
        guard !resolved.isEmpty else { return items }
        return items.map { item in
            guard needsMetadata(item), let meta = resolved[item.recordingMBID.lowercased()] else {
                return item
            }
            var out = item
            if !meta.track.isEmpty { out.track = meta.track }
            if !meta.artist.isEmpty { out.artist = meta.artist }
            if out.release.isEmpty { out.release = meta.release }
            if out.releaseMBID.isEmpty { out.releaseMBID = meta.releaseMBID }
            if out.coverURL == nil { out.coverURL = meta.coverURL }
            return out
        }
    }

    static func parsePlaylist(_ raw: [String: Any]) -> LBPlaylistItem? {
        let playlist = raw["playlist"] as? [String: Any] ?? raw
        let identifier = (playlist["identifier"] as? String) ?? ""
        let mbid = identifier.split(separator: "/").last.map(String.init) ?? ""
        guard !mbid.isEmpty else { return nil }
        let ext = (playlist["extension"] as? [String: Any])?["https://musicbrainz.org/doc/jspf#playlist"] as? [String: Any] ?? [:]
        let tracks = playlist["track"] as? [[String: Any]] ?? []
        let dateRaw = (ext["last_modified_at"] as? String) ?? (playlist["date"] as? String) ?? ""
        return LBPlaylistItem(
            id: mbid,
            title: (playlist["title"] as? String) ?? "未命名歌单",
            creator: (playlist["creator"] as? String) ?? "",
            annotation: lbStripHTML((playlist["annotation"] as? String) ?? ""),
            dateText: String(dateRaw.prefix(10)),
            trackCount: tracks.isEmpty ? nil : tracks.count)
    }

    static func parsePlaylistTracks(_ root: [String: Any]) -> [LBTrackItem] {
        let playlist = root["playlist"] as? [String: Any] ?? [:]
        let tracks = playlist["track"] as? [[String: Any]] ?? []
        return tracks.enumerated().compactMap { index, raw in
            let title = (raw["title"] as? String) ?? ""
            let creator = (raw["creator"] as? String) ?? ""
            guard !title.isEmpty || !creator.isEmpty else { return nil }
            let identifiers = raw["identifier"] as? [String] ?? []
            let mbid = identifiers.first?.split(separator: "/").last.map(String.init) ?? ""
            let ext = (raw["extension"] as? [String: Any])?["https://musicbrainz.org/doc/jspf#track"] as? [String: Any] ?? [:]
            let additional = ext["additional_metadata"] as? [String: Any] ?? [:]
            let caaRelease = (additional["caa_release_mbid"] as? String) ?? ""
            return LBTrackItem(
                id: "pl:\(index)|\(mbid)|\(title.count):\(title)",
                track: title, artist: creator,
                release: (raw["album"] as? String) ?? "",
                recordingMBID: mbid,
                releaseMBID: caaRelease,
                coverURL: caaRelease.isEmpty ? nil : "https://coverartarchive.org/release/\(caaRelease)/front-250",
                durationMillis: lbIntClampedSwift(raw["duration"], lower: 0, upper: 86_400_000))
        }
    }
}

private struct LBTrackRow: View {
    let item: LBTrackItem
    var subtitle: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            LBArtworkView(source: item.coverURL,
                          query: "\(item.artist) \(item.release.isEmpty ? item.track : item.release)",
                          kind: .album, corner: 8,
                          artist: item.artist, release: item.release, track: item.track,
                          fallbackTitle: item.release.isEmpty ? item.track : item.release,
                          fallbackSubtitle: item.artist)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.track.isEmpty ? "未知曲目" : item.track)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(item.artist.isEmpty ? "未知歌手" : item.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let subtitle = subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

private struct LBEmptyAccountView: View {
    let title: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("尚未配置账号")
                .font(.headline)
            Text("先在设置页校验并保存 Token，\(title)会显示你的 ListenBrainz 数据。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

/// Shared account snapshot + generation guard for dashboard pages.
@MainActor
private final class LBDashboardContext: ObservableObject {
    let user: String
    let token: String
    let generation: Int
    init() {
        user = LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines)
        token = LBManager.token.trimmingCharacters(in: .whitespacesAndNewlines)
        generation = LBManager.accountGeneration
    }
    var hasUser: Bool { !user.isEmpty }
    var hasToken: Bool { !token.isEmpty }
    var isCurrent: Bool {
        LBManager.accountGeneration == generation
            && LBManager.userName.trimmingCharacters(in: .whitespacesAndNewlines) == user
    }
}

// MARK: Listens

@MainActor
private final class LBListensModel: ObservableObject {
    @Published var playingNow: LBTrackItem?
    @Published var items: [LBTrackItem] = []
    @Published var scores: [String: Int] = [:]
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var canLoadMore = true
    @Published var errorMessage: String?
    @Published var feedbackError: String?
    private var seenIDs: Set<String> = []
    private var oldestTs: Int?
    /// Per-feedbackKey serialization for Love/Hate: while a request for a
    /// key is in flight, further taps only update the latest desired
    /// score (merged), and a single follow-up request sends it after the
    /// in-flight one finishes. The generation counter lets a failed
    /// request roll back only if no newer tap superseded it.
    private var feedbackInFlight: Set<String> = []
    private var feedbackPending: [String: (item: LBTrackItem, score: Int)] = [:]
    private var feedbackGeneration: [String: Int] = [:]
    let context = LBDashboardContext()

    func load() async {
        guard context.hasUser, !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            async let nowRoot = LBAPI.request(
                path: "/1/user/\(LBAPI.encodedUser(context.user))/playing-now", token: context.token)
            let page = try await fetchPage(maxTs: nil)
            if let root = try? await nowRoot {
                let payload = root["payload"] as? [String: Any] ?? [:]
                let listens = payload["listens"] as? [[String: Any]] ?? []
                if context.isCurrent {
                    playingNow = listens.first.flatMap { LBAPI.parseListen($0) }
                }
            }
            guard context.isCurrent else { return }
            items = page.items
            seenIDs = Set(page.items.map { $0.id })
            oldestTs = page.items.map { $0.listenedAt }.filter { $0 > 0 }.min()
            // Judge the last page by the raw server count: entries the
            // parser dropped (empty track/artist) must not make a full
            // page look like the end of history.
            canLoadMore = page.rawCount >= 50
            await refreshScores(for: page.items)
        } catch {
            if context.isCurrent {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    func loadMore() async {
        guard context.hasUser, canLoadMore, !isLoadingMore, let oldest = oldestTs else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            // max_ts is exclusive (< max_ts), so oldest+1 re-includes the
            // boundary second; duplicates are dropped by id.
            let page = try await fetchPage(maxTs: oldest + 1)
            guard context.isCurrent else { return }
            let fresh = page.items.filter { !seenIDs.contains($0.id) }
            seenIDs.formUnion(fresh.map { $0.id })
            items.append(contentsOf: fresh)
            if let newOldest = page.items.map({ $0.listenedAt }).filter({ $0 > 0 }).min() {
                oldestTs = min(oldest, newOldest)
            }
            canLoadMore = page.rawCount >= 50 && !fresh.isEmpty
            await refreshScores(for: fresh)
        } catch {
            if context.isCurrent {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Returns the parsed items plus the raw server count, so callers can
    /// tell a full page apart from the last page even when the parser
    /// dropped some entries.
    private func fetchPage(maxTs: Int?) async throws -> (items: [LBTrackItem], rawCount: Int) {
        var query = [URLQueryItem(name: "count", value: "50")]
        if let maxTs = maxTs { query.append(URLQueryItem(name: "max_ts", value: String(maxTs))) }
        let root = try await LBAPI.request(
            path: "/1/user/\(LBAPI.encodedUser(context.user))/listens",
            query: query, token: context.token)
        let payload = root["payload"] as? [String: Any] ?? [:]
        let raw = payload["listens"] as? [[String: Any]] ?? []
        var occurrence: [String: Int] = [:]
        let items = raw.compactMap { entry -> LBTrackItem? in
            guard let item = LBAPI.parseListen(entry) else { return nil }
            let n = occurrence[item.id, default: 0]
            occurrence[item.id] = n + 1
            return n == 0 ? item : LBAPI.parseListen(entry, occurrence: n)
        }
        return (items, raw.count)
    }

    private func refreshScores(for newItems: [LBTrackItem]) async {
        let fetched = await LBAPI.feedbackScores(user: context.user, items: newItems, token: context.token)
        guard context.isCurrent else { return }
        for (key, value) in fetched { scores[key] = value }
    }

    func score(for item: LBTrackItem) -> Int {
        if !item.recordingMBID.isEmpty, let s = scores["mbid:\(item.recordingMBID.lowercased())"] { return s }
        if !item.recordingMSID.isEmpty, let s = scores["msid:\(item.recordingMSID.lowercased())"] { return s }
        return scores[item.feedbackKey] ?? 0
    }

    func toggle(item: LBTrackItem, target: Int) {
        guard context.hasToken else {
            feedbackError = "未配置 Token，无法标记 Love/Hate"
            return
        }
        let previous = score(for: item)
        let next = previous == target ? 0 : target
        applyScore(next, for: item)
        let key = item.feedbackKey
        let generation = (feedbackGeneration[key] ?? 0) + 1
        feedbackGeneration[key] = generation
        if feedbackInFlight.contains(key) {
            // A request for this track is already running (it may retry
            // for seconds): merge this tap into the latest pending score
            // instead of racing a second request against it.
            feedbackPending[key] = (item, next)
            return
        }
        sendFeedback(item: item, score: next, previous: previous, generation: generation)
    }

    private func applyScore(_ value: Int, for item: LBTrackItem) {
        scores[item.feedbackKey] = value
        if !item.recordingMBID.isEmpty { scores["mbid:\(item.recordingMBID.lowercased())"] = value }
        if !item.recordingMSID.isEmpty { scores["msid:\(item.recordingMSID.lowercased())"] = value }
    }

    /// Sends one feedback request for a key; on completion, sends the
    /// merged pending score (if a newer tap arrived meanwhile) so the
    /// server always ends at the latest tapped state, in order.
    private func sendFeedback(item: LBTrackItem, score: Int, previous: Int, generation: Int) {
        let key = item.feedbackKey
        feedbackInFlight.insert(key)
        let token = context.token
        Task {
            var failure: Error?
            do {
                try await LBAPI.submitFeedback(item: item, score: score, token: token)
            } catch {
                failure = error
            }
            feedbackInFlight.remove(key)
            guard context.isCurrent else {
                feedbackPending[key] = nil
                return
            }
            if let pending = feedbackPending[key] {
                // A newer tap superseded this request: never roll back
                // over it, just send the latest desired score next. Its
                // rollback target is the score this request established
                // (or the pre-request score if this one failed).
                feedbackPending[key] = nil
                let established = failure == nil ? score : previous
                if pending.score != established {
                    sendFeedback(item: pending.item, score: pending.score,
                                 previous: established,
                                 generation: feedbackGeneration[key] ?? generation)
                } else if failure != nil {
                    // Latest desired state already matches the server;
                    // only the superseded request failed.
                    applyScore(established, for: pending.item)
                }
                return
            }
            if let failure = failure {
                // Roll back only if no newer tap changed the state.
                if feedbackGeneration[key] == generation {
                    applyScore(previous, for: item)
                }
                feedbackError = (failure as? LocalizedError)?.errorDescription
                    ?? failure.localizedDescription
            }
        }
    }
}

private struct CodaLBListensView: View {
    @StateObject private var model = LBListensModel()

    var body: some View {
        Group {
            if !model.context.hasUser {
                LBEmptyAccountView(title: "收听记录")
            } else {
                List {
                    if let now = model.playingNow {
                        Section("正在播放") {
                            LBTrackRow(item: now, subtitle: now.release)
                        }
                    }
                    if !model.context.hasToken {
                        Section {
                            Label("未配置 Token：可以浏览记录，但 Love/Hate 标记已禁用。", systemImage: "lock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section("最近收听") {
                        ForEach(model.items) { item in
                            HStack(spacing: 8) {
                                LBTrackRow(item: item,
                                           subtitle: [item.release, lbRelativeTime(item.listenedAt)]
                                               .filter { !$0.isEmpty }.joined(separator: " · "))
                                feedbackButtons(item)
                            }
                        }
                        if model.items.isEmpty && !model.isLoading {
                            Text(model.errorMessage ?? "暂无收听记录")
                                .foregroundStyle(.secondary)
                        }
                        if model.canLoadMore && !model.items.isEmpty {
                            Button(model.isLoadingMore ? "加载中…" : "加载更多") {
                                Task { await model.loadMore() }
                            }
                            .disabled(model.isLoadingMore)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }
                .overlay {
                    if model.isLoading && model.items.isEmpty { ProgressView() }
                }
                .refreshable { await model.load() }
            }
        }
        .navigationTitle("收听记录 Listens")
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.items.isEmpty { await model.load() } }
        .alert("标记失败", isPresented: Binding(
            get: { model.feedbackError != nil },
            set: { if !$0 { model.feedbackError = nil } }
        )) {
            Button("好", role: .cancel) { model.feedbackError = nil }
        } message: {
            Text(model.feedbackError ?? "")
        }
    }

    @ViewBuilder
    private func feedbackButtons(_ item: LBTrackItem) -> some View {
        let score = model.score(for: item)
        HStack(spacing: 4) {
            Button {
                model.toggle(item: item, target: 1)
            } label: {
                Image(systemName: score == 1 ? "heart.fill" : "heart")
                    .foregroundStyle(score == 1 ? Color.red : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!model.context.hasToken)
            .accessibilityLabel(score == 1 ? "取消 Love" : "标记 Love")
            Button {
                model.toggle(item: item, target: -1)
            } label: {
                Image(systemName: score == -1 ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                    .foregroundStyle(score == -1 ? Color.orange : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!model.context.hasToken)
            .accessibilityLabel(score == -1 ? "取消 Hate" : "标记 Hate")
        }
    }
}

// MARK: Taste

@MainActor
private final class LBTasteModel: ObservableObject {
    @Published var score: Int = 1
    @Published var items: [LBTrackItem] = []
    @Published var totalCount = 0
    @Published var isLoading = false
    @Published var canLoadMore = false
    @Published var errorMessage: String?
    private var offset = 0
    let context = LBDashboardContext()

    func load(reset: Bool) async {
        guard context.hasUser, !isLoading else { return }
        isLoading = true
        if reset { offset = 0; errorMessage = nil }
        defer { isLoading = false }
        do {
            let root = try await LBAPI.request(
                path: "/1/feedback/user/\(LBAPI.encodedUser(context.user))/get-feedback",
                query: [URLQueryItem(name: "score", value: String(score)),
                        URLQueryItem(name: "count", value: "50"),
                        URLQueryItem(name: "offset", value: String(offset)),
                        // Without metadata=true the API returns only
                        // recording_mbid/msid/score/created and every row
                        // degrades to a "Recording <mbid>…" placeholder.
                        URLQueryItem(name: "metadata", value: "true")],
                token: context.token)
            guard context.isCurrent else { return }
            totalCount = lbIntClampedSwift(root["total_count"], lower: 0)
            let entries = root["feedback"] as? [[String: Any]] ?? []
            let parsed: [LBTrackItem] = entries.enumerated().map { index, entry in
                if let meta = entry["track_metadata"] as? [String: Any] {
                    var raw: [String: Any] = ["track_metadata": meta]
                    raw["recording_msid"] = entry["recording_msid"]
                    if var item = LBAPI.parseListen(raw, occurrence: offset + index) {
                        if item.recordingMBID.isEmpty {
                            item.recordingMBID = (entry["recording_mbid"] as? String) ?? ""
                        }
                        item.listenedAt = lbIntClampedSwift(entry["created"], lower: 0, upper: 4_102_444_800)
                        return item
                    }
                }
                let mbid = (entry["recording_mbid"] as? String) ?? ""
                let msid = (entry["recording_msid"] as? String) ?? ""
                return LBTrackItem(id: "taste:\(offset + index)|\(mbid)|\(msid)",
                                   track: mbid.isEmpty ? "未知曲目" : "Recording \(mbid.prefix(8))…",
                                   artist: "", release: "",
                                   listenedAt: lbIntClampedSwift(entry["created"], lower: 0, upper: 4_102_444_800),
                                   recordingMSID: msid, recordingMBID: mbid)
            }
            let enriched = await LBAPI.enrichMissingMetadata(parsed, token: context.token)
            guard context.isCurrent else { return }
            if reset { items = enriched } else { items.append(contentsOf: enriched) }
            offset += entries.count
            canLoadMore = offset < totalCount && !entries.isEmpty
        } catch {
            if context.isCurrent {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

private struct CodaLBTasteView: View {
    @StateObject private var model = LBTasteModel()

    var body: some View {
        Group {
            if !model.context.hasUser {
                LBEmptyAccountView(title: "品味")
            } else {
                List {
                    Section {
                        Picker("品味", selection: $model.score) {
                            Text("❤️ Loved").tag(1)
                            Text("👎 Hated").tag(-1)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: model.score) { _ in
                            Task { await model.load(reset: true) }
                        }
                        Text("共 \(model.totalCount) 首")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        ForEach(model.items) { item in
                            LBTrackRow(item: item,
                                       subtitle: [item.release,
                                                  item.listenedAt > 0 ? lbRelativeTime(item.listenedAt) : ""]
                                           .filter { !$0.isEmpty }.joined(separator: " · "))
                        }
                        if model.items.isEmpty && !model.isLoading {
                            Text(model.errorMessage ?? (model.score == 1 ? "还没有标记 Loved 的歌曲" : "还没有标记 Hated 的歌曲"))
                                .foregroundStyle(.secondary)
                        }
                        if model.canLoadMore {
                            Button(model.isLoading ? "加载中…" : "加载更多") {
                                Task { await model.load(reset: false) }
                            }
                            .disabled(model.isLoading)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }
                .overlay { if model.isLoading && model.items.isEmpty { ProgressView() } }
                .refreshable { await model.load(reset: true) }
            }
        }
        .navigationTitle("品味 Taste")
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.items.isEmpty { await model.load(reset: true) } }
    }
}

// MARK: Playlists / Created for You

@MainActor
private final class LBPlaylistsModel: ObservableObject {
    @Published var playlists: [LBPlaylistItem] = []
    @Published var totalCount = 0
    @Published var isLoading = false
    @Published var canLoadMore = false
    @Published var errorMessage: String?
    private var offset = 0
    let createdFor: Bool
    let context = LBDashboardContext()

    init(createdFor: Bool) { self.createdFor = createdFor }

    func load(reset: Bool) async {
        guard context.hasUser, !isLoading else { return }
        isLoading = true
        if reset { offset = 0; errorMessage = nil }
        defer { isLoading = false }
        let suffix = createdFor ? "/playlists/createdfor" : "/playlists"
        do {
            let root = try await LBAPI.request(
                path: "/1/user/\(LBAPI.encodedUser(context.user))\(suffix)",
                query: [URLQueryItem(name: "count", value: "25"),
                        URLQueryItem(name: "offset", value: String(offset))],
                token: context.token)
            guard context.isCurrent else { return }
            totalCount = lbIntClampedSwift(root["playlist_count"], lower: 0)
            let raw = root["playlists"] as? [[String: Any]] ?? []
            let parsed = raw.compactMap { LBAPI.parsePlaylist($0) }
            if reset { playlists = parsed } else { playlists.append(contentsOf: parsed) }
            offset += raw.count
            canLoadMore = offset < totalCount && !raw.isEmpty
        } catch {
            if context.isCurrent {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

private struct CodaLBPlaylistsView: View {
    let createdFor: Bool
    @StateObject private var model: LBPlaylistsModel

    init(createdFor: Bool) {
        self.createdFor = createdFor
        _model = StateObject(wrappedValue: LBPlaylistsModel(createdFor: createdFor))
    }

    var body: some View {
        Group {
            if !model.context.hasUser {
                LBEmptyAccountView(title: createdFor ? "为你制作" : "歌单")
            } else {
                List {
                    Section {
                        Text("共 \(model.totalCount) 个歌单")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        ForEach(model.playlists) { playlist in
                            NavigationLink {
                                CodaLBPlaylistDetailView(playlist: playlist, context: model.context)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(playlist.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(2)
                                    Text([playlist.creator, playlist.dateText]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if !playlist.annotation.isEmpty {
                                        Text(playlist.annotation)
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        if model.playlists.isEmpty && !model.isLoading {
                            Text(model.errorMessage ?? (createdFor ? "暂无为你制作的歌单" : "暂无歌单"))
                                .foregroundStyle(.secondary)
                        }
                        if model.canLoadMore {
                            Button(model.isLoading ? "加载中…" : "加载更多") {
                                Task { await model.load(reset: false) }
                            }
                            .disabled(model.isLoading)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }
                .overlay { if model.isLoading && model.playlists.isEmpty { ProgressView() } }
                .refreshable { await model.load(reset: true) }
            }
        }
        .navigationTitle(createdFor ? "为你制作 Created for You" : "歌单 Playlists")
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.playlists.isEmpty { await model.load(reset: true) } }
    }
}

private struct CodaLBPlaylistDetailView: View {
    let playlist: LBPlaylistItem
    let context: LBDashboardContext
    @State private var tracks: [LBTrackItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showShare = false

    var body: some View {
        List {
            if !playlist.annotation.isEmpty {
                Section {
                    Text(playlist.annotation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("曲目（\(tracks.count)）") {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 24, alignment: .trailing)
                        LBTrackRow(item: item, subtitle: item.release)
                    }
                }
                if tracks.isEmpty && !isLoading {
                    Text(errorMessage ?? "歌单里暂无曲目")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .overlay { if isLoading && tracks.isEmpty { ProgressView() } }
        .navigationTitle(playlist.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showShare = true
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(isLoading || tracks.isEmpty)
                .accessibilityLabel("分享歌单")
            }
        }
        .sheet(isPresented: $showShare) {
            LBPlaylistShareSheet(playlist: playlist, tracks: tracks, context: context)
        }
        .task { await load() }
    }

    private func load() async {
        guard !isLoading, tracks.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let root = try await LBAPI.request(path: "/1/playlist/\(playlist.id)", token: context.token)
            guard context.isCurrent else { return }
            tracks = LBAPI.parsePlaylistTracks(root)
        } catch {
            if context.isCurrent {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}


// MARK: Playlist share (text / long image)

/// One-image cap: 80 rows at 500pt wide / 2x keeps the bitmap around
/// 1000x11500px (~46MB transient). Longer playlists note the truncation
/// on the image and in the sheet; text share always includes every track.
private let lbShareImageMaxTracks = 80

private func lbPlaylistShareText(playlist: LBPlaylistItem, tracks: [LBTrackItem]) -> String {
    var lines: [String] = [playlist.title]
    var meta = ["共 \(tracks.count) 首"]
    if !playlist.creator.isEmpty { meta.append("by \(playlist.creator)") }
    lines.append(meta.joined(separator: " · "))
    lines.append("")
    for (index, item) in tracks.enumerated() {
        var parts = [item.track.isEmpty ? "未知曲目" : item.track]
        if !item.artist.isEmpty { parts.append(item.artist) }
        if !item.release.isEmpty { parts.append(item.release) }
        lines.append("\(index + 1). " + parts.joined(separator: " - "))
    }
    return lines.joined(separator: "\n")
}

/// Retains itself through the UIKit save callback. Saving goes through
/// UIImageWriteToSavedPhotosAlbum (UIKit) instead of Photos framework:
/// the dylib build does not link Photos, and this avoids depending on
/// whether the host app happens to link it.
private final class LBPhotoSaver: NSObject {
    private var completion: ((Error?) -> Void)?
    private var selfRetain: LBPhotoSaver?

    func save(_ image: UIImage, completion: @escaping (Error?) -> Void) {
        self.completion = completion
        selfRetain = self
        UIImageWriteToSavedPhotosAlbum(
            image, self,
            #selector(image(_:didFinishSavingWithError:contextInfo:)), nil)
    }

    @objc private func image(_ image: UIImage,
                             didFinishSavingWithError error: Error?,
                             contextInfo: UnsafeRawPointer?) {
        let callback = completion
        completion = nil
        selfRetain = nil
        callback?(error)
    }
}

private struct LBActivityShareView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        // Anchor the popover so presenting on iPad-sized windows cannot crash.
        if let popover = controller.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(x: controller.view.bounds.midX,
                                        y: controller.view.bounds.midY,
                                        width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct LBPlaylistShareSheet: View {
    let playlist: LBPlaylistItem
    let tracks: [LBTrackItem]
    let context: LBDashboardContext

    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0 // 0 = text, 1 = image
    @State private var copied = false
    @State private var shareImage: UIImage?
    @State private var isGenerating = false
    @State private var coverProgress: Double = 0
    @State private var generateFailed = false
    @State private var showActivity = false
    @State private var saveMessage: String?
    @State private var zoom: CGFloat = 1
    @State private var lastZoom: CGFloat = 1

    /// Direct save-to-album is only safe when the host app declares the
    /// add-only photo usage string; without it iOS terminates the app on
    /// the authorization request. The tweak is injected into Coda, whose
    /// Info.plist we do not control, so check before offering the button.
    private var canSaveToAlbum: Bool {
        let usage = Bundle.main.object(
            forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String
        return !(usage ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var shareText: String {
        lbPlaylistShareText(playlist: playlist, tracks: tracks)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Picker("分享方式", selection: $mode) {
                    Text("文字分享").tag(0)
                    Text("图片分享").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 12)

                if mode == 0 {
                    textShare
                } else {
                    imageShare
                }
            }
            .navigationTitle("分享歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showActivity) {
                if let shareImage = shareImage {
                    LBActivityShareView(items: [shareImage])
                }
            }
            .alert("保存到相册", isPresented: Binding(
                get: { saveMessage != nil },
                set: { if !$0 { saveMessage = nil } }
            )) {
                Button("好", role: .cancel) { saveMessage = nil }
            } message: {
                Text(saveMessage ?? "")
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: Text

    private var textShare: some View {
        VStack(spacing: 14) {
            ScrollView {
                Text(shareText)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)

            Button {
                lbCopyLocalOnly(shareText)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
            } label: {
                Label(copied ? "已复制" : "一键复制",
                      systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(copied ? .green : LBV2Theme.accentFill)
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    // MARK: Image

    @ViewBuilder
    private var imageShare: some View {
        VStack(spacing: 14) {
            if tracks.count > lbShareImageMaxTracks {
                Text("歌单共 \(tracks.count) 首，长图展示前 \(lbShareImageMaxTracks) 首；文字分享包含全部曲目。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }

            if let shareImage = shareImage {
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical], showsIndicators: false) {
                        Image(uiImage: shareImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: max(geo.size.width - 32, 1) * zoom)
                            .padding(.horizontal, 16)
                            .onTapGesture(count: 2) {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    zoom = zoom > 1 ? 1 : 2
                                    lastZoom = zoom
                                }
                            }
                    }
                }
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            zoom = min(max(lastZoom * value, 1), 3)
                        }
                        .onEnded { _ in lastZoom = zoom }
                )

                VStack(spacing: 10) {
                    if canSaveToAlbum {
                        Button {
                            saveToAlbum(shareImage)
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(LBV2Theme.accentFill)
                    } else {
                        Text("Coda 未声明相册权限，无法直接保存；可通过系统分享存图。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button {
                        showActivity = true
                    } label: {
                        Label("系统分享", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            } else if generateFailed {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("长图生成失败")
                        .font(.headline)
                    Button("重试") {
                        generateFailed = false
                        Task { await generateImage() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LBV2Theme.accentFill)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 14) {
                    ProgressView(value: coverProgress) {
                        Text(isGenerating ? "正在加载封面并生成长图…" : "准备生成长图…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 40)
                    Text("\(Int(coverProgress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: mode) {
            if mode == 1 && shareImage == nil && !generateFailed {
                await generateImage()
            }
        }
    }

    private func saveToAlbum(_ image: UIImage) {
        // Re-check at tap time; never trigger the authorization prompt
        // in a host that does not declare the usage string.
        guard canSaveToAlbum else {
            saveMessage = "Coda 未声明相册权限，无法直接保存；可通过系统分享存图。"
            return
        }
        LBPhotoSaver().save(image) { error in
            DispatchQueue.main.async {
                if let error = error {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    saveMessage = "保存失败：\(error.localizedDescription)。可在系统设置中检查 Coda 的相册权限，或改用系统分享存图。"
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    saveMessage = "已保存到相册。"
                }
            }
        }
    }

    private func generateImage() async {
        guard shareImage == nil, !isGenerating else { return }
        guard context.isCurrent else {
            generateFailed = true
            return
        }
        isGenerating = true
        coverProgress = 0
        defer { isGenerating = false }

        let items = Array(tracks.prefix(lbShareImageMaxTracks))
        // Dedupe covers (same album repeats) before hitting the loader;
        // the loader itself caps non-urgent concurrency at 4.
        var unique: [(key: String, item: LBTrackItem)] = []
        var seen = Set<String>()
        for item in items {
            let key = lbShareCoverKey(item)
            if seen.insert(key).inserted { unique.append((key, item)) }
        }

        var covers: [String: UIImage] = [:]
        if unique.isEmpty {
            coverProgress = 1
        } else {
            let token = context.token
            var done = 0
            await withTaskGroup(of: (String, UIImage?).self) { group in
                for entry in unique {
                    let item = entry.item
                    let key = entry.key
                    group.addTask {
                        let image = await LBArtworkLoader.shared.load(
                            source: item.coverURL,
                            fallbackQuery: "\(item.artist) \(item.release.isEmpty ? item.track : item.release)",
                            kind: .album,
                            artist: item.artist, release: item.release, track: item.track,
                            token: token, size: .small)
                        return (key, image)
                    }
                }
                for await (key, image) in group {
                    if let image = image { covers[key] = image }
                    done += 1
                    coverProgress = Double(done) / Double(unique.count)
                }
            }
        }
        if Task.isCancelled { return }
        guard context.isCurrent else {
            generateFailed = true
            return
        }
        // Rendering up to 80 rows at scale 2 is a few hundred ms of CPU
        // and a large bitmap; keep it off the main thread so the sheet
        // stays responsive. UIImage is not Sendable, so the inputs cross
        // in a box that is only read (never mutated) by the render task,
        // and the finished image crosses back the same way.
        let input = LBShareRenderInput(playlist: playlist, tracks: items,
                                       totalCount: tracks.count, covers: covers)
        let renderedBox = await Task.detached(priority: .userInitiated) {
            LBImageBox(LBPlaylistShareRenderer.render(
                playlist: input.playlist, tracks: input.tracks,
                totalCount: input.totalCount, covers: input.covers))
        }.value
        if Task.isCancelled { return }
        guard context.isCurrent else {
            generateFailed = true
            return
        }
        if let rendered = renderedBox.image {
            shareImage = rendered
        } else {
            generateFailed = true
        }
    }
}

private func lbShareCoverKey(_ item: LBTrackItem) -> String {
    if let url = item.coverURL, !url.isEmpty { return "url:" + url }
    return "name:\(item.artist.lowercased())|\(item.release.lowercased())|\(item.track.lowercased())"
}

/// Read-only box for crossing the render inputs into the detached render
/// task. UIImage is not Sendable; nothing in the box is mutated after
/// creation and the images are only drawn from, so sharing them with the
/// render thread is safe.
private final class LBShareRenderInput: @unchecked Sendable {
    let playlist: LBPlaylistItem
    let tracks: [LBTrackItem]
    let totalCount: Int
    let covers: [String: UIImage]
    init(playlist: LBPlaylistItem, tracks: [LBTrackItem],
         totalCount: Int, covers: [String: UIImage]) {
        self.playlist = playlist
        self.tracks = tracks
        self.totalCount = totalCount
        self.covers = covers
    }
}

/// Same idea for the rendered image coming back to the main thread.
private final class LBImageBox: @unchecked Sendable {
    let image: UIImage?
    init(_ image: UIImage?) { self.image = image }
}

/// Long-image renderer. Fixed brand-dark design (deep navy + orange) in
/// both system appearances so the exported image looks the same whenever
/// it is generated.
private enum LBPlaylistShareRenderer {
    static func render(playlist: LBPlaylistItem, tracks: [LBTrackItem],
                       totalCount: Int, covers: [String: UIImage]) -> UIImage? {
        let width: CGFloat = 500
        let margin: CGFloat = 28
        let rowHeight: CGFloat = 76
        let coverSide: CGFloat = 56

        let titleFont = UIFont.systemFont(ofSize: 30, weight: .bold)
        let titleWidth = width - margin * 2
        let titleBounds = (playlist.title as NSString).boundingRect(
            with: CGSize(width: titleWidth, height: 84),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: titleFont], context: nil)
        let titleHeight = min(ceil(titleBounds.height), 80)
        let headerHeight: CGFloat = 34 + titleHeight + 30 + 22
        let footerHeight: CGFloat = 64
        let height = headerHeight + rowHeight * CGFloat(tracks.count) + footerHeight

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: format)

        let navyTop = lbHexColor(0x16203C)
        let navyBottom = lbHexColor(0x0B0F1E)
        let orange = lbHexColor(0xF58240)
        let textPrimary = UIColor.white
        let textSecondary = lbHexColor(0xB8C0D4)
        let textTertiary = lbHexColor(0x7E879C)

        return renderer.image { ctx in
            let cg = ctx.cgContext
            // Background gradient
            let colors = [navyTop.cgColor, navyBottom.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero,
                                      end: CGPoint(x: 0, y: height), options: [])
            } else {
                navyBottom.setFill()
                cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            // Orange accent bar across the top
            orange.setFill()
            cg.fill(CGRect(x: 0, y: 0, width: width, height: 6))

            var y: CGFloat = 26
            drawText("LISTENBRAINZ 歌单", in: CGRect(x: margin, y: y, width: titleWidth, height: 18),
                     font: .systemFont(ofSize: 12, weight: .bold), color: orange, kern: 2)
            y += 24
            drawText(playlist.title,
                     in: CGRect(x: margin, y: y, width: titleWidth, height: titleHeight),
                     font: titleFont, color: textPrimary, lines: 2)
            y += titleHeight + 8
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "zh_CN")
            dateFormatter.dateFormat = "yyyy年M月d日"
            var meta = ["共 \(totalCount) 首", dateFormatter.string(from: Date())]
            if !playlist.creator.isEmpty { meta.append("by \(playlist.creator)") }
            if totalCount > tracks.count { meta.append("展示前 \(tracks.count) 首") }
            drawText(meta.joined(separator: " · "),
                     in: CGRect(x: margin, y: y, width: titleWidth, height: 18),
                     font: .systemFont(ofSize: 13), color: textSecondary)
            y += 30

            for (index, item) in tracks.enumerated() {
                let rowRect = CGRect(x: margin - 8, y: y + 4,
                                     width: width - (margin - 8) * 2, height: rowHeight - 8)
                if index % 2 == 0 {
                    UIColor.white.withAlphaComponent(0.045).setFill()
                    UIBezierPath(roundedRect: rowRect, cornerRadius: 14).fill()
                }
                drawText("\(index + 1)",
                         in: CGRect(x: margin, y: y + 26, width: 30, height: 20),
                         font: .monospacedDigitSystemFont(ofSize: 14, weight: .semibold),
                         color: orange, alignment: .right)

                let coverRect = CGRect(x: margin + 40, y: y + (rowHeight - coverSide) / 2,
                                       width: coverSide, height: coverSide)
                drawCover(covers[lbShareCoverKey(item)], in: coverRect, cg: cg)

                let textX = coverRect.maxX + 14
                let textWidth = width - margin - textX
                drawText(item.track.isEmpty ? "未知曲目" : item.track,
                         in: CGRect(x: textX, y: y + 10, width: textWidth, height: 22),
                         font: .systemFont(ofSize: 16.5, weight: .semibold), color: textPrimary)
                drawText(item.artist.isEmpty ? "未知歌手" : item.artist,
                         in: CGRect(x: textX, y: y + 34, width: textWidth, height: 18),
                         font: .systemFont(ofSize: 13.5), color: textSecondary)
                if !item.release.isEmpty {
                    drawText(item.release,
                             in: CGRect(x: textX, y: y + 54, width: textWidth, height: 16),
                             font: .systemFont(ofSize: 11.5), color: textTertiary)
                }
                y += rowHeight
            }

            // Footer
            let lineY = y + 14
            UIColor.white.withAlphaComponent(0.12).setFill()
            cg.fill(CGRect(x: margin, y: lineY, width: titleWidth, height: 1))
            drawText("由 CodaListenBrainz 生成 · ListenBrainz",
                     in: CGRect(x: margin, y: lineY + 12, width: titleWidth, height: 18),
                     font: .systemFont(ofSize: 12), color: textTertiary,
                     alignment: .center)
        }
    }

    private static func drawCover(_ image: UIImage?, in rect: CGRect, cg: CGContext) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: 10)
        cg.saveGState()
        path.addClip()
        if let image = image {
            // Aspect-fill crop
            let scale = max(rect.width / image.size.width, rect.height / image.size.height)
            let drawSize = CGSize(width: image.size.width * scale,
                                  height: image.size.height * scale)
            image.draw(in: CGRect(x: rect.midX - drawSize.width / 2,
                                  y: rect.midY - drawSize.height / 2,
                                  width: drawSize.width, height: drawSize.height))
        } else {
            lbHexColor(0x232C47).setFill()
            cg.fill(rect)
            let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
            if let note = UIImage(systemName: "music.note", withConfiguration: config)?
                .withTintColor(lbHexColor(0x8E99AC), renderingMode: .alwaysOriginal) {
                let noteSize = note.size
                note.draw(in: CGRect(x: rect.midX - noteSize.width / 2,
                                     y: rect.midY - noteSize.height / 2,
                                     width: noteSize.width, height: noteSize.height))
            }
        }
        cg.restoreGState()
        UIColor.white.withAlphaComponent(0.14).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    private static func drawText(_ text: String, in rect: CGRect, font: UIFont,
                                 color: UIColor, alignment: NSTextAlignment = .left,
                                 lines: Int = 1, kern: CGFloat = 0) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        if kern != 0 { attributes[.kern] = kern }
        (text as NSString).draw(in: rect, withAttributes: attributes)
    }
}

private struct LBGenreBadge: View {
    let index: Int
    var size: CGFloat = 8
    var body: some View {
        Circle()
            .fill(LBV2Theme.palette[index % LBV2Theme.palette.count])
            .frame(width: size, height: size)
    }
}

// MARK: - Stats view

private struct CodaLBStatsView: View {
    @StateObject private var store = CodaLBStatsStore()

    var body: some View {
        ZStack {
            LBV2Theme.page.ignoresSafeArea()
            ScrollView {
                LazyVStack(spacing: 12) {
                    header
                    rangePicker
                    if let err = store.errorMessage, !err.isEmpty {
                        errorBanner(err)
                    }
                    if let cache = store.cache {
                        if !store.cacheMatchesCurrentUser {
                            banner("缓存账号与当前 ListenBrainz 账号不同，可点击右上角刷新。")
                        }
                        if cache.isFromPreviousPeriod {
                            banner("此缓存属于上一周期，并非当前「\(cache.range.title)」，可点击右上角刷新获取本周期数据。")
                        }
                        if cache.totalListens == 0 {
                            emptyCard(cache)
                        } else {
                            cacheContent(cache)
                        }
                    } else {
                        emptyState
                    }
                    footer
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
        }
        .navigationTitle("收听洞察")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    if store.isLoading {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                .disabled(store.isLoading)
                .accessibilityLabel("刷新 ListenBrainz 收听数据")
            }
        }
        .task {
            store.loadCache()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(LBV2Theme.accent.opacity(0.16))
                Image(systemName: "waveform.path")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(LBV2Theme.accent)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.cache?.username.isEmpty == false ? store.cache!.username : (LBManager.userName.isEmpty ? "ListenBrainz" : LBManager.userName))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(LBV2Theme.primary)
                Text("ListenBrainz 收听数据 · 默认展示本地缓存")
                    .font(.system(size: 10))
                    .foregroundColor(LBV2Theme.secondary)
            }
            Spacer()
            if let at = store.refreshedAt {
                Text(lbCacheTime(at))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(LBV2Theme.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    private func lbCacheTime(_ date: Date) -> String {
        "更新 " + lbShortDateTimeFormatter.string(from: date)
    }

    private var rangePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LBTimeRange.allCases) { r in
                    Button {
                        store.selectRange(r)
                    } label: {
                        Text(r.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(store.range == r ? .white : LBV2Theme.primary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(store.range == r ? LBV2Theme.accentFill : LBV2Theme.card)
                                    .overlay(Capsule().stroke(store.range == r ? Color.clear : LBV2Theme.border, lineWidth: 0.8))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundColor(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundColor(LBV2Theme.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(LBV2Theme.warningBanner))
    }

    private func banner(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundColor(LBV2Theme.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 12).fill(LBV2Theme.card))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(LBV2Theme.secondary)
            Text(store.hasToken ? "还没有「\(store.range.title)」的缓存数据" : "请先在设置页配置 ListenBrainz Token")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(LBV2Theme.primary)
            Text("点击右上角更新按钮，会从 ListenBrainz 拉取该时间范围的全部收听记录；之后再次进入会直接展示本地缓存。")
                .font(.system(size: 12))
                .foregroundColor(LBV2Theme.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
            Button {
                Task { await store.refresh() }
            } label: {
                HStack(spacing: 6) {
                    if store.isLoading { ProgressView().tint(.white) }
                    Text(store.isLoading ? "正在更新…" : "更新 \(store.range.title) 数据")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Capsule().fill(LBV2Theme.accentFill))
            }
            .disabled(store.isLoading)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 16)
        .background(RoundedRectangle(cornerRadius: 16).fill(LBV2Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(LBV2Theme.border, lineWidth: 0.7))
    }

    private func emptyCard(_ cache: LBStatsCache) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "clock.badge.questionmark")
                .font(.system(size: 24, weight: .regular))
                .foregroundColor(LBV2Theme.secondary)
            Text("「\(cache.range.title)」范围内没有收听记录")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(LBV2Theme.primary)
            Text("可以切换到其他时间范围，或点击右上角更新最新 ListenBrainz 数据。")
                .font(.system(size: 12))
                .foregroundColor(LBV2Theme.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
        .padding(.horizontal, 16)
        .background(RoundedRectangle(cornerRadius: 16).fill(LBV2Theme.card))
    }

    @ViewBuilder
    private func cacheContent(_ cache: LBStatsCache) -> some View {
        Group {
            if cache.isTruncated {
                LBTruncatedBanner()
            }
            LBListeningActivityCard(cache: cache)
            LBAlbumCollageCard(cache: cache)
            LBTopArtistsCard(cache: cache)
            LBTopAlbumsCard(cache: cache)
            LBTopTracksCard(cache: cache)
            LBDailyHeatmapCard(cache: cache)
            LBArtistActivityCard(cache: cache)
            LBDecadeCard(cache: cache)
            LBArtistEvolutionCard(cache: cache)
            LBGenreActivityCard(cache: cache)
            LBRecentListensCard(cache: cache)
        }
    }

    private var footer: some View {
        Text("数据来自 ListenBrainz 收听记录（默认读取本地缓存，点击右上角更新才会联网刷新）。日 / 周 / 月 / 年按设备时区划分，与 ListenBrainz 网页版按账号时区统计的结果可能略有差异。")
            .font(.system(size: 10))
            .foregroundColor(LBV2Theme.secondary)
            .multilineTextAlignment(.center)
            .padding(.top, 8)
            .padding(.horizontal, 10)
    }
}

// MARK: - Listening activity

private struct LBListeningActivityCard: View {
    let cache: LBStatsCache

    /// Per-unit average over the time actually elapsed in the period (as of
    /// when the cache was generated), not over the number of chart buckets:
    /// a partial current day/month counts fractionally, and all_time is
    /// measured from the first listen instead of whole calendar years
    /// spanned. Day/month denominators are clamped to at least one unit so
    /// the first hours of a period do not show an extrapolated spike.
    private var average: Double {
        guard cache.totalListens > 0 else { return 0 }
        let cal = Calendar.current
        let generatedAt = cache.generatedAt
        let start: Date?
        let end: Date
        if cache.range == .all {
            start = cache.firstListenedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            end = generatedAt
        } else {
            let interval = cache.range.interval(now: generatedAt)
            start = cache.rangeStart ?? interval.start
            end = min(cache.rangeEnd ?? generatedAt, generatedAt)
        }
        guard let periodStart = start, end > periodStart else {
            guard !cache.dailyActivity.isEmpty else { return 0 }
            return Double(cache.totalListens) / Double(cache.dailyActivity.count)
        }
        let elapsedSeconds = end.timeIntervalSince(periodStart)
        let denominator: Double
        switch cache.range.chartUnit(now: generatedAt) {
        case .day:
            denominator = max(1.0, elapsedSeconds / 86400.0)
        case .month:
            let wholeMonths = cal.dateComponents([.month], from: periodStart, to: end).month ?? 0
            var months = Double(wholeMonths)
            if let wholeEnd = cal.date(byAdding: .month, value: wholeMonths, to: periodStart),
               wholeEnd < end,
               let nextMonth = cal.date(byAdding: .month, value: 1, to: wholeEnd) {
                let monthSeconds = nextMonth.timeIntervalSince(wholeEnd)
                if monthSeconds > 0 {
                    months += end.timeIntervalSince(wholeEnd) / monthSeconds
                }
            }
            denominator = max(1.0, months)
        case .year:
            // Actual time since the first listen; only guard against a
            // near-zero span (first listen moments before generation).
            denominator = max(elapsedSeconds / (365.25 * 86400.0), 1.0 / 365.25)
        }
        return Double(cache.totalListens) / denominator
    }

    var body: some View {
        LBCardBox(title: "Listening Activity", subtitle: "\(cache.range.englishTitle) · \(cache.totalListens) listens") {
            VStack(spacing: 10) {
                Canvas { context, size in
                    let values = cache.dailyActivity.map { $0.count }
                    let maxV = max(1, values.max() ?? 1)
                    let left: CGFloat = 26
                    let bottom: CGFloat = 20
                    let top: CGFloat = 8
                    let right: CGFloat = 8
                    let plotW = max(1, size.width - left - right)
                    let plotH = max(1, size.height - top - bottom)
                    let ySteps = 3
                    for i in 0...ySteps {
                        let y = top + plotH * CGFloat(i) / CGFloat(ySteps)
                        var line = Path()
                        line.move(to: CGPoint(x: left, y: y))
                        line.addLine(to: CGPoint(x: size.width - right, y: y))
                        context.stroke(line, with: .color(LBV2Theme.grid), lineWidth: 0.6)
                        let val = Int(round(Double(maxV) * Double(ySteps - i) / Double(ySteps)))
                        let txt = Text("\(val)").font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                        context.draw(txt, at: CGPoint(x: left - 13, y: y), anchor: .center)
                    }
                    guard !values.isEmpty else { return }
                    let n = values.count
                    let slot = plotW / CGFloat(n)
                    let barW = max(2.0, min(16.0, slot * 0.68))
                    for (i, v) in values.enumerated() {
                        let h = plotH * CGFloat(v) / CGFloat(maxV)
                        let x = left + slot * (CGFloat(i) + 0.5) - barW / 2
                        let rect = CGRect(x: x, y: top + plotH - h, width: barW, height: max(v > 0 ? 2 : 0, h))
                        let path = Path(roundedRect: rect, cornerRadius: min(3, barW / 2))
                        context.fill(path, with: .color(v > 0 ? LBV2Theme.orange : LBV2Theme.grid.opacity(0.5)))
                    }
                    let labelStep = max(1, Int(ceil(Double(n) / 7.0)))
                    var lastX: CGFloat = -100
                    for (i, day) in cache.dailyActivity.enumerated() {
                        if i % labelStep != 0 && i != n - 1 { continue }
                        let x = left + slot * (CGFloat(i) + 0.5)
                        if x - lastX < 26 && i != n - 1 { continue }
                        lastX = x
                        let txt = Text(day.day).font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                        context.draw(txt, at: CGPoint(x: x, y: size.height - 7), anchor: .center)
                    }
                }
                .frame(height: 155)
                HStack {
                    statCell(value: "\(cache.totalListens)", label: "总收听")
                    Divider().frame(height: 24)
                    statCell(value: String(format: "%.1f", average), label: "\(cache.range.averageLabel) / \(cache.range.chartUnitLabel)")
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func statCell(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundColor(LBV2Theme.primary)
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(LBV2Theme.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Album collage

private extension LBStatsCache {
    func sampleTrack(for album: LBAlbum) -> String {
        if let t = album.sampleTrack, !t.isEmpty { return t }
        return recentListens.first {
            $0.release == album.release && $0.artist == album.artist
        }?.track ?? ""
    }
}

private struct LBAlbumCollageCard: View {
    let cache: LBStatsCache

    var body: some View {
        LBCardBox(title: "Album Collage", subtitle: "\(cache.range.englishTitle) · top albums") {
            if cache.topAlbums.isEmpty {
                emptyRow("暂无专辑封面数据")
            } else {
                let items = Array(cache.topAlbums.prefix(6))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(items) { album in
                        Color.clear
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(
                                LBArtworkView(
                                    source: album.coverURL,
                                    query: album.artist.isEmpty ? album.release : "\(album.artist) \(album.release)",
                                    kind: .album,
                                    corner: 8,
                                    artist: album.artist,
                                    release: album.release,
                                    track: cache.sampleTrack(for: album),
                                    fallbackTitle: album.release,
                                    fallbackSubtitle: album.artist
                                )
                            )
                    }
                    if items.count < 6 {
                        ForEach(0..<(6 - items.count), id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 8)
                                .fill(LBV2Theme.cardSoft)
                                .aspectRatio(1, contentMode: .fit)
                        }
                    }
                }
            }
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(LBV2Theme.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
    }
}

// MARK: - Top artists / albums / tracks

private struct LBTopArtistsCard: View {
    let cache: LBStatsCache
    @State private var expanded = false

    var body: some View {
        LBCardBox(title: "Top Artists", subtitle: "\(cache.range.englishTitle) · \(cache.topArtists.count) artists") {
            let items = expanded ? cache.topArtists : Array(cache.topArtists.prefix(5))
            VStack(spacing: 10) {
                ForEach(items.indices, id: \.self) { idx in
                    let artist = items[idx]
                    HStack(spacing: 10) {
                        LBArtworkView(source: artist.imageURL, query: artist.name, kind: .artist, corner: 19)
                            .frame(width: 38, height: 38)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artist.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(LBV2Theme.primary)
                                .lineLimit(1)
                            Text("#\(idx + 1)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(LBV2Theme.secondary)
                        }
                        Spacer(minLength: 6)
                        Text("\(artist.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(LBV2Theme.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(LBV2Theme.cardSoft))
                    }
                }
                if cache.topArtists.count > 5 {
                    expandButton(expanded: $expanded)
                }
            }
        }
    }
}

private struct LBTopAlbumsCard: View {
    let cache: LBStatsCache
    @State private var expanded = false

    var body: some View {
        LBCardBox(title: "Top Albums", subtitle: "\(cache.range.englishTitle) · \(cache.topAlbums.count) albums") {
            let items = expanded ? cache.topAlbums : Array(cache.topAlbums.prefix(5))
            VStack(spacing: 10) {
                ForEach(items.indices, id: \.self) { idx in
                    let album = items[idx]
                    HStack(spacing: 10) {
                        LBArtworkView(
                            source: album.coverURL,
                            query: album.artist.isEmpty ? album.release : "\(album.artist) \(album.release)",
                            kind: .album,
                            corner: 8,
                            artist: album.artist,
                            release: album.release,
                            track: cache.sampleTrack(for: album)
                        )
                        .frame(width: 42, height: 42)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.release)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(LBV2Theme.primary)
                                .lineLimit(1)
                            Text(album.artist.isEmpty ? "未知歌手" : album.artist)
                                .font(.system(size: 10))
                                .foregroundColor(LBV2Theme.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        Text("\(album.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(LBV2Theme.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(LBV2Theme.cardSoft))
                    }
                }
                if cache.topAlbums.count > 5 {
                    expandButton(expanded: $expanded)
                }
            }
        }
    }
}

private struct LBTopTracksCard: View {
    let cache: LBStatsCache
    @State private var expanded = false

    var body: some View {
        LBCardBox(title: "Top Tracks", subtitle: "\(cache.range.englishTitle) · \(cache.topRecordings.count) tracks") {
            let items = expanded ? cache.topRecordings : Array(cache.topRecordings.prefix(5))
            VStack(spacing: 10) {
                ForEach(items.indices, id: \.self) { idx in
                    let track = items[idx]
                    HStack(spacing: 10) {
                        LBArtworkView(
                            source: track.coverURL,
                            query: track.artist.isEmpty ? track.track : "\(track.artist) \(track.track)",
                            kind: .track,
                            corner: 8,
                            artist: track.artist,
                            release: track.release,
                            track: track.track
                        )
                        .frame(width: 42, height: 42)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.track)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(LBV2Theme.primary)
                                .lineLimit(1)
                            Text(track.artist.isEmpty ? "未知歌手" : track.artist)
                                .font(.system(size: 10))
                                .foregroundColor(LBV2Theme.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        Text("\(track.count)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(LBV2Theme.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(LBV2Theme.cardSoft))
                    }
                }
                if cache.topRecordings.count > 5 {
                    expandButton(expanded: $expanded)
                }
            }
        }
    }
}

private func expandButton(expanded: Binding<Bool>) -> some View {
    Button {
        withAnimation(.easeInOut(duration: 0.18)) { expanded.wrappedValue.toggle() }
    } label: {
        Text(expanded.wrappedValue ? "收起" : "展开全部")
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(LBV2Theme.accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(LBV2Theme.accent.opacity(0.10)))
    }
    .buttonStyle(.plain)
}

// MARK: - Daily activity heatmap

private struct LBDailyHeatmapCard: View {
    let cache: LBStatsCache
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        LBCardBox(title: "Daily Activity", subtitle: "weekday × hour · \(cache.range.englishTitle)") {
            let maxCount = max(1, cache.weekdayHourCounts.map(\.count).max() ?? 1)
            let weekdayNames = ["一", "二", "三", "四", "五", "六", "日"]
            let cells: [Int: Int] = Dictionary(cache.weekdayHourCounts.map { ($0.weekday * 24 + $0.hour, $0.count) }, uniquingKeysWith: { first, _ in first })
            VStack(spacing: 4) {
                HStack(spacing: 2) {
                    Text("").frame(width: 16)
                    ForEach(0..<24, id: \.self) { h in
                        Text(h % 2 == 0 ? "\(h)" : "")
                            .font(.system(size: 6.5))
                            .foregroundColor(LBV2Theme.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
                ForEach(0..<7, id: \.self) { w in
                    HStack(spacing: 2) {
                        Text(weekdayNames[w])
                            .font(.system(size: 8, weight: .medium))
                            .foregroundColor(LBV2Theme.secondary)
                            .frame(width: 16)
                        ForEach(0..<24, id: \.self) { h in
                            let c = cells[w * 24 + h] ?? 0
                            let ratio = Double(c) / Double(maxCount)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(c == 0 ? LBV2Theme.grid.opacity(0.6) : heatColor(ratio))
                                .frame(maxWidth: .infinity)
                                .aspectRatio(1, contentMode: .fit)
                        }
                    }
                }
                HStack(spacing: 5) {
                    Text("少")
                    ForEach(0..<5, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(i == 0 ? LBV2Theme.grid.opacity(0.6) : heatColor(Double(i) / 4.0))
                            .frame(width: 9, height: 9)
                    }
                    Text("多")
                    Spacer()
                    Text("峰值 \(maxCount) 次")
                }
                .font(.system(size: 8))
                .foregroundColor(LBV2Theme.secondary)
            }
        }
    }

    private func heatColor(_ ratio: Double) -> Color {
        let r = max(0.0, min(1.0, ratio))
        // Low-count cells need a higher opacity floor in dark mode or they
        // sink into the dark card and read as empty cells.
        let floor = colorScheme == .dark ? 0.55 : 0.35
        return Color(red: 0.78 + 0.18 * r, green: 0.34 + 0.38 * r, blue: 0.18 + 0.12 * r)
            .opacity(floor + (1.0 - floor) * r)
    }
}

// MARK: - Artist activity / decade / evolution / genre

private struct LBArtistActivityCard: View {
    let cache: LBStatsCache

    var body: some View {
        LBCardBox(title: "Artist Activity", subtitle: "top artists · \(cache.range.englishTitle)") {
            let items = Array(cache.topArtists.prefix(4))
            if items.isEmpty {
                Text("暂无歌手数据").font(.system(size: 11)).foregroundColor(LBV2Theme.secondary).frame(maxWidth: .infinity).padding(.vertical, 16)
            } else {
                let maxV = max(1, items.map(\.count).max() ?? 1)
                VStack(spacing: 8) {
                    Canvas { context, size in
                        let left: CGFloat = 22
                        let bottom: CGFloat = 22
                        let top: CGFloat = 10
                        let right: CGFloat = 8
                        let plotW = max(1, size.width - left - right)
                        let plotH = max(1, size.height - top - bottom)
                        let steps = 4
                        for i in 0...steps {
                            let y = top + plotH * CGFloat(i) / CGFloat(steps)
                            var line = Path()
                            line.move(to: CGPoint(x: left, y: y))
                            line.addLine(to: CGPoint(x: size.width - right, y: y))
                            context.stroke(line, with: .color(LBV2Theme.grid), lineWidth: 0.6)
                            let v = Int(round(Double(maxV) * Double(steps - i) / Double(steps)))
                            let txt = Text("\(v)").font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                            context.draw(txt, at: CGPoint(x: left - 11, y: y), anchor: .center)
                        }
                        let n = items.count
                        let slot = plotW / CGFloat(n)
                        let barW = min(34.0, slot * 0.58)
                        for (i, item) in items.enumerated() {
                            let h = plotH * CGFloat(item.count) / CGFloat(maxV)
                            let x = left + slot * (CGFloat(i) + 0.5) - barW / 2
                            let rect = CGRect(x: x, y: top + plotH - h, width: barW, height: max(2, h))
                            let path = Path(roundedRect: rect, cornerRadius: 4)
                            let color = LBV2Theme.palette[i % LBV2Theme.palette.count]
                            context.fill(path, with: .linearGradient(
                                Gradient(colors: [color.opacity(0.98), color.opacity(0.42)]),
                                startPoint: CGPoint(x: x, y: top + plotH - h),
                                endPoint: CGPoint(x: x, y: top + plotH)
                            ))
                            let valTxt = Text("\(item.count)").font(.system(size: 8, weight: .semibold)).foregroundColor(LBV2Theme.primary)
                            context.draw(valTxt, at: CGPoint(x: left + slot * (CGFloat(i) + 0.5), y: top + plotH - h - 7), anchor: .center)
                            let short = item.name.count > 6 ? String(item.name.prefix(6)) + "…" : item.name
                            let nameTxt = Text(short).font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                            context.draw(nameTxt, at: CGPoint(x: left + slot * (CGFloat(i) + 0.5), y: size.height - 8), anchor: .center)
                        }
                    }
                    .frame(height: 130)
                    HStack(spacing: 10) {
                        ForEach(items.indices, id: \.self) { i in
                            let item = items[i]
                            HStack(spacing: 4) {
                                LBGenreBadge(index: i, size: 7)
                                Text(item.name).font(.system(size: 9)).foregroundColor(LBV2Theme.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }
}

private struct LBDecadeCard: View {
    let cache: LBStatsCache

    var body: some View {
        LBCardBox(title: "Music By Decade", subtitle: "release decade · \(cache.range.englishTitle)") {
            if cache.decadeCounts.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "calendar").font(.system(size: 18)).foregroundColor(LBV2Theme.secondary)
                    Text("ListenBrainz 记录中暂无发行年代信息")
                        .font(.system(size: 11))
                        .foregroundColor(LBV2Theme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            } else {
                let items = cache.decadeCounts
                let maxV = max(1, items.map(\.count).max() ?? 1)
                VStack(spacing: 8) {
                    Canvas { context, size in
                        let left: CGFloat = 22
                        let bottom: CGFloat = 20
                        let top: CGFloat = 8
                        let right: CGFloat = 8
                        let plotW = max(1, size.width - left - right)
                        let plotH = max(1, size.height - top - bottom)
                        let steps = 3
                        for i in 0...steps {
                            let y = top + plotH * CGFloat(i) / CGFloat(steps)
                            var line = Path()
                            line.move(to: CGPoint(x: left, y: y))
                            line.addLine(to: CGPoint(x: size.width - right, y: y))
                            context.stroke(line, with: .color(LBV2Theme.grid), lineWidth: 0.6)
                            let v = Int(round(Double(maxV) * Double(steps - i) / Double(steps)))
                            let txt = Text("\(v)").font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                            context.draw(txt, at: CGPoint(x: left - 11, y: y), anchor: .center)
                        }
                        let n = items.count
                        let slot = plotW / CGFloat(n)
                        let barW = max(4, min(22, slot * 0.56))
                        for (i, item) in items.enumerated() {
                            let h = plotH * CGFloat(item.count) / CGFloat(maxV)
                            let x = left + slot * (CGFloat(i) + 0.5) - barW / 2
                            let rect = CGRect(x: x, y: top + plotH - h, width: barW, height: max(2, h))
                            context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(LBV2Theme.orange))
                            let valTxt = Text("\(item.count)").font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                            context.draw(valTxt, at: CGPoint(x: left + slot * (CGFloat(i) + 0.5), y: top + plotH - h - 7), anchor: .center)
                            let label = item.decade
                            let txt = Text(label).font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                            context.draw(txt, at: CGPoint(x: left + slot * (CGFloat(i) + 0.5), y: size.height - 8), anchor: .center)
                        }
                    }
                    .frame(height: 125)
                }
            }
        }
    }
}

private struct LBArtistEvolutionCard: View {
    let cache: LBStatsCache

    var body: some View {
        LBCardBox(title: "Artist Evolution", subtitle: "top 5 artists over time") {
            if cache.evolutionSeries.isEmpty || cache.evolutionLabels.isEmpty {
                Text("暂无趋势数据")
                    .font(.system(size: 11))
                    .foregroundColor(LBV2Theme.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
            } else {
                let legendSeries = cache.evolutionSeries
                VStack(spacing: 10) {
                    Canvas { context, size in
                        let left: CGFloat = 8
                        let right: CGFloat = 8
                        let top: CGFloat = 8
                        let bottom: CGFloat = 18
                        let plotW = max(1, size.width - left - right)
                        let plotH = max(1, size.height - top - bottom)
                        let n = cache.evolutionLabels.count
                        let series = cache.evolutionSeries
                        var totals: [Int] = []
                        for x in 0..<n {
                            var total = 0
                            for s in series where x < s.values.count { total += s.values[x] }
                            totals.append(total)
                        }
                        let maxV = max(1, totals.max() ?? 1)
                        for i in 0..<3 {
                            let y = top + plotH * CGFloat(i) / 2
                            var line = Path()
                            line.move(to: CGPoint(x: left, y: y))
                            line.addLine(to: CGPoint(x: size.width - right, y: y))
                            context.stroke(line, with: .color(LBV2Theme.grid), lineWidth: 0.6)
                        }
                        guard n > 0 else { return }
                        var cumulative = Array(repeating: 0.0, count: n)
                        for (si, s) in series.enumerated() {
                            var topPath = Path()
                            var bottomPath = Path()
                            for x in 0..<n {
                                let px = left + plotW * CGFloat(x) / CGFloat(max(1, n - 1))
                                let val = x < s.values.count ? s.values[x] : 0
                                let lower = cumulative[x]
                                let upper = lower + Double(val)
                                let pyUpper = top + plotH - plotH * CGFloat(upper / Double(maxV))
                                let pyLower = top + plotH - plotH * CGFloat(lower / Double(maxV))
                                if x == 0 {
                                    topPath.move(to: CGPoint(x: px, y: pyUpper))
                                    bottomPath.move(to: CGPoint(x: px, y: pyLower))
                                } else {
                                    topPath.addLine(to: CGPoint(x: px, y: pyUpper))
                                    bottomPath.addLine(to: CGPoint(x: px, y: pyLower))
                                }
                                cumulative[x] = upper
                            }
                            let reversed = (0..<n).reversed().map { idx -> CGPoint in
                                let px = left + plotW * CGFloat(idx) / CGFloat(max(1, n - 1))
                                let lower = cumulative[idx] - Double(idx < s.values.count ? s.values[idx] : 0)
                                let pyLower = top + plotH - plotH * CGFloat(lower / Double(maxV))
                                return CGPoint(x: px, y: pyLower)
                            }
                            for pt in reversed { bottomPath.addLine(to: pt) }
                            bottomPath.closeSubpath()
                            let color = LBV2Theme.palette[si % LBV2Theme.palette.count]
                            context.fill(bottomPath, with: .color(color.opacity(0.66)))
                            context.stroke(topPath, with: .color(color), lineWidth: 1.2)
                        }
                        let step = max(1, n / 5)
                        for x in stride(from: 0, to: n, by: step) {
                            let px = left + plotW * CGFloat(x) / CGFloat(max(1, n - 1))
                            let txt = Text(cache.evolutionLabels[x]).font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                            context.draw(txt, at: CGPoint(x: px, y: size.height - 7), anchor: .center)
                        }
                    }
                    .frame(height: 150)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 5) {
                        ForEach(legendSeries.indices, id: \.self) { i in
                            let s = legendSeries[i]
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(LBV2Theme.palette[i % LBV2Theme.palette.count])
                                    .frame(width: 9, height: 9)
                                Text(s.name).font(.system(size: 10)).foregroundColor(LBV2Theme.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct LBGenreActivityCard: View {
    let cache: LBStatsCache

    var body: some View {
        LBCardBox(title: "Genre Activity", subtitle: "\(cache.range.englishTitle) · genres") {
            if cache.genreCounts.isEmpty {
                VStack(spacing: 8) {
                    Circle()
                        .stroke(LBV2Theme.grid, style: StrokeStyle(lineWidth: 14, dash: [3, 3]))
                        .frame(width: 86, height: 86)
                        .overlay(
                            Image(systemName: "sparkles")
                                .font(.system(size: 19))
                                .foregroundColor(LBV2Theme.secondary)
                        )
                    Text("ListenBrainz 记录中暂无流派标签")
                        .font(.system(size: 11))
                        .foregroundColor(LBV2Theme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                let total = max(1, cache.genreCounts.reduce(0) { $0 + $1.count })
                HStack(alignment: .center, spacing: 16) {
                    Canvas { context, size in
                        let center = CGPoint(x: size.width / 2, y: size.height / 2)
                        let radius = min(size.width, size.height) / 2 - 8
                        var start = -Double.pi / 2
                        for (i, g) in cache.genreCounts.enumerated() {
                            let fraction = Double(g.count) / Double(total)
                            let end = start + fraction * Double.pi * 2
                            var p = Path()
                            p.move(to: center)
                            p.addArc(center: center, radius: radius, startAngle: .radians(start), endAngle: .radians(end - 0.02), clockwise: false)
                            p.closeSubpath()
                            context.fill(p, with: .color(LBV2Theme.palette[i % LBV2Theme.palette.count]))
                            start = end
                        }
                        let hole = Path(ellipseIn: CGRect(x: center.x - radius * 0.58, y: center.y - radius * 0.58,
                                                          width: radius * 1.16, height: radius * 1.16))
                        context.fill(hole, with: .color(LBV2Theme.card))
                        let txt = Text("\(cache.genreCounts.count)").font(.system(size: 17, weight: .bold)).foregroundColor(LBV2Theme.primary)
                        context.draw(txt, at: CGPoint(x: center.x, y: center.y - 4), anchor: .center)
                        let sub = Text("流派").font(.system(size: 8)).foregroundColor(LBV2Theme.secondary)
                        context.draw(sub, at: CGPoint(x: center.x, y: center.y + 12), anchor: .center)
                    }
                    .frame(width: 118, height: 118)
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(cache.genreCounts.prefix(5)).indices, id: \.self) { i in
                            let g = Array(cache.genreCounts.prefix(5))[i]
                            HStack(spacing: 6) {
                                LBGenreBadge(index: i, size: 8)
                                Text(g.genre).font(.system(size: 11, weight: .medium)).foregroundColor(LBV2Theme.primary).lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(g.count)").font(.system(size: 10, design: .monospaced)).foregroundColor(LBV2Theme.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Recent listens

private struct LBRecentListensCard: View {
    let cache: LBStatsCache

    var body: some View {
        LBCardBox(title: "Recent Listens", subtitle: "latest scrobbles · \(cache.range.englishTitle)") {
            if cache.recentListens.isEmpty {
                Text("暂无最近收听记录").font(.system(size: 11)).foregroundColor(LBV2Theme.secondary).frame(maxWidth: .infinity).padding(.vertical, 14)
            } else {
                VStack(spacing: 10) {
                    ForEach(cache.recentListens.prefix(8)) { l in
                        HStack(spacing: 10) {
                            LBArtworkView(
                                source: l.coverURL,
                                query: l.release.isEmpty ? "\(l.artist) \(l.track)" : "\(l.artist) \(l.release)",
                                kind: .track,
                                corner: 7,
                                artist: l.artist,
                                release: l.release,
                                track: l.track
                            )
                            .frame(width: 38, height: 38)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l.track.isEmpty ? "未知曲目" : l.track)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(LBV2Theme.primary)
                                    .lineLimit(1)
                                Text(l.artist.isEmpty ? "未知歌手" : l.artist)
                                    .font(.system(size: 10))
                                    .foregroundColor(LBV2Theme.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text(lbListenTime(l.listenedAt))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(LBV2Theme.secondary)
                        }
                    }
                }
            }
        }
    }

    }


