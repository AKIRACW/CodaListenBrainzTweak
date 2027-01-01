//
//  CodaListenBrainzManager.swift
//  CodaListenBrainz — pure Swift runtime manager for Coda (iOS, arm64, iOS 16+).
//
//  Replaces the old Objective-C manager/overlay implementation. Loaded through
//  LC_LOAD_DYLIB; the linker -init symbol CodaLBInit starts the manager after
//  the dynamic library is loaded into CodaIOS.
//

import UIKit
import SwiftUI
import Foundation
import MediaPlayer
import QuartzCore
import ObjectiveC
import Security

let kLBVersion = "2.3.3" // disc spin decoupled from confirmation, explicit-pause anchor guard, review fixes
let kLBClientName = "coda-listenbrainz-tweak"

private let kLBTokenKey = "CodaLBToken"
private let kLBKeychainService = "com.akiracw.codalistenbrainz"
private let kLBKeychainAccount = "listenbrainz-token"
private let kLBUserNameKey = "CodaLBUserName"
private let kLBEnabledKey = "CodaLBEnabled"
private let kLBPlayingNowKey = "CodaLBPlayingNowEnabled"
private let kLBThresholdKey = "CodaLBThresholdPercent"
private let kLBLogEnabledKey = "CodaLBLogEnabled"
private let kLBShowFloatingButtonKey = "CodaLBShowFloatingButton"
private let kLBDragQuickControlsKey = "CodaLBDragQuickControls"
let kLBFloatingMaterialKey = "CodaLBFloatingMaterial"
let kLBFloatingMaterialVinyl = "vinyl"
let kLBFloatingMaterialFrosted = "frosted"
private let kLBPillCenterXKey = "CodaLBPillCenterX"
private let kLBPillCenterYKey = "CodaLBPillCenterY"
private let kLBPendingKey = "CodaLBPendingListens"
private let kLBCurrentTrackKey = "CodaLBCurrentTrackState"
private let kLBPlayingNowRetryInterval: Double = 30.0
private let kLBCurrentTrackRestoreMaxAge: Double = 2.0 * 60.0 * 60.0
private let kLBSwizzleCoalesceInterval: Double = 0.35
private let kLBLogLinesKey = "CodaLBLogLines"

private let kLBLogChangedNotification = "CodaLBLogDidChangeNotification"
private let kLBStateChangedNotification = "CodaLBStateDidChangeNotification"
private let kLBSettingsClosedNotification = "CodaLBSettingsDidCloseNotification"

private let kLBAPIBase = "https://api.listenbrainz.org"
private let kLBMaxLogLines = 300
private let kLBMaxPending = 80
private let kLBThreeFingerMessage = "三指长按：打开 ListenBrainz 设置"

func lbString(_ value: Any?) -> String {
    if let s = value as? String { return s }
    if let n = value as? NSNumber { return n.stringValue }
    return ""
}

func lbDouble(_ value: Any?) -> Double {
    if let n = value as? NSNumber { return n.doubleValue }
    if let s = value as? String { return Double(s) ?? 0.0 }
    return 0.0
}

func lbBool(_ value: Any?) -> Bool {
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.boolValue }
    return false
}

/// Double -> Int without trapping on NaN/Inf/huge network values.
/// Manager-prefixed so it cannot collide with a same-module helper in
/// the Swift UI file. The bound stays well inside Int64 range
/// (Double(Int.max) itself rounds up to 2^63 and would trap).
private func lbManagerIntClamped(_ value: Double) -> Int {
    guard value.isFinite else { return 0 }
    return Int(min(max(value, -9.0e18), 9.0e18))
}

private let lbTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MM-dd HH:mm:ss"
    return f
}()

private func lbTimeStamp() -> String {
    lbTimeFormatter.string(from: Date())
}

// MARK: - Keychain token storage

private func lbKeychainReadToken() -> String? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kLBKeychainService,
        kSecAttrAccount as String: kLBKeychainAccount,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data,
          let token = String(data: data, encoding: .utf8) else { return nil }
    return token
}

@discardableResult
private func lbKeychainSaveToken(_ token: String) -> Bool {
    let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kLBKeychainService,
        kSecAttrAccount as String: kLBKeychainAccount
    ]
    let updateAttrs: [String: Any] = [
        kSecValueData as String: Data(token.utf8),
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    ]
    // Update in place first: the old delete-then-add lost the previous
    // token whenever the add failed.
    let updateStatus = SecItemUpdate(base as CFDictionary, updateAttrs as CFDictionary)
    if updateStatus == errSecSuccess { return true }
    var attrs = base
    attrs[kSecValueData as String] = Data(token.utf8)
    attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    if updateStatus == errSecItemNotFound {
        let addStatus = SecItemAdd(attrs as CFDictionary, nil)
        if addStatus != errSecSuccess {
            NSLog("[CodaLB] Keychain SecItemAdd failed: OSStatus \(addStatus)")
        }
        return addStatus == errSecSuccess
    }
    // Update failed for another reason: last resort is delete + add so
    // the new token can still land (the caller falls back to plaintext
    // storage with a UI warning if this also fails).
    NSLog("[CodaLB] Keychain SecItemUpdate failed: OSStatus \(updateStatus); retrying delete+add")
    let deleteStatus = SecItemDelete(base as CFDictionary)
    if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
        NSLog("[CodaLB] Keychain SecItemDelete (save retry) failed: OSStatus \(deleteStatus)")
    }
    let addStatus = SecItemAdd(attrs as CFDictionary, nil)
    if addStatus != errSecSuccess {
        NSLog("[CodaLB] Keychain SecItemAdd (save retry) failed: OSStatus \(addStatus)")
    }
    return addStatus == errSecSuccess
}

/// Returns the raw OSStatus so callers can surface a failed delete
/// (errSecItemNotFound counts as already-deleted for the caller).
@discardableResult
private func lbKeychainDeleteToken() -> OSStatus {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kLBKeychainService,
        kSecAttrAccount as String: kLBKeychainAccount
    ]
    let status = SecItemDelete(query as CFDictionary)
    if status != errSecSuccess && status != errSecItemNotFound {
        NSLog("[CodaLB] Keychain SecItemDelete failed: OSStatus \(status)")
    }
    return status
}

private func lbNow() -> Double {
    Date().timeIntervalSince1970
}

private final class LBTrackState {
    var title = ""
    var artist = ""
    var album = ""
    var lastRawTitle = ""
    var lastLoggedLyricTitle = ""
    var lastLoggedArtistCorrection = ""
    var lastLoggedAlbumCorrection = ""
    var duration: Double = 0
    var lastElapsed: Double = 0
    var lastObservedAt: Double = 0
    var lastRate: Double = 0
    var lastProgressAt: Double = 0
    var lastAdvanceAt: Double = 0
    var listenedSeconds: Double = 0
    /// 首次检测到曲目的墙钟与进度：确认迟到（rate=0 / NowPlaying 信息长时间
    /// 不刷新）时据此判断进度增量是真播放还是 seek，并补计已听。
    var firstSeenAt: Double = 0
    var firstElapsed: Double = 0
    /// 进度锚点：上次进度发生变化的采样点。进度冻结后跳变时，用锚点以来
    /// 的墙钟与进度增量对账，区分信息陈旧（增量≈墙钟）与 seek（增量≫墙钟）。
    var progressAnchorAt: Double = 0
    var progressAnchorElapsed: Double = 0
    var creditedSinceAnchor: Double = 0
    /// rate=0 但进度在推进时推断的播放状态（Coda 有时不报 rate）。
    var progressPlaying = false
    /// 观测到 rate 由 >0.05 跌到 ≤0.05 的明确暂停。置位期间唱片立即
    /// 停转（不等 lastAdvanceAt 窗口过期）、锚点随 tick 前移使暂停墙钟
    /// 不进入补计对账；rate 恢复 >0.05 或 elapsed 与墙钟相称地推进
    /// （rate=0 真实播放）时清除。rate 恒 0 从未观测到跃迁时不置位，
    /// 保留进度陈旧跳变的补计主路径。
    var explicitPaused = false
    /// 本曲目是否曾观测到 rate >0.05（区分明确暂停与 rate 恒 0）。
    var everRatePlaying = false
    var startedAt: Double = 0
    /// 插件实际确认开始播放的时刻；listened_at 以此为准（见 maybeSubmitCurrentTrack）。
    var confirmedAt: Double = 0
    var lastPlayingNowAttemptAt: Double = 0
    var listenedAt: Int = 0
    var confirmed = false
    var playingNowSent = false
    var submitted = false
    var missingTokenLogged = false
    /// Cover supplied by Coda through NowPlaying (MPMediaItemPropertyArtwork);
    /// most reliable floating-ball source, often arrives seconds after the
    /// track change, so it is kept here and applied whenever it shows up.
    var artworkImage: UIImage?
}

// MARK: - Floating spinning record (vinyl / transparent glass)


/// Programmatically generated disc-surface textures (420x420 PNG, center
/// punched out for the cover label), embedded as base64 because the dylib
/// ships without a resource bundle. The textures carry grooves / track
/// bands / micro-noise only -- no directional highlight; highlights are
/// drawn in code by the fixed-light radial highlight overlay outside the
/// rotator, so the disc spins under a stationary light source. The glass
/// texture is white with the groove detail in its alpha channel and is
/// tinted with the cover's dominant color at runtime. If decoding ever
/// fails, the code-drawn surfaces underneath remain as fallback.
private enum LBDiscTexture {
    static let black: UIImage? = decode(blackChunks)
    static let glass: UIImage? = decode(glassChunks)

    private static func decode(_ chunks: [String]) -> UIImage? {
        guard let data = Data(base64Encoded: chunks.joined()) else { return nil }
        // 420px over the 60pt control == @7x, crisp on Retina.
        return UIImage(data: data, scale: 7.0)
    }

    private static let blackChunks: [String] = [
        "iVBORw0KGgoAAAANSUhEUgAAAaQAAAGkCAMAAABJkqEHAAADAFBMVEUAAAASERIMCwwkJCYKCQoKCgoMDA0KCQoLCwsKCgsREBEU",
        "FRQQEBEQEBEQEBERERAQEBAeHiAgHyAAACcoKCgAKgAqKgAfICEzMwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADcPwI4AAABAHRSTlMA/v79",
        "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",
        "RK5CYII="
    ]

    private static let glassChunks: [String] = [
        "iVBORw0KGgoAAAANSUhEUgAAAaQAAAGkCAMAAABJkqEHAAADAFBMVEUAAAD+/v7///////////////////////8AAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABri0ChAAABAHRSTlMAcVcG",
        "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",
        "QmCC"
    ]
}

private final class LBVinylSurfaceView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Dynamic colors are resolved at draw time; redraw when the system
    // appearance flips while the ball is on screen.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = side / 2.0
        let boundsRect = CGRect(x: center.x - radius, y: center.y - radius,
                                width: radius * 2.0, height: radius * 2.0)
        let circle = UIBezierPath(ovalIn: boundsRect)
        let space = CGColorSpaceCreateDeviceRGB()

        ctx.saveGState()
        circle.addClip()

        // Glossy black vinyl base with a slightly lighter, glass-like outer rim.
        let baseColors = [
            UIColor(white: 0.20, alpha: 1.0).cgColor,
            UIColor(white: 0.105, alpha: 1.0).cgColor,
            UIColor(white: 0.040, alpha: 1.0).cgColor,
            UIColor(white: 0.105, alpha: 1.0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: space, colors: baseColors,
                                 locations: [0.0, 0.36, 0.80, 1.0]) {
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: radius * 0.28,
                                   endCenter: center, endRadius: radius,
                                   options: [.drawsAfterEndLocation])
        }

        let edgeColors = [
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: 0.11).cgColor,
            UIColor(white: 1.0, alpha: 0.02).cgColor
        ] as CFArray
        if let edgeGrad = CGGradient(colorsSpace: space, colors: edgeColors,
                                     locations: [0.0, 0.58, 1.0]) {
            ctx.drawRadialGradient(edgeGrad, startCenter: center, startRadius: radius * 0.78,
                                   endCenter: center, endRadius: radius, options: [])
        }

        // Fine, dense concentric grooves with subtle track-separator bands.
        let grooveCount = 76
        for i in 0..<grooveCount {
            let t = CGFloat(i) / CGFloat(max(1, grooveCount - 1))
            let r = radius * (0.615 + 0.352 * t)
            let ring = UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r,
                                                   width: r * 2.0, height: r * 2.0))
            let isBand = i % 13 == 0
            if isBand {
                ring.lineWidth = 0.85
                UIColor(white: 1.0, alpha: 0.16).setStroke()
            } else if i % 3 == 2 {
                ring.lineWidth = 0.32
                UIColor(white: 0.0, alpha: 0.34).setStroke()
            } else {
                ring.lineWidth = 0.34
                UIColor(white: 1.0, alpha: i % 2 == 0 ? 0.10 : 0.045).setStroke()
            }
            ring.stroke()
        }

        let innerHalo = UIBezierPath(ovalIn: CGRect(x: center.x - radius * 0.605,
                                                    y: center.y - radius * 0.605,
                                                    width: radius * 1.21, height: radius * 1.21))
        innerHalo.lineWidth = 1.0
        UIColor(white: 1.0, alpha: 0.13).setStroke()
        innerHalo.stroke()

        // Crisp rim reflections keep the 60pt disc readable.
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.34).cgColor)
        ctx.setLineWidth(0.9)
        ctx.addArc(center: center, radius: radius - 1.0,
                   startAngle: -CGFloat.pi * 0.89, endAngle: -CGFloat.pi * 0.61, clockwise: false)
        ctx.strokePath()
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.14).cgColor)
        ctx.setLineWidth(0.7)
        ctx.addArc(center: center, radius: radius - 1.0,
                   startAngle: CGFloat.pi * 0.12, endAngle: CGFloat.pi * 0.37, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()

        let rim = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.55, dy: 0.55))
        rim.lineWidth = 1.1
        UIColor(white: 1.0, alpha: 0.24).setStroke()
        rim.stroke()
        ctx.restoreGState()
    }

}

/// Transparent colored-vinyl ("glass") disc surface: a translucent tinted
/// platter (tint sampled from the current cover) with fine grooves, so the
/// interface underneath shows through like the reference clear record.
private final class LBFrostedDiscRingsView: UIView {
    var tint: UIColor = UIColor(red: 0.96, green: 0.55, blue: 0.16, alpha: 1.0) {
        didSet { if tint != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Dynamic colors are resolved at draw time; redraw when the system
    // appearance flips while the ball is on screen.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = side / 2.0
        let circle = UIBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                 width: radius * 2.0, height: radius * 2.0))

        ctx.saveGState()
        circle.addClip()
        // Translucent tinted platter: denser toward the label and the rim
        // (edge light), clearer mid-groove so the UI beneath shows through.
        let dark0 = traitCollection.userInterfaceStyle == .dark
        let baseAlpha: CGFloat = dark0 ? 0.52 : 0.46
        let washColors = [
            tint.withAlphaComponent(baseAlpha + 0.14).cgColor,
            tint.withAlphaComponent(baseAlpha - 0.10).cgColor,
            tint.withAlphaComponent(baseAlpha + 0.04).cgColor,
            tint.withAlphaComponent(baseAlpha + 0.20).cgColor
        ] as CFArray
        if let wash = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: washColors, locations: [0.0, 0.45, 0.82, 1.0]) {
            ctx.drawRadialGradient(wash, startCenter: center, startRadius: radius * 0.20,
                                   endCenter: center, endRadius: radius,
                                   options: [.drawsAfterEndLocation])
        }

        let dark = traitCollection.userInterfaceStyle == .dark
        // White ring strokes vanish on the light material over light Coda
        // surfaces; use dark strokes in light mode.
        let ringStroke: (CGFloat) -> UIColor = { alpha in
            dark ? UIColor(white: 1.0, alpha: alpha)
                 : UIColor(white: 0.0, alpha: alpha * 0.72)
        }
        let count = 72
        for i in 0..<count {
            let t = CGFloat(i) / CGFloat(max(1, count - 1))
            let r = radius * (0.615 + 0.34 * t)
            let ring = UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r,
                                                   width: r * 2.0, height: r * 2.0))
            if i % 12 == 0 {
                ring.lineWidth = 0.72
                ringStroke(0.25).setStroke()
            } else {
                ring.lineWidth = 0.40
                ringStroke(i % 2 == 0 ? 0.13 : 0.055).setStroke()
            }
            ring.stroke()
        }

        ctx.restoreGState()

        let rim = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.55, dy: 0.55))
        rim.lineWidth = 1.1
        ringStroke(0.42).setStroke()
        rim.stroke()
        let inner = UIBezierPath(ovalIn: CGRect(x: center.x - radius * 0.605,
                                                y: center.y - radius * 0.605,
                                                width: radius * 1.21, height: radius * 1.21))
        inner.lineWidth = 1.0
        ringStroke(0.24).setStroke()
        inner.stroke()
    }
}

private final class LBDiscPlaceholderView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Dynamic colors are resolved at draw time; redraw when the system
    // appearance flips while the ball is on screen.
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = side / 2.0
        let circle = UIBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                 width: radius * 2.0, height: radius * 2.0))
        ctx.saveGState()
        circle.addClip()
        let colors = [
            UIColor(red: 0.93, green: 0.35, blue: 0.42, alpha: 1.0).cgColor,
            UIColor(red: 0.52, green: 0.24, blue: 0.58, alpha: 1.0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: center.x - radius, y: center.y - radius),
                                   end: CGPoint(x: center.x + radius, y: center.y + radius), options: [])
        }
        ctx.restoreGState()
        let cfg = UIImage.SymbolConfiguration(pointSize: side * 0.40, weight: .semibold)
        if let note = UIImage(systemName: "music.note", withConfiguration: cfg)?
            .withTintColor(UIColor(white: 1.0, alpha: 0.94), renderingMode: .alwaysOriginal) {
            let size = note.size
            note.draw(in: CGRect(x: center.x - size.width / 2.0,
                                 y: center.y - size.height / 2.0,
                                 width: size.width, height: size.height))
        }
    }
}

/// Fixed-light radial highlight: two opposite wedge sectors whose apex
/// points at the disc center and which fan outward (strong upper-right,
/// weaker lower-left), like groove reflections on a real record. Kept
/// outside the rotator so the highlight stays put while the disc spins.
private final class LBDiscHighlightView: UIView {
    /// Peak alpha of the upper-right wedge; the lower-left wedge is
    /// proportionally weaker. Glass uses a slightly softer peak.
    var peakAlpha: CGFloat = 0.30 {
        didSet { if peakAlpha != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = side / 2.0
        let axis = -CGFloat.pi / 4.0 // upper-right / lower-left
        let sigma: CGFloat = 0.42
        // Radial bands (fractions of disc radius) with the fade profile:
        // in from the cover edge, out at the rim, growing with radius.
        let bands: [(CGFloat, CGFloat)] = [(0.58, 0.66), (0.66, 0.74), (0.74, 0.82),
                                           (0.82, 0.90), (0.90, 0.96), (0.96, 1.0)]
        let step = CGFloat.pi / 90.0 // 2 degrees
        var angle: CGFloat = 0
        while angle < CGFloat.pi * 2.0 {
            let mid = angle + step / 2.0
            func wedgeAlpha(_ wedgeAxis: CGFloat, _ peak: CGFloat) -> CGFloat {
                var d = mid - wedgeAxis
                while d > CGFloat.pi { d -= CGFloat.pi * 2.0 }
                while d < -CGFloat.pi { d += CGFloat.pi * 2.0 }
                return peak * exp(-(d / sigma) * (d / sigma))
            }
            let angular = wedgeAlpha(axis, peakAlpha)
                + wedgeAlpha(axis + CGFloat.pi, peakAlpha * 0.22 / 0.30)
            if angular > 0.004 {
                for (r0, r1) in bands {
                    let rm = (r0 + r1) / 2.0
                    let fadeIn = min(1.0, max(0.0, (rm - 0.58) / 0.10))
                    let fadeOut = min(1.0, max(0.0, (0.995 - rm) / 0.03))
                    let alpha = angular * fadeIn * fadeOut * (0.55 + 0.45 * rm)
                    if alpha <= 0.004 { continue }
                    let path = UIBezierPath()
                    path.addArc(withCenter: center, radius: radius * r1,
                                startAngle: angle, endAngle: angle + step, clockwise: true)
                    path.addArc(withCenter: center, radius: radius * r0,
                                startAngle: angle + step, endAngle: angle, clockwise: false)
                    path.close()
                    UIColor(white: 1.0, alpha: alpha).setFill()
                    path.fill()
                }
            }
            angle += step
        }
        _ = ctx
    }
}

// MARK: - Playback quick control (Coda PlayerService via symbol lookup)
//
// The drag quick buttons drive Coda's own player. CodaCore.PlayerService
// is not linked or exported, so its shared-instance storage and methods
// are resolved at runtime from the main executable's Mach-O symbol table
// (LC_SYMTAB in __LINKEDIT). Mangled Swift names are stable across
// builds; advanceToNext is file-private and carries a per-file hash, so
// it is matched by shape (prefix + "advanceToNext" + userInitiated
// suffix, closures excluded). Every resolved address is validated
// against its segment (methods/metadata in __TEXT, shared storage in
// __DATA/__DATA_CONST) and the singleton's type metadata is checked
// against the PlayerService metadata accessor before any call. There is
// deliberately NO hard-coded address fallback: if resolution or
// validation fails, the buttons still show but releasing on one only
// logs that control is unavailable -- never a guessed jump.
//
// Swift methods take self in x20, not x0, so calls go through the
// LBSWCallVoid/LBSWCallBool assembly trampolines (CodaLBInit.s).

enum LBQuickAction {
    case previous
    case next
    case togglePlayPause

    var logName: String {
        switch self {
        case .previous: return "上一曲"
        case .next: return "下一曲"
        case .togglePlayPause: return "播放/暂停"
        }
    }
}

@_silgen_name("LBSWCallVoid")
private func lbSWCallVoid(_ fn: UInt, _ selfPtr: UnsafeMutableRawPointer)
@_silgen_name("LBSWCallBool")
private func lbSWCallBool(_ fn: UInt, _ selfPtr: UnsafeMutableRawPointer, _ arg: Int)
@_silgen_name("LBSWGetBool")
private func lbSWGetBool(_ fn: UInt, _ selfPtr: UnsafeMutableRawPointer) -> Int
@_silgen_name("_dyld_image_count")
private func lbDyldImageCount() -> UInt32
@_silgen_name("_dyld_get_image_name")
private func lbDyldImageName(_ index: UInt32) -> UnsafePointer<CChar>?
@_silgen_name("_dyld_get_image_header")
private func lbDyldImageHeader(_ index: UInt32) -> UnsafeRawPointer?
@_silgen_name("_dyld_get_image_vmaddr_slide")
private func lbDyldImageSlide(_ index: UInt32) -> Int

private enum LBPlayerControl {
    private static var resolved = false
    private static var available = false
    private static var failReason = ""
    private static var storageAddr: UInt = 0
    private static var toggleAddr: UInt = 0
    private static var previousAddr: UInt = 0
    private static var nextAddr: UInt = 0
    private static var nextUnavailableReason = ""
    private static var metadataAddr: UInt = 0
    private static var showNowPlayingAddr: UInt = 0
    private static var showNowPlayingLogged = false
    private static var imageDesc = "?"

    private static let sharedSymbol = "_$s8CodaCore13PlayerServiceC6sharedACvpZ"
    private static let toggleSymbol = "_$s8CodaCore13PlayerServiceC15togglePlayPauseyyF"
    private static let previousSymbol = "_$s8CodaCore13PlayerServiceC8previousyyF"
    private static let metadataSymbol = "_$s8CodaCore13PlayerServiceCMa"
    private static let showNowPlayingSymbol = "_$s8CodaCore13PlayerServiceC14showNowPlayingSbvg"
    private static let nextPrefix = "_$s8CodaCore13PlayerServiceC"
    private static let nextSuffix = "13userInitiatedySb_tF"

    // Little-endian field readers (arm64 Mach-O), byte-wise so alignment
    // of the mapped tables never matters.
    private static func u32(_ p: UnsafeRawPointer, _ off: Int) -> UInt32 {
        let b = p.advanced(by: off).assumingMemoryBound(to: UInt8.self)
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }
    private static func u64(_ p: UnsafeRawPointer, _ off: Int) -> UInt64 {
        UInt64(u32(p, off)) | UInt64(u32(p, off + 4)) << 32
    }

    private struct Segment {
        var name: String
        var vmaddr: UInt64
        var vmsize: UInt64
        var fileoff: UInt64
        var filesize: UInt64
    }

    private struct ImageInfo {
        var header: UnsafeRawPointer
        var slide: UInt64
        var segments: [Segment]
        var symoff: UInt32
        var nsyms: UInt32
        var stroff: UInt32
        var strsize: UInt32

        func pointer(forFileOffset off: UInt32) -> UnsafeRawPointer? {
            for seg in segments where UInt64(off) >= seg.fileoff && UInt64(off) < seg.fileoff + seg.filesize {
                let addr = seg.vmaddr + (UInt64(off) - seg.fileoff) + slide
                return UnsafeRawPointer(bitPattern: UInt(addr))
            }
            return nil
        }
        func range(ofSegment name: String) -> (UInt, UInt)? {
            for seg in segments where seg.name == name {
                return (UInt(seg.vmaddr + slide), UInt(seg.vmaddr + seg.vmsize + slide))
            }
            return nil
        }
        func isInText(_ addr: UInt) -> Bool {
            guard let r = range(ofSegment: "__TEXT") else { return false }
            return addr >= r.0 && addr < r.1
        }
        func isInData(_ addr: UInt) -> Bool {
            for name in ["__DATA", "__DATA_CONST"] {
                if let r = range(ofSegment: name), addr >= r.0 && addr < r.1 { return true }
            }
            return false
        }
    }

    /// The Coda executable image: normally image 0, but under container
    /// loaders the guest app is a later image, so scan by path first.
    private static func codaImageIndex() -> UInt32 {
        let count = lbDyldImageCount()
        for i in 0..<count {
            guard let namePtr = lbDyldImageName(i) else { continue }
            let path = String(cString: namePtr)
            let base = (path as NSString).lastPathComponent
            if base == "CodaIOS" || path.contains("CodaIOS.app") {
                imageDesc = "\(base)#\(i)"
                return i
            }
        }
        if let namePtr = lbDyldImageName(0) {
            imageDesc = "\((String(cString: namePtr) as NSString).lastPathComponent)#0(fb)"
        }
        return 0
    }

    private static func parseImage() -> ImageInfo? {
        let index = codaImageIndex()
        guard let header = lbDyldImageHeader(index) else { return nil }
        guard u32(header, 0) == 0xFEED_FACF else { return nil } // MH_MAGIC_64
        let ncmds = u32(header, 16)
        guard ncmds > 0, ncmds < 512 else { return nil }
        var segments: [Segment] = []
        var symtab: (UInt32, UInt32, UInt32, UInt32)?
        var cursor = header.advanced(by: 32) // sizeof(mach_header_64)
        for _ in 0..<ncmds {
            let cmd = u32(cursor, 0)
            let cmdsize = u32(cursor, 4)
            guard cmdsize >= 8, cmdsize < 1_000_000 else { return nil }
            if cmd == 0x19 { // LC_SEGMENT_64
                var nameBytes: [UInt8] = []
                let namePtr = cursor.advanced(by: 8).assumingMemoryBound(to: UInt8.self)
                for j in 0..<16 where namePtr[j] != 0 { nameBytes.append(namePtr[j]) }
                segments.append(Segment(
                    name: String(decoding: nameBytes, as: UTF8.self),
                    vmaddr: u64(cursor, 24), vmsize: u64(cursor, 32),
                    fileoff: u64(cursor, 40), filesize: u64(cursor, 48)))
            } else if cmd == 0x2 { // LC_SYMTAB
                symtab = (u32(cursor, 8), u32(cursor, 12), u32(cursor, 16), u32(cursor, 20))
            }
            cursor = cursor.advanced(by: Int(cmdsize))
        }
        guard let st = symtab, st.1 > 0, !segments.isEmpty else { return nil }
        return ImageInfo(header: header,
                         slide: UInt64(bitPattern: Int64(lbDyldImageSlide(index))),
                         segments: segments,
                         symoff: st.0, nsyms: st.1, stroff: st.2, strsize: st.3)
    }

    /// Walk the symbol table once, collecting every address we need.
    /// advanceToNext candidates are all collected (name + address) so
    /// the caller can require exactly one instead of taking the first.
    private static func lookupSymbols(in image: ImageInfo)
        -> (found: [String: UInt], nextCandidates: [(name: String, addr: UInt)]) {
        guard let symbols = image.pointer(forFileOffset: image.symoff),
              let strings = image.pointer(forFileOffset: image.stroff) else { return ([:], []) }
        let exact: Set<String> = [sharedSymbol, toggleSymbol, previousSymbol, metadataSymbol, showNowPlayingSymbol]
        var found: [String: UInt] = [:]
        var nextCandidates: [(name: String, addr: UInt)] = []
        let strBase = strings.assumingMemoryBound(to: UInt8.self)
        for i in 0..<image.nsyms {
            let nl = symbols.advanced(by: Int(i) * 16) // sizeof(nlist_64)
            let strx = u32(nl, 0)
            let sect = nl.advanced(by: 5).assumingMemoryBound(to: UInt8.self)[0]
            let value = u64(nl, 8)
            guard strx > 0, strx < image.strsize, sect != 0, value != 0 else { continue }
            // Bounded C-string read from the string table.
            var bytes: [UInt8] = []
            var j = Int(strx)
            while j < Int(image.strsize) {
                let c = strBase[j]
                if c == 0 { break }
                bytes.append(c)
                j += 1
                if bytes.count > 512 { break }
            }
            guard bytes.count <= 512 else { continue }
            let name = String(decoding: bytes, as: UTF8.self)
            let addr = UInt(value + image.slide)
            if exact.contains(name), found[name] == nil {
                found[name] = addr
            } else if name.hasPrefix(nextPrefix),
                      // Length-prefixed anchor: advanceToNextTrack etc.
                      // (a longer name containing the substring) no longer match.
                      name.contains("13advanceToNext"),
                      name.hasSuffix(nextSuffix),
                      !name.contains("acfU"), // closure, not the method
                      image.isInText(addr) {
                nextCandidates.append((name: name, addr: addr))
            }
            // No early break: uniqueness requires scanning every symbol.
        }
        return (found, nextCandidates)
    }

    @discardableResult
    static func resolve(log: (String) -> Void) -> Bool {
        if resolved { return available }
        resolved = true
        guard let image = parseImage() else {
            failReason = "no-symtab"
            log("播放控制符号解析失败（\(failReason)，镜像 \(imageDesc)）：快捷按钮松开将不触发")
            return false
        }
        let lookup = lookupSymbols(in: image)
        let found = lookup.found
        let storage = found[sharedSymbol] ?? 0
        let toggle = found[toggleSymbol] ?? 0
        let previous = found[previousSymbol] ?? 0
        // advanceToNext is shape-matched, so it is only trusted when
        // exactly one candidate exists; otherwise next is disabled
        // alone and the other controls keep working.
        let nextCandidates = lookup.nextCandidates
        var next: UInt = 0
        if nextCandidates.count == 1 {
            next = nextCandidates[0].addr
        } else if nextCandidates.isEmpty {
            nextUnavailableReason = "no-next"
        } else {
            nextUnavailableReason = "next-ambiguous(\(nextCandidates.count))"
            log("advanceToNext 候选不唯一（\(nextCandidates.count) 个），已禁用下一曲："
                + nextCandidates.map { $0.name }.joined(separator: ", "))
        }
        let metadata = found[metadataSymbol] ?? 0
        let showNP = found[showNowPlayingSymbol] ?? 0
        // Keep individually segment-validated addresses: the
        // showNowPlaying getter (disc slide-hide) and the quick
        // controls degrade independently of each other.
        if storage != 0, image.isInData(storage) { storageAddr = storage }
        if metadata != 0, image.isInText(metadata) { metadataAddr = metadata }
        if showNP != 0, image.isInText(showNP) { showNowPlayingAddr = showNP }
        if storage == 0 { failReason = "no-shared" }
        else if toggle == 0 { failReason = "no-toggle" }
        else if previous == 0 { failReason = "no-previous" }
        else if metadata == 0 { failReason = "no-metadata" }
        else if !image.isInData(storage) || !image.isInText(toggle) ||
                !image.isInText(previous) ||
                (next != 0 && !image.isInText(next)) ||
                !image.isInText(metadata) { failReason = "segment-check" }
        guard failReason.isEmpty else {
            log("播放控制符号解析失败（\(failReason)，镜像 \(imageDesc)）：快捷按钮松开将不触发")
            return false
        }
        toggleAddr = toggle
        previousAddr = previous
        nextAddr = next
        available = true
        if nextAddr != 0 {
            log("播放控制符号解析成功（镜像 \(imageDesc)）：上一曲/下一曲/播放暂停可用")
        } else {
            log("播放控制符号解析成功（镜像 \(imageDesc)）：上一曲/播放暂停可用，下一曲不可用（\(nextUnavailableReason)）")
        }
        return true
    }

    /// The shared PlayerService instance, verified against its type
    /// metadata. Returns nil (never a guessed pointer) on any mismatch.
    private static func verifiedInstance() -> UnsafeMutableRawPointer? {
        guard storageAddr != 0, metadataAddr != 0,
              let storagePtr = UnsafeRawPointer(bitPattern: storageAddr) else { return nil }
        let raw = storagePtr.load(as: UnsafeMutableRawPointer?.self)
        guard let instance = raw else { return nil }
        let p = UInt(bitPattern: instance)
        guard p & 0xF == 0, p >= 0x1_0000_0000 else { return nil }
        typealias MetadataAccessor = @convention(c) (Int) -> UnsafeMutableRawPointer?
        let accessor = unsafeBitCast(metadataAddr, to: MetadataAccessor.self)
        guard let expected = accessor(0) else { return nil }
        let at0 = UnsafeRawPointer(instance).load(as: UnsafeMutableRawPointer?.self)
        let at8 = UnsafeRawPointer(instance).advanced(by: 8).load(as: UnsafeMutableRawPointer?.self)
        guard at0 == expected || at8 == expected else { return nil }
        return instance
    }

    static func perform(_ action: LBQuickAction, log: (String) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard resolve(log: log) else {
            log("快捷控制「\(action.logName)」未触发：播放控制不可用（\(failReason)）")
            return
        }
        guard let instance = verifiedInstance() else {
            log("快捷控制「\(action.logName)」未触发：PlayerService 实例校验失败")
            return
        }
        switch action {
        case .previous:
            lbSWCallVoid(previousAddr, instance)
        case .togglePlayPause:
            lbSWCallVoid(toggleAddr, instance)
        case .next:
            guard nextAddr != 0 else {
                log("快捷控制「下一曲」未触发：advanceToNext 不可用（\(nextUnavailableReason)）")
                return
            }
            lbSWCallBool(nextAddr, instance, 1) // userInitiated: true
        }
        log("快捷控制已触发：\(action.logName)")
    }

    /// Coda's Now Playing page visibility (PlayerService.showNowPlaying).
    /// nil when the symbol/instance cannot be resolved or verified --
    /// callers must then leave the disc alone rather than guess-hide it.
    static func showNowPlaying(log: (String) -> Void) -> Bool? {
        dispatchPrecondition(condition: .onQueue(.main))
        _ = resolve(log: log)
        guard showNowPlayingAddr != 0 else {
            if !showNowPlayingLogged {
                showNowPlayingLogged = true
                log("showNowPlaying 符号不可用（\(failReason.isEmpty ? "no-showNowPlaying" : failReason)）：进入正在播放页不隐藏唱片")
            }
            return nil
        }
        guard let instance = verifiedInstance() else {
            if !showNowPlayingLogged {
                showNowPlayingLogged = true
                log("showNowPlaying 读取失败：PlayerService 实例校验未通过，不隐藏唱片")
            }
            return nil
        }
        return lbSWGetBool(showNowPlayingAddr, instance) != 0
    }
}

/// One circular glass quick-action button shown around the disc while
/// dragging. Purely decorative hit target: the disc's pan gesture does
/// the tracking, these views never receive touches themselves.
/// iOS 26+ uses the system Liquid Glass effect (UIGlassEffect, created
/// dynamically so building against an older SDK still works); older
/// systems fall back to a systemMaterial blur.
private final class LBQuickActionView: UIView {
    static let diameter: CGFloat = 38.0
    let action: LBQuickAction
    private let effectView: UIVisualEffectView
    /// The UIGlassEffect instance when running on iOS 26+, kept so the
    /// highlight tint can be adjusted. Nil on the blur fallback.
    private let glassEffect: NSObject?
    private let iconView = UIImageView()
    private(set) var highlighted = false

    init(action: LBQuickAction, symbol: String, label: String) {
        self.action = action
        // UIGlassEffect is iOS 26+ and absent from older SDKs, so resolve
        // it by name at runtime instead of referencing the type directly.
        var glass: NSObject? = nil
        if #available(iOS 26.0, *),
           let cls = NSClassFromString("UIGlassEffect") as? NSObject.Type {
            let effect = cls.init()
            if effect.responds(to: NSSelectorFromString("setIsInteractive:")) {
                effect.setValue(true, forKey: "isInteractive")
            }
            glass = effect
        }
        glassEffect = glass
        effectView = UIVisualEffectView(effect: (glass as? UIVisualEffect)
                                        ?? UIBlurEffect(style: .systemMaterial))
        super.init(frame: CGRect(x: 0, y: 0,
                                 width: Self.diameter, height: Self.diameter))
        isUserInteractionEnabled = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)
        effectView.frame = bounds
        effectView.clipsToBounds = true
        effectView.layer.cornerRadius = Self.diameter / 2.0
        effectView.layer.cornerCurve = .circular
        if glass == nil {
            // Liquid Glass draws its own edge highlight; the blur
            // fallback needs a hairline to read as a button.
            effectView.layer.borderWidth = 1
        }
        addSubview(effectView)
        iconView.image = UIImage(systemName: symbol,
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        iconView.contentMode = .center
        iconView.frame = bounds
        addSubview(iconView)
        accessibilityLabel = label
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setHighlighted(_ value: Bool) {
        guard value != highlighted else { return }
        highlighted = value
        UIView.animate(withDuration: 0.15, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState]) {
            self.transform = value ? CGAffineTransform(scaleX: 1.15, y: 1.15) : .identity
            self.applyStyle()
        }
    }

    private func applyStyle() {
        let accent = UIColor(red: 0.96, green: 0.55, blue: 0.16, alpha: 1.0)
        if let glass = glassEffect {
            if glass.responds(to: NSSelectorFromString("setTintColor:")) {
                glass.setValue(highlighted ? accent.withAlphaComponent(0.55) : nil,
                               forKey: "tintColor")
            }
        } else {
            effectView.contentView.backgroundColor = highlighted ? accent : UIColor.clear
            effectView.layer.borderColor = (highlighted
                ? UIColor.white.withAlphaComponent(0.85)
                : UIColor.white.withAlphaComponent(0.45)).cgColor
        }
        iconView.tintColor = highlighted ? .white : .label
    }
}

private final class LBFloatingButton: UIButton, UIGestureRecognizerDelegate {
    static let diameter: CGFloat = 60.0
    private static let spinDuration: CFTimeInterval = 7.0
    private static let spinAnimationKey = "lb.disc.spin"

    var onTap: (() -> Void)?
    var onMoved: ((CGPoint) -> Void)?
    var quickControlsEnabled: (() -> Bool)?
    var onQuickButtonsShown: (() -> Void)?
    var onQuickAction: ((LBQuickAction) -> Void)?

    private let pan = UIPanGestureRecognizer()
    private var dragStartCenter: CGPoint = .zero
    private var dragMaxDistance: CGFloat = 0
    private var quickViews: [LBQuickActionView] = []
    /// Buttons fade out once the disc is dragged far from its start
    /// (the user is repositioning, not aiming at a button) and fade
    /// back in when dragged near again. Hysteresis avoids flicker.
    private var quickButtonsVisible = false
    private static let quickHideDistance: CGFloat = 150.0
    private static let quickShowDistance: CGFloat = 130.0
    private var hoveredQuickView: LBQuickActionView?
    private var quickGeneration = 0
    private let quickHaptic = UISelectionFeedbackGenerator()
    private var suppressTapUntil: Double = 0
    private var material: String = ""
    private var spinning = false
    private var glassTint = UIColor(red: 0.96, green: 0.55, blue: 0.16, alpha: 1.0)
    private var tintTimer: Timer?

    private let glassBackdrop = UIVisualEffectView(effect: nil)
    private let rotator = UIView()
    private let vinylSurface = LBVinylSurfaceView()
    private let frostedRings = LBFrostedDiscRingsView()
    private let blackTextureView = UIImageView()
    private let glassTextureView = UIImageView()
    private let highlightView = LBDiscHighlightView()
    private let coverView = UIView()
    private let coverImageView = UIImageView()
    private let previousCoverImageView = UIImageView()
    private let placeholderView = LBDiscPlaceholderView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.42
        layer.shadowRadius = 14.0
        layer.shadowOffset = CGSize(width: 0, height: 6)
        clipsToBounds = false
        accessibilityLabel = "ListenBrainz 唱片悬浮球"
        accessibilityHint = "点击打开 ListenBrainz 播放上报设置，可拖动"
        accessibilityTraits = .button

        glassBackdrop.isUserInteractionEnabled = false
        glassBackdrop.clipsToBounds = true
        glassBackdrop.layer.cornerCurve = .circular
        glassBackdrop.contentView.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.0, alpha: 0.10)
                : UIColor(white: 1.0, alpha: 0.10)
        }
        addSubview(glassBackdrop)

        rotator.isUserInteractionEnabled = false
        rotator.backgroundColor = .clear
        rotator.clipsToBounds = true
        rotator.layer.cornerCurve = .circular
        addSubview(rotator)

        rotator.addSubview(vinylSurface)
        rotator.addSubview(frostedRings)
        // Embedded groove textures sit above the code-drawn surfaces;
        // the drawn surfaces only show if texture decoding failed.
        blackTextureView.image = LBDiscTexture.black
        blackTextureView.contentMode = .scaleToFill
        glassTextureView.image = LBDiscTexture.glass?.withRenderingMode(.alwaysTemplate)
        glassTextureView.tintColor = glassTint
        glassTextureView.contentMode = .scaleToFill
        rotator.addSubview(blackTextureView)
        rotator.addSubview(glassTextureView)
        // Fixed-light overlays sit outside the rotator: grooves and cover
        // spin, highlights stay put like a real record under a lamp.
        addSubview(highlightView)

        coverView.backgroundColor = .clear
        coverView.clipsToBounds = true
        coverView.layer.borderWidth = 1.0
        rotator.addSubview(coverView)

        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.isHidden = true
        previousCoverImageView.contentMode = .scaleAspectFill
        previousCoverImageView.clipsToBounds = true
        previousCoverImageView.isHidden = true
        coverView.addSubview(placeholderView)
        coverView.addSubview(previousCoverImageView)
        coverView.addSubview(coverImageView)

        setMaterial(kLBFloatingMaterialVinyl)
        disableSubviewInteraction()

        pan.addTarget(self, action: #selector(handlePan(_:)))
        pan.delegate = self
        // Do not cancel the button's own touches: tap vs drag is decided by
        // drag distance. Cancelling touches (or a shouldBegin distance gate,
        // which permanently fails the recognizer for that touch when the
        // first movement is small) made the ball tappable but not draggable.
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        addTarget(self, action: #selector(handleTap), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        let side = min(b.width, b.height)
        glassBackdrop.frame = b
        glassBackdrop.layer.cornerRadius = side / 2.0
        rotator.bounds = b
        rotator.center = CGPoint(x: b.midX, y: b.midY)
        rotator.layer.cornerRadius = side / 2.0
        vinylSurface.frame = rotator.bounds
        frostedRings.frame = rotator.bounds
        blackTextureView.frame = rotator.bounds
        glassTextureView.frame = rotator.bounds
        highlightView.frame = b
        let coverSide = side * 0.60
        coverView.frame = CGRect(x: b.midX - coverSide / 2.0, y: b.midY - coverSide / 2.0,
                                 width: coverSide, height: coverSide)
        coverView.layer.cornerRadius = coverSide / 2.0
        coverImageView.frame = coverView.bounds
        previousCoverImageView.frame = coverView.bounds
        placeholderView.frame = coverView.bounds
        placeholderView.layer.cornerRadius = coverSide / 2.0
        layer.shadowPath = UIBezierPath(ovalIn: b).cgPath
    }

    /// CGColor borders do not track dynamic colors, so resolve them for
    /// the current appearance and re-apply on appearance flips.
    private func applyAppearanceColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let isVinyl = material != kLBFloatingMaterialFrosted
        coverView.layer.borderColor = (isVinyl
            ? UIColor(white: 1.0, alpha: 0.72)
            : (dark ? UIColor(white: 1.0, alpha: 0.55)
                    : UIColor(white: 0.0, alpha: 0.20))).cgColor
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            applyAppearanceColors()
            setNeedsDisplay()
        }
    }

    func setMaterial(_ value: String) {
        let normalized = value == kLBFloatingMaterialFrosted ? kLBFloatingMaterialFrosted : kLBFloatingMaterialVinyl
        guard normalized != material else { return }
        material = normalized
        let isVinyl = normalized == kLBFloatingMaterialVinyl
        blackTextureView.isHidden = !isVinyl || LBDiscTexture.black == nil
        vinylSurface.isHidden = !isVinyl || LBDiscTexture.black != nil
        glassTextureView.isHidden = isVinyl || LBDiscTexture.glass == nil
        frostedRings.isHidden = isVinyl || LBDiscTexture.glass != nil
        highlightView.peakAlpha = isVinyl ? 0.30 : 0.26
        glassBackdrop.isHidden = isVinyl
        coverView.layer.borderWidth = isVinyl ? 1.0 : 1.2
        applyAppearanceColors()
        setNeedsLayout()
    }

    var hasCoverImage: Bool { coverImageView.image != nil }

    /// Cross-fade to the new cover (previous cover fades out underneath,
    /// new cover or the placeholder fades in) so track changes do not
    /// flash the default disc label. Reduce Motion switches directly.
    func setCoverImage(_ image: UIImage?, animated: Bool = true) {
        updateGlassTint(for: image, animated: animated)
        let old = coverImageView.image
        if old === image {
            coverImageView.isHidden = (image == nil)
            placeholderView.isHidden = (image != nil)
            return
        }
        coverImageView.layer.removeAllAnimations()
        previousCoverImageView.layer.removeAllAnimations()
        guard animated, !UIAccessibility.isReduceMotionEnabled, window != nil else {
            previousCoverImageView.image = nil
            previousCoverImageView.isHidden = true
            previousCoverImageView.alpha = 1.0
            coverImageView.image = image
            coverImageView.alpha = 1.0
            coverImageView.isHidden = (image == nil)
            placeholderView.isHidden = (image != nil)
            return
        }
        previousCoverImageView.image = old
        previousCoverImageView.isHidden = (old == nil)
        previousCoverImageView.alpha = 1.0
        coverImageView.image = image
        coverImageView.isHidden = (image == nil)
        coverImageView.alpha = 0.0
        // Placeholder stays visible underneath during the fade; it is the
        // destination when image is nil and gets covered otherwise.
        placeholderView.isHidden = false
        UIView.animate(withDuration: 0.25, delay: 0,
                       options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.coverImageView.alpha = 1.0
            self.previousCoverImageView.alpha = 0.0
        } completion: { finished in
            guard finished else { return }
            self.previousCoverImageView.image = nil
            self.previousCoverImageView.isHidden = true
            self.previousCoverImageView.alpha = 1.0
            self.coverImageView.alpha = 1.0
            self.placeholderView.isHidden = (self.coverImageView.image != nil)
        }
    }

    /// Sample the cover's dominant hue for the transparent-glass platter
    /// and cross-fade the tint so track changes do not snap colors.
    private func updateGlassTint(for image: UIImage?, animated: Bool) {
        let target = Self.dominantTint(of: image)
            ?? UIColor(red: 0.96, green: 0.55, blue: 0.16, alpha: 1.0)
        tintTimer?.invalidate()
        tintTimer = nil
        guard animated, !UIAccessibility.isReduceMotionEnabled, window != nil else {
            glassTint = target
            frostedRings.tint = target
            glassTextureView.tintColor = target
            return
        }
        let start = glassTint
        var step = 0
        let steps = 12
        tintTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            step += 1
            let t = CGFloat(step) / CGFloat(steps)
            self.glassTint = Self.blend(start, target, t)
            self.frostedRings.tint = self.glassTint
            self.glassTextureView.tintColor = self.glassTint
            if step >= steps {
                timer.invalidate()
                self.tintTimer = nil
            }
        }
    }

    private static func blend(_ a: UIColor, _ b: UIColor, _ t: CGFloat) -> UIColor {
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return UIColor(red: ar + (br - ar) * t, green: ag + (bg - ag) * t,
                       blue: ab + (bb - ab) * t, alpha: 1.0)
    }

    /// Saturation-weighted circular hue average over a 24x24 downscale,
    /// clamped so the platter is neither neon nor muddy. Near-grayscale
    /// covers return nil (caller falls back to brand orange).
    private static func dominantTint(of image: UIImage?) -> UIColor? {
        guard let cg = image?.cgImage else { return nil }
        let n = 24
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &pixels, width: n, height: n,
                                  bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var hueX: CGFloat = 0, hueY: CGFloat = 0, weight: CGFloat = 0
        var satSum: CGFloat = 0, briSum: CGFloat = 0
        for i in 0..<(n * n) {
            let r = CGFloat(pixels[i * 4]) / 255.0
            let g = CGFloat(pixels[i * 4 + 1]) / 255.0
            let b = CGFloat(pixels[i * 4 + 2]) / 255.0
            var h: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, a: CGFloat = 0
            UIColor(red: r, green: g, blue: b, alpha: 1.0)
                .getHue(&h, saturation: &sat, brightness: &bri, alpha: &a)
            let w = sat * sat * (0.35 + 0.65 * bri)
            hueX += cos(h * 2.0 * .pi) * w
            hueY += sin(h * 2.0 * .pi) * w
            weight += w
            satSum += sat * w
            briSum += bri * w
        }
        guard weight > 0.5 else { return nil }
        var hue = atan2(hueY, hueX) / (2.0 * .pi)
        if hue < 0 { hue += 1.0 }
        let sat = min(0.82, max(0.38, satSum / weight))
        let bri = min(0.95, max(0.58, briSum / weight))
        return UIColor(hue: hue, saturation: sat, brightness: bri, alpha: 1.0)
    }

    func setPlaying(_ playing: Bool) {
        // Reduce Motion: never spin, keep the current angle.
        let playing = playing && !UIAccessibility.isReduceMotionEnabled
        if playing {
            if !spinning {
                spinning = true
                startSpin()
            } else if rotator.layer.animation(forKey: Self.spinAnimationKey) == nil
                        || rotator.layer.speed == 0 {
                // Restore the animation if the system dropped it while the app
                // was backgrounded or the overlay window was re-attached, and
                // restart it if the layer clock was left frozen (speed 0)
                // with the animation object still present.
                startSpin()
            }
        } else {
            if spinning {
                spinning = false
                stopSpin()
            } else if rotator.layer.animation(forKey: Self.spinAnimationKey) != nil {
                stopSpin()
            }
        }
    }

    private func currentRotationAngle() -> CGFloat {
        if let presented = rotator.layer.presentation() {
            let t = presented.transform
            return atan2(CGFloat(t.m21), CGFloat(t.m11))
        }
        return atan2(rotator.transform.b, rotator.transform.a)
    }

    private func startSpin() {
        let from = currentRotationAngle()
        rotator.layer.removeAnimation(forKey: Self.spinAnimationKey)
        // Unfreeze the layer clock in case backgrounding/slide-hide left
        // speed 0 or a stale timeOffset behind; a fresh animation on a
        // frozen layer would never advance.
        rotator.layer.speed = 1.0
        rotator.layer.timeOffset = 0.0
        rotator.layer.beginTime = 0.0
        // Use UIView.transform rather than layer.transform so UIKit layout passes
        // cannot overwrite the model rotation and cancel the spin.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotator.transform = CGAffineTransform(rotationAngle: from)
        CATransaction.commit()
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = from
        anim.toValue = from + CGFloat.pi * 2.0
        anim.duration = Self.spinDuration
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        rotator.layer.add(anim, forKey: Self.spinAnimationKey)
    }

    private func stopSpin() {
        let angle = currentRotationAngle()
        rotator.layer.removeAnimation(forKey: Self.spinAnimationKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rotator.transform = CGAffineTransform(rotationAngle: angle)
        CATransaction.commit()
    }

    /// Decorative subviews (rotator, gloss/sheen overlays, cover, status
    /// dot) must never intercept touches; the button is the only hit target.
    private func disableSubviewInteraction() {
        for sub in subviews {
            sub.isUserInteractionEnabled = false
            for nested in sub.subviews { nested.isUserInteractionEnabled = false }
        }
    }

    /// Watchdog from the manager tick: re-attach pan / restore flags if
    /// window re-attach or presentation churn disturbed them.
    func ensureGestureHealth() {
        if pan.view !== self {
            pan.view?.removeGestureRecognizer(pan)
            addGestureRecognizer(pan)
        }
        pan.isEnabled = true
        pan.delegate = self
        isUserInteractionEnabled = true
        isEnabled = true
        disableSubviewInteraction()
    }

    var isDragging: Bool { dragMaxDistance > 6.0 }

    /// The Now Playing page opened mid-drag: drop the quick buttons and
    /// cancel the pan so the disc can slide off cleanly. Returns the
    /// pre-drag center (the disc's rest position).
    @discardableResult
    func cancelDragForSlideHide() -> CGPoint {
        hideQuickButtons()
        if pan.state == .began || pan.state == .changed {
            pan.isEnabled = false
            pan.isEnabled = true
        }
        suppressTapUntil = Date().timeIntervalSince1970 + 0.6
        dragMaxDistance = 0
        return dragStartCenter
    }

    @objc private func handleTap() {
        if Date().timeIntervalSince1970 < suppressTapUntil { return }
        onTap?()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Always begin: returning false for a small first translation fails
        // the pan recognizer for the whole touch (tappable, not draggable).
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return gestureRecognizer === pan
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        switch recognizer.state {
        case .began:
            dragStartCenter = center
            dragMaxDistance = 0
            quickHaptic.prepare()
        case .changed:
            let t = recognizer.translation(in: parent)
            dragMaxDistance = max(dragMaxDistance, hypot(t.x, t.y))
            guard dragMaxDistance > 6.0 else { return }
            if quickViews.isEmpty, quickControlsEnabled?() ?? false {
                showQuickButtons(in: parent)
            }
            var c = dragStartCenter
            c.x += t.x
            c.y += t.y
            let half = bounds.width / 2.0
            let margin: CGFloat = 8.0
            c.x = max(margin + half, min(parent.bounds.width - margin - half, c.x))
            c.y = max(half + 24.0, min(parent.bounds.height - half - 20.0, c.y))
            center = c
            updateQuickVisibility()
            updateQuickHover()
        case .ended:
            if dragMaxDistance > 6.0 {
                suppressTapUntil = Date().timeIntervalSince1970 + 0.6
                if let hovered = hoveredQuickView {
                    let action = hovered.action
                    hideQuickButtons()
                    // Return to the pre-drag spot; position memory is
                    // untouched because the disc never really moved.
                    UIView.animate(withDuration: 0.25, delay: 0,
                                   options: [.curveEaseOut, .beginFromCurrentState]) {
                        self.center = self.dragStartCenter
                    }
                    onQuickAction?(action)
                } else {
                    hideQuickButtons()
                    onMoved?(center)
                }
            } else {
                hideQuickButtons()
            }
            dragMaxDistance = 0
        case .cancelled, .failed:
            hideQuickButtons()
            if dragMaxDistance > 6.0 {
                suppressTapUntil = Date().timeIntervalSince1970 + 0.6
                UIView.animate(withDuration: 0.25, delay: 0,
                               options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.center = self.dragStartCenter
                }
            }
            dragMaxDistance = 0
        default:
            break
        }
    }

    /// Three glass buttons around the drag-start position: next above,
    /// previous below, play/pause toward the screen interior (mirrored
    /// when the disc rests on the left edge). The whole group shifts so
    /// no button leaves the safe area when the disc sits near the top
    /// or bottom.
    private func showQuickButtons(in parent: UIView) {
        hideQuickButtons(animated: false)
        let anchor = dragStartCenter
        let inward: CGFloat = anchor.x > parent.bounds.width / 2.0 ? -1.0 : 1.0
        let distance: CGFloat = 68.0
        // Double-triangle glyphs like ⏪ ⏯ ⏩.
        let specs: [(LBQuickAction, String, String, CGPoint)] = [
            (.next, "forward.fill", "下一曲",
             CGPoint(x: anchor.x, y: anchor.y - distance)),
            (.previous, "backward.fill", "上一曲",
             CGPoint(x: anchor.x, y: anchor.y + distance)),
            (.togglePlayPause, "playpause.fill", "播放/暂停",
             CGPoint(x: anchor.x + inward * distance, y: anchor.y)),
        ]
        let insets = parent.safeAreaInsets
        let edge = LBQuickActionView.diameter / 2.0 + 8.0
        let minX = insets.left + edge
        let maxX = parent.bounds.width - insets.right - edge
        let minY = insets.top + edge
        let maxY = parent.bounds.height - insets.bottom - edge
        var dy: CGFloat = 0
        let topY = anchor.y - distance
        let bottomY = anchor.y + distance
        if topY < minY { dy = minY - topY }
        if bottomY + dy > maxY { dy = maxY - bottomY }
        quickGeneration += 1
        for (action, symbol, label, rawCenter) in specs {
            let view = LBQuickActionView(action: action, symbol: symbol, label: label)
            var c = rawCenter
            c.y += dy
            c.x = max(minX, min(maxX, c.x))
            c.y = max(minY, min(maxY, c.y))
            view.center = c
            view.alpha = 0
            view.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
            parent.insertSubview(view, belowSubview: self)
            quickViews.append(view)
        }
        hoveredQuickView = nil
        quickButtonsVisible = true
        UIView.animate(withDuration: 0.18, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState]) {
            for view in self.quickViews {
                view.alpha = 1
                view.transform = .identity
            }
        }
        onQuickButtonsShown?()
    }

    /// Fade the buttons out when the disc is dragged far from where the
    /// drag started (repositioning, not aiming), back in when it
    /// returns near the start. While hidden they take no hover, so
    /// releasing out there just drops the disc normally.
    private func updateQuickVisibility() {
        guard !quickViews.isEmpty else { return }
        let d = hypot(center.x - dragStartCenter.x,
                      center.y - dragStartCenter.y)
        if quickButtonsVisible, d > Self.quickHideDistance {
            quickButtonsVisible = false
            hoveredQuickView?.setHighlighted(false)
            hoveredQuickView = nil
            UIView.animate(withDuration: 0.18, delay: 0,
                           options: [.curveEaseIn, .beginFromCurrentState]) {
                for view in self.quickViews { view.alpha = 0 }
            }
        } else if !quickButtonsVisible, d < Self.quickShowDistance {
            quickButtonsVisible = true
            UIView.animate(withDuration: 0.18, delay: 0,
                           options: [.curveEaseOut, .beginFromCurrentState]) {
                for view in self.quickViews { view.alpha = 1 }
            }
        }
    }

    private func hideQuickButtons(animated: Bool = true) {
        quickButtonsVisible = false
        guard !quickViews.isEmpty else { hoveredQuickView = nil; return }
        let views = quickViews
        quickViews = []
        hoveredQuickView = nil
        quickGeneration += 1
        let generation = quickGeneration
        let remove = {
            for view in views { view.removeFromSuperview() }
        }
        guard animated else { remove(); return }
        UIView.animate(withDuration: 0.15, delay: 0,
                       options: [.curveEaseIn, .beginFromCurrentState]) {
            for view in views { view.alpha = 0 }
        } completion: { _ in
            _ = generation
            remove()
        }
    }

    /// Highlight the button whose hit radius (button radius + 12pt
    /// tolerance, so the smaller buttons keep the same feel) contains
    /// the disc center; one haptic tick on entry. No hover while the
    /// buttons are faded out from dragging far away.
    private func updateQuickHover() {
        guard quickButtonsVisible, !quickViews.isEmpty else { return }
        var nearest: LBQuickActionView?
        var nearestDistance = CGFloat.greatestFiniteMagnitude
        for view in quickViews {
            let d = hypot(center.x - view.center.x, center.y - view.center.y)
            if d < nearestDistance {
                nearestDistance = d
                nearest = view
            }
        }
        let target = nearestDistance <= LBQuickActionView.diameter / 2.0 + 12.0 ? nearest : nil
        guard target !== hoveredQuickView else { return }
        hoveredQuickView?.setHighlighted(false)
        hoveredQuickView = target
        if let target = target {
            target.setHighlighted(true)
            quickHaptic.selectionChanged()
            quickHaptic.prepare()
        }
    }
}

private final class LBOverlayWindow: UIWindow {
    weak var button: LBFloatingButton?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isHidden { return nil }
        guard let button = button, !button.isHidden else { return nil }
        let p = button.convert(point, from: self)
        let hit = button.bounds.insetBy(dx: -10.0, dy: -10.0)
        guard hit.contains(p) else { return nil }
        return button
    }
}

private final class LBThreeFingerGesture: UILongPressGestureRecognizer {}

private enum LBSubmitOutcome: Equatable {
    case success
    case retryable
    case permanent
}

private typealias SetNowPlayingInfoIMP = @convention(c) (AnyObject, Selector, NSDictionary?) -> Void
private var gOrigSetNowPlayingInfo: SetNowPlayingInfoIMP?
private var gSwizzledSetNowPlayingInfoIMP: SetNowPlayingInfoIMP?
private var gSwizzleInstalled = false
private var gHasSeenPlayback = false
// swizzle 合并节流状态：setNowPlayingInfo: 可能被高频调用（进度/歌词刷新），
// 只保留最新一份 info，0.35s 窗口内合并为一次主线程 observeInfo。
private let gSwizzleLock = NSLock()
private var gPendingNowPlayingInfo: [String: Any]?
private var gHasPendingNowPlayingInfo = false
private var gNowPlayingDispatchScheduled = false

// MARK: - Manager

final class CodaLBManager: NSObject, UIGestureRecognizerDelegate, UIAdaptivePresentationControllerDelegate {
    static let shared = CodaLBManager()

    @objc static func lbShared() -> CodaLBManager { shared }

    private var started = false
    private var settingsOpen = false
    private var settingsOpenedAt: Double = 0
    private var flushingPending = false
    private var lastFlushAttempt: Double = 0
    private var flushFailures = 0
    private var flushDelay: Double = 60.0
    private let tokenLock = NSLock()
    private var cachedToken: String?
    private var _tokenStoredInsecurely = false
    private var _accountGeneration = 0
    private var inFlightPendingIDs: Set<String> = []
    private var activeFlushID: String?
    private var lastTrackPersistAt: Double = 0
    private var logLines: [String] = []
    private var logPersistScheduled = false
    /// Last disc-spin judgement, for flip-only logging.
    private var lastDiscPlaying = false
    /// Optimistic disc state after a quick play/pause toggle, held
    /// until the 1.5s reconciliation sample (expiry is a safety net).
    private var optimisticDiscPlaying: Bool?
    private var optimisticDiscUntil: Double = 0
    private var quickActionGeneration = 0
    private var pendingQueue: [[String: Any]] = []
    private var currentTrack: LBTrackState?
    private var overlayWindow: LBOverlayWindow?
    private var floatingTrackKey = ""
    private var floatingCoverRequest = 0
    private var floatingCoverLoaded = false
    private var floatingCoverInFlight = false
    private var floatingCoverAttempts = 0
    private var floatingCoverNextRetryAt: Double = 0
    /// When the previous track's cover started being shown as a stand-in
    /// after a track change (0 = not showing a stale cover). If the new
    /// cover has not arrived within a few seconds, fade to the default
    /// disc label instead of misleadingly keeping the old cover.
    private var floatingCoverStaleSince: Double = 0
    private var settingsHost: UIViewController?
    /// Disc slide-hide while Coda's Now Playing page is open. The rest
    /// center is where the disc returns to; position memory is never
    /// touched by sliding.
    private var nowPlayingPageOpen = false
    private var discSlideHidden = false
    private var discSlideAnimating = false
    private var discRestCenter: CGPoint?
    private var lastError: String?
    private var timer: Timer?
    private let session: URLSession

    override init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15.0
        cfg.timeoutIntervalForResource = 25.0
        cfg.httpAdditionalHeaders = ["Accept": "application/json"]
        session = URLSession(configuration: cfg)
        super.init()
        let d = UserDefaults.standard
        d.register(defaults: [
            kLBEnabledKey: true,
            kLBPlayingNowKey: true,
            kLBLogEnabledKey: true,
            kLBShowFloatingButtonKey: true,
            kLBDragQuickControlsKey: true,
            kLBThresholdKey: 50.0
        ])
        if let saved = d.array(forKey: kLBLogLinesKey) as? [String] {
            logLines = Array(saved.suffix(kLBMaxLogLines))
        }
        if let savedPending = d.array(forKey: kLBPendingKey) as? [[String: Any]] {
            // 容错读取：旧队列是裸 payload item（无 UUID），统一包装成带 _lb_id 的条目。
            pendingQueue = Array(savedPending.suffix(kLBMaxPending)).map { CodaLBManager.normalizedPendingEntry($0) }
        }
        restorePersistedCurrentTrack()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(settingsClosedNotification), name: Notification.Name(kLBSettingsClosedNotification), object: nil)
    }

    deinit {
        timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Settings values

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: kLBEnabledKey) }
        set {
            let d = UserDefaults.standard
            let old = d.bool(forKey: kLBEnabledKey)
            d.set(newValue, forKey: kLBEnabledKey)
            guard old != newValue else { return }
            appendLog(newValue ? "自动上报已开启" : "自动上报已关闭")
            if newValue {
                if let cur = currentTrack, cur.confirmed {
                    cur.lastPlayingNowAttemptAt = 0
                    sendPlayingNowIfNeeded(for: cur)
                    maybeSubmitCurrentTrack()
                }
                flushPendingQueue()
            }
            updateFloatingButtonAppearance()
            postStateChange()
        }
    }

    var playingNowEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: kLBPlayingNowKey) }
        set {
            let d = UserDefaults.standard
            let old = d.bool(forKey: kLBPlayingNowKey)
            d.set(newValue, forKey: kLBPlayingNowKey)
            guard old != newValue else { return }
            appendLog(newValue ? "playing_now 已开启" : "playing_now 已关闭（仅结束时上报）")
            if newValue, let cur = currentTrack, cur.confirmed {
                cur.lastPlayingNowAttemptAt = 0
                sendPlayingNowIfNeeded(for: cur)
            }
        }
    }

    var logEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: kLBLogEnabledKey) }
        set {
            let d = UserDefaults.standard
            let old = d.bool(forKey: kLBLogEnabledKey)
            d.set(newValue, forKey: kLBLogEnabledKey)
            guard old != newValue else { return }
            if newValue {
                appendLog("调试日志记录已开启")
            } else {
                NSLog("[CodaLB] 调试日志记录已关闭")
            }
            postStateChange()
        }
    }

    var showFloatingButton: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: kLBShowFloatingButtonKey) == nil { return true }
            return d.bool(forKey: kLBShowFloatingButtonKey)
        }
        set {
            let d = UserDefaults.standard
            let old = showFloatingButton
            d.set(newValue, forKey: kLBShowFloatingButtonKey)
            guard old != newValue else { return }
            appendLog(newValue ? "悬浮球已显示" : "悬浮球已隐藏（三指长按任意位置仍可进入设置）")
            updateFloatingButtonVisibility()
            postStateChange()
        }
    }

    var dragQuickControlsEnabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: kLBDragQuickControlsKey) == nil { return true }
            return d.bool(forKey: kLBDragQuickControlsKey)
        }
        set {
            let d = UserDefaults.standard
            let old = dragQuickControlsEnabled
            d.set(newValue, forKey: kLBDragQuickControlsKey)
            guard old != newValue else { return }
            appendLog(newValue ? "拖动快捷控制已开启" : "拖动快捷控制已关闭")
            postStateChange()
        }
    }

    /// The single disc-spin judgement, shared by the disc and the
    /// play/pause quick-button icon. Deliberately decoupled from
    /// scrobble confirmation: a new track with rate >0.05 spins
    /// immediately even while unconfirmed. An observed explicit pause
    /// (rate falling to <=0.05) stops it at once instead of waiting
    /// out the still-advancing window; that window and the
    /// progressPlaying expiry are unified at 4s for rate=0 playback
    /// with sparse elapsed updates.
    private func discPlayingNow() -> Bool {
        if let optimistic = optimisticDiscPlaying, lbNow() < optimisticDiscUntil {
            return optimistic
        }
        guard let cur = currentTrack else { return false }
        if cur.explicitPaused { return false }
        let ratePlaying = cur.lastRate > 0.05
        let stillAdvancing = lbNow() - cur.lastAdvanceAt < 4.0
        return ratePlaying || stillAdvancing
    }

    /// Same playing judgement the disc spin uses, for the play/pause
    /// quick-button icon.
    var isCurrentlyPlaying: Bool {
        discPlayingNow()
    }

    var floatingMaterial: String {
        get {
            let raw = UserDefaults.standard.string(forKey: kLBFloatingMaterialKey)
            return raw == kLBFloatingMaterialFrosted ? kLBFloatingMaterialFrosted : kLBFloatingMaterialVinyl
        }
        set {
            let normalized = newValue == kLBFloatingMaterialFrosted ? kLBFloatingMaterialFrosted : kLBFloatingMaterialVinyl
            let d = UserDefaults.standard
            let old = floatingMaterial
            d.set(normalized, forKey: kLBFloatingMaterialKey)
            guard old != normalized else { return }
            appendLog(normalized == kLBFloatingMaterialFrosted ? "悬浮球材质已切换为透明玻璃唱片" : "悬浮球材质已切换为黑胶唱片")
            updateFloatingButtonAppearance()
            postStateChange()
        }
    }

    var thresholdPercent: Double {
        get {
            let v = UserDefaults.standard.double(forKey: kLBThresholdKey)
            return max(1.0, min(100.0, v > 0 ? v : 50.0))
        }
        set {
            let clamped = max(1.0, min(100.0, newValue))
            let d = UserDefaults.standard
            let old = thresholdPercent
            d.set(clamped, forKey: kLBThresholdKey)
            if abs(old - clamped) > 0.01 {
                appendLog(String(format: "上报门槛已设为 %.0f%%", clamped))
            }
            postStateChange()
        }
    }

    // cachedToken / _tokenStoredInsecurely / _accountGeneration 只在 tokenLock 内访问，
    // 避免网络回调、设置页与主线程 tick 并发读写。Keychain/UserDefaults 操作也在锁内
    // 完成，防止读路径把旧值写回缓存覆盖刚保存的新 Token（临界区很短且不回调本类）。
    var token: String {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        if let cached = cachedToken { return cached }
        if let stored = lbKeychainReadToken(), !stored.isEmpty {
            // Keychain 已有 Token 时清掉可能残留的 UserDefaults 明文副本。
            UserDefaults.standard.removeObject(forKey: kLBTokenKey)
            _tokenStoredInsecurely = false
            cachedToken = stored
            return stored
        }
        if let legacy = UserDefaults.standard.string(forKey: kLBTokenKey), !legacy.isEmpty {
            if lbKeychainSaveToken(legacy) {
                UserDefaults.standard.removeObject(forKey: kLBTokenKey)
                _tokenStoredInsecurely = false
            } else {
                _tokenStoredInsecurely = true
            }
            cachedToken = legacy
            return legacy
        }
        cachedToken = ""
        _tokenStoredInsecurely = false
        return ""
    }

    /// Token 是否因 Keychain 写入失败而回退明文存放在 UserDefaults。
    /// 成功存入 Keychain 或清除 Token 后为 false；供设置页做安全提示。
    var tokenStoredInsecurely: Bool {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        if _tokenStoredInsecurely { return true }
        // 尚未触发 token 读取/迁移时，UserDefaults 里有明文副本同样视为不安全存放。
        return !(UserDefaults.standard.string(forKey: kLBTokenKey) ?? "").isEmpty
    }

    /// 账号代次：保存/清除 Token 时递增。异步提交与队列 flush 在发起时绑定该值，
    /// 回调时不一致说明账号已切换，旧结果直接丢弃、不入队。
    var accountGeneration: Int {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return _accountGeneration
    }

    private func bumpAccountGeneration() {
        tokenLock.lock()
        _accountGeneration += 1
        tokenLock.unlock()
    }

    private func storeToken(_ newToken: String) {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        cachedToken = newToken
        if lbKeychainSaveToken(newToken) {
            UserDefaults.standard.removeObject(forKey: kLBTokenKey)
            _tokenStoredInsecurely = false
        } else {
            UserDefaults.standard.set(newToken, forKey: kLBTokenKey)
            _tokenStoredInsecurely = true
        }
        _accountGeneration += 1
    }

    var userName: String {
        UserDefaults.standard.string(forKey: kLBUserNameKey) ?? ""
    }

    private func clearPendingQueue(reason: String) {
        guard !pendingQueue.isEmpty else {
            bumpAccountGeneration()
            flushingPending = false
            activeFlushID = nil
            flushFailures = 0
            flushDelay = 60.0
            return
        }
        pendingQueue.removeAll()
        UserDefaults.standard.set(pendingQueue, forKey: kLBPendingKey)
        bumpAccountGeneration()
        flushingPending = false
        activeFlushID = nil
        flushFailures = 0
        flushDelay = 60.0
        appendLog("已清空待重试队列（\(reason)）")
    }

    /// Remove saved ListenBrainz token and pending records for the current account.
    func clearToken() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.clearToken() }
            return
        }
        tokenLock.lock()
        cachedToken = ""
        _tokenStoredInsecurely = false
        _accountGeneration += 1
        tokenLock.unlock()
        let keychainStatus = lbKeychainDeleteToken()
        let d = UserDefaults.standard
        d.removeObject(forKey: kLBTokenKey)
        d.removeObject(forKey: kLBUserNameKey)
        clearPendingQueue(reason: "清除 Token")
        lastError = nil
        if keychainStatus != errSecSuccess && keychainStatus != errSecItemNotFound {
            appendLog("Keychain Token 删除失败（OSStatus \(keychainStatus)），下次启动可能恢复旧 Token", isError: true)
        }
        appendLog("已清除 ListenBrainz Token 与待重试队列")
        postStateChange()
    }

    // MARK: Logging

    func appendLog(_ message: String, isError: Bool = false) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.appendLog(message, isError: isError)
            }
            return
        }
        guard logEnabled else { return }
        let line = "[\(lbTimeStamp())] \(isError ? "❌ " : "")\(message)"
        NSLog("[CodaLB] %@", line)
        logLines.append(line)
        if logLines.count > kLBMaxLogLines {
            logLines.removeFirst(logLines.count - kLBMaxLogLines)
        }
        scheduleLogPersist()
        NotificationCenter.default.post(name: Notification.Name(kLBLogChangedNotification), object: nil)
    }

    /// Coalesce log persistence: writing the whole 300-line array to
    /// UserDefaults on every line is wasteful during flip bursts.
    /// In-memory lines (settings page, export) are always current;
    /// a crash inside the 0.75s window can lose only the last lines.
    private func scheduleLogPersist() {
        if logPersistScheduled { return }
        logPersistScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self = self else { return }
            self.logPersistScheduled = false
            UserDefaults.standard.set(self.logLines, forKey: kLBLogLinesKey)
        }
    }

    var logsText: String {
        if Thread.isMainThread {
            return logLines.joined(separator: "\n")
        }
        var text = ""
        DispatchQueue.main.sync { [weak self] in
            text = self?.logLines.joined(separator: "\n") ?? ""
        }
        return text
    }

    func clearLogs() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.clearLogs() }
            return
        }
        logLines.removeAll()
        UserDefaults.standard.set([], forKey: kLBLogLinesKey)
        NotificationCenter.default.post(name: Notification.Name(kLBLogChangedNotification), object: nil)
    }

    /// 生成日志导出文件（临时目录 .txt），供系统分享保存到「文件」App。
    /// 内容含版本与导出时间头 + 全部日志行。失败返回 nil。
    func makeLogExportFile() -> URL? {
        let now = Date()
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let name = "CodaListenBrainz-log-\(stamp.string(from: now)).txt"
        let header = DateFormatter()
        header.locale = Locale(identifier: "en_US_POSIX")
        header.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let body = "CodaListenBrainz v\(kLBVersion) 调试日志\n导出时间：\(header.string(from: now))\n\n"
            + logsText + "\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try body.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            appendLog("日志导出失败: \(error.localizedDescription)", isError: true)
            return nil
        }
    }

    private func postStateChange() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.postStateChange() }
            return
        }
        NotificationCenter.default.post(name: Notification.Name(kLBStateChangedNotification), object: nil)
        updateFloatingButtonAppearance()
    }

    private func updateFloatingButtonAppearance() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.updateFloatingButtonAppearance() }
            return
        }
        guard let btn = overlayWindow?.button else { return }
        btn.alpha = token.isEmpty ? 0.82 : 1.0
        btn.setNeedsDisplay()
        syncFloatingRecord()
    }

    private func syncFloatingRecord(forceCoverRetry: Bool = false) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.syncFloatingRecord(forceCoverRetry: forceCoverRetry) }
            return
        }
        let cur = currentTrack
        let playing = discPlayingNow()
        if playing != lastDiscPlaying {
            // Update before logging so a log-notification observer
            // re-entering here cannot log the same flip twice.
            lastDiscPlaying = playing
            appendLog(String(format: "唱片旋转判定翻转: %@ | rate %.2f 进度 %.1fs | %@ | confirmed:%@ explicitPaused:%@ optimistic:%@",
                             playing ? "停→转" : "转→停",
                             cur?.lastRate ?? 0.0, cur?.lastElapsed ?? 0.0,
                             appStateLabel,
                             (cur?.confirmed ?? false) ? "是" : "否",
                             (cur?.explicitPaused ?? false) ? "是" : "否",
                             (lbNow() < optimisticDiscUntil ? optimisticDiscPlaying : nil)
                                 .map { $0 ? "转" : "停" } ?? "无"))
        }
        guard let btn = overlayWindow?.button else { return }
        btn.setMaterial(floatingMaterial)
        btn.setPlaying(playing)
        guard let track = cur else {
            if !floatingTrackKey.isEmpty {
                floatingTrackKey = ""
                floatingCoverRequest += 1
                floatingCoverLoaded = false
                floatingCoverInFlight = false
                floatingCoverAttempts = 0
                floatingCoverStaleSince = 0
                btn.setCoverImage(nil)
            }
            return
        }
        let key = "\(track.title)|\(track.artist)|\(track.album)"
        if key != floatingTrackKey {
            floatingTrackKey = key
            floatingCoverLoaded = false
            floatingCoverInFlight = false
            floatingCoverAttempts = 0
            floatingCoverNextRetryAt = 0
            // Keep the previous cover as a stand-in and cross-fade when
            // the new one arrives; stale timeout below bounds the wait.
            floatingCoverStaleSince = btn.hasCoverImage ? lbNow() : 0
        }
        if floatingCoverLoaded { return }
        // NowPlaying artwork may arrive seconds after the track change;
        // apply it whenever it appears, superseding network lookups.
        if let artwork = track.artworkImage {
            floatingCoverRequest += 1
            floatingCoverInFlight = false
            floatingCoverLoaded = true
            floatingCoverStaleSince = 0
            btn.setCoverImage(artwork)
            appendLog("悬浮球封面已更新（来源：NowPlaying）: \(track.title) - \(track.artist)")
            return
        }
        if floatingCoverStaleSince > 0, lbNow() - floatingCoverStaleSince >= 8.0 {
            floatingCoverStaleSince = 0
            btn.setCoverImage(nil)
            appendLog("悬浮球封面长时间未到，已切回默认唱片标: \(track.title) - \(track.artist)")
        }
        if floatingCoverInFlight { return }
        let now = lbNow()
        if forceCoverRetry {
            floatingCoverAttempts = min(floatingCoverAttempts, 5)
            floatingCoverNextRetryAt = 0
        }
        guard floatingCoverAttempts < 6, now >= floatingCoverNextRetryAt else { return }
        floatingCoverAttempts += 1
        let attempt = floatingCoverAttempts
        floatingCoverInFlight = true
        floatingCoverRequest += 1
        let request = floatingCoverRequest
        // Retries bypass the negative cache: a first failure (local index
        // not ready, cover not yet on disk, transient network) must not
        // poison the currently playing track for 10 minutes.
        lbLoadFloatingCover(track: track.title, artist: track.artist, album: track.album,
                            bypassNegativeCache: attempt > 1) { [weak self] image, source in
            guard let self = self, self.floatingCoverRequest == request,
                  self.floatingTrackKey == key else { return }
            self.floatingCoverInFlight = false
            if let image = image {
                self.floatingCoverLoaded = true
                self.floatingCoverStaleSince = 0
                self.overlayWindow?.button?.setCoverImage(image)
                self.appendLog("悬浮球封面已更新（来源：\(source)，第 \(attempt) 次尝试）: \(track.title) - \(track.artist)")
            } else if attempt < 6 {
                let delay = min(60.0, 3.0 * pow(2.0, Double(attempt - 1)))
                self.floatingCoverNextRetryAt = lbNow() + delay
                self.appendLog("悬浮球封面未命中（第 \(attempt) 次，\(lbManagerIntClamped(delay))s 后重试）: \(track.title) - \(track.artist)")
            } else {
                // Retries exhausted: do not keep showing the previous
                // track's cover.
                self.floatingCoverStaleSince = 0
                self.overlayWindow?.button?.setCoverImage(nil)
                self.appendLog("悬浮球封面多次未命中，暂停重试（切歌/回前台/关设置页时再查）: \(track.title) - \(track.artist)", isError: true)
            }
        }
    }

    private func updateFloatingButtonVisibility() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.updateFloatingButtonVisibility() }
            return
        }
        guard let win = overlayWindow else { return }
        let showButton = showFloatingButton
        // Opening our settings page does NOT hide the disc; only the
        // show-floating switch hides the window, and the Now Playing
        // slide-hide hides the button itself.
        win.isHidden = !showButton
        if !showButton {
            win.button?.isHidden = true
        } else if !discSlideHidden {
            win.button?.isHidden = false
        } else if !discSlideAnimating {
            win.button?.isHidden = true
        }
    }

    // MARK: Lifecycle

    @objc func start() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.start() }
            return
        }
        if started { return }
        started = true
        appendLog("CodaListenBrainz 已加载 v\(kLBVersion)")
        // Prewarm Coda's local cover index off the main thread so the
        // first track change can hit it instead of waiting on a scan.
        lbPrewarmCodaArtworkIndex()
        ensureOverlay()
        updateFloatingButtonAppearance()
        scheduleTimer(interval: UIApplication.shared.applicationState == .background ? 5.0 : 1.0)
        tick()
        flushPendingQueue()
    }

    @objc private func appDidBecomeActive() {
        appendLog("App 回到前台，刷新上报状态")
        if started { scheduleTimer(interval: 1.0) }
        ensureOverlay()
        tick()
        syncFloatingRecord(forceCoverRetry: true)
        flushPendingQueue()
    }

    @objc private func appDidEnterBackground() {
        appendLog("App 进入后台，继续监听播放")
        observeInfo(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        persistCurrentTrack(force: true)
        // 后台降到 5s：切歌/暂停仍由 swizzle 即时送达，tick 只做已听时长结算
        // （按墙钟 dt×rate 计入，5s 间隔不影响正确性）与队列重试检查。
        if started { scheduleTimer(interval: 5.0) }
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        t.tolerance = interval > 1.0 ? 1.0 : 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private var appStateLabel: String {
        switch UIApplication.shared.applicationState {
        case .background: return "后台"
        case .inactive: return "切换中"
        default: return "前台"
        }
    }

    @objc private func tick() {
        if overlayWindow == nil { ensureOverlay() }
        if let win = overlayWindow {
            win.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.statusBar.rawValue + 1.0)
            if let btn = win.button {
                if btn.superview == nil { win.rootViewController?.view.addSubview(btn) }
                btn.ensureGestureHealth()
            }
        }
        updateFloatingButtonVisibility()
        if UIApplication.shared.applicationState != .background {
            updateNowPlayingSlideHide()
        }
        clampFloatingPillIfNeeded()
        if UIApplication.shared.applicationState != .background {
            ensureThreeFingerGesture()
            checkSettingsDismissed()
        }
        observeInfo(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        syncFloatingRecord()
        let now = lbNow()
        if !pendingQueue.isEmpty && !flushingPending && now - lastFlushAttempt > flushDelay {
            flushPendingQueue()
        }
    }

    // MARK: Overlay

    private var activeWindowScene: UIWindowScene? {
        var fallback: UIWindowScene?
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            if ws.activationState == .foregroundActive { return ws }
            if ws.activationState == .foregroundInactive && fallback == nil { fallback = ws }
        }
        return fallback
    }

    private func ensureOverlay() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.ensureOverlay() }
            return
        }
        if overlayWindow != nil { return }
        guard let scene = activeWindowScene else { return }
        let bounds = scene.coordinateSpace.bounds
        let win = LBOverlayWindow(windowScene: scene)
        win.frame = bounds
        // statusBar+1：高于 Coda 内容与状态栏，但低于 alert 级系统弹窗（及键盘），
        // 避免悬浮球盖住系统确认框/键盘。
        win.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.statusBar.rawValue + 1.0)
        win.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        win.rootViewController = root
        root.view.frame = win.bounds
        root.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        let btn = LBFloatingButton(frame: CGRect(x: 0, y: 0, width: LBFloatingButton.diameter, height: LBFloatingButton.diameter))
        let d = UserDefaults.standard
        var center: CGPoint
        if d.object(forKey: kLBPillCenterXKey) != nil && d.object(forKey: kLBPillCenterYKey) != nil {
            center = CGPoint(x: d.double(forKey: kLBPillCenterXKey), y: d.double(forKey: kLBPillCenterYKey))
        } else {
            center = CGPoint(x: bounds.width - 8.0 - LBFloatingButton.diameter / 2.0, y: bounds.height * 0.38)
        }
        center = clampedPillCenter(center, inBounds: bounds)
        btn.center = center
        btn.onTap = { [weak self] in self?.openSettings() }
        btn.onMoved = { [weak self] c in self?.floatingButtonMoved(to: c) }
        btn.quickControlsEnabled = { [weak self] in self?.dragQuickControlsEnabled ?? false }
        btn.onQuickButtonsShown = { [weak self] in
            guard let self = self else { return }
            LBPlayerControl.resolve { [weak self] msg in self?.appendLog(msg) }
        }
        btn.onQuickAction = { [weak self] action in
            guard let self = self else { return }
            self.quickActionGeneration += 1
            let generation = self.quickActionGeneration
            if action == .togglePlayPause, self.currentTrack != nil {
                // Optimistic flip: NowPlaying may lag or never update
                // for a pause, so do not leave the disc spinning on
                // stale state while waiting for the samples below.
                let target = !self.discPlayingNow()
                self.optimisticDiscPlaying = target
                self.optimisticDiscUntil = lbNow() + 1.6
                self.appendLog("快捷播放/暂停乐观更新: 唱片→\(target ? "转" : "停")")
                self.syncFloatingRecord()
            }
            LBPlayerControl.perform(action) { [weak self] msg in self?.appendLog(msg) }
            // Actively sample NowPlaying instead of re-syncing from
            // stale lastRate/confirmed, then reconcile the optimistic
            // state against a second sample.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, self.quickActionGeneration == generation else { return }
                self.observeInfo(MPNowPlayingInfoCenter.default().nowPlayingInfo)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self = self, self.quickActionGeneration == generation else { return }
                self.observeInfo(MPNowPlayingInfoCenter.default().nowPlayingInfo)
                self.optimisticDiscPlaying = nil
                self.optimisticDiscUntil = 0
                self.syncFloatingRecord()
            }
        }
        root.view.addSubview(btn)
        win.button = btn
        win.isHidden = true
        overlayWindow = win
        floatingTrackKey = ""
        floatingCoverRequest += 1
        updateFloatingButtonAppearance()
        updateFloatingButtonVisibility()
    }

    private func clampedPillCenter(_ c: CGPoint, inBounds b: CGRect) -> CGPoint {
        let margin: CGFloat = 8.0
        let half = LBFloatingButton.diameter / 2.0
        var x = c.x
        var y = c.y
        x = max(margin + half, min(b.width - margin - half, x))
        y = max(margin + half + 24.0, min(b.height - margin - half - 20.0, y))
        return CGPoint(x: x, y: y)
    }

    private func clampFloatingPillIfNeeded() {
        // Never fight the slide-out/in animation or the off-screen rest.
        guard !discSlideHidden, !discSlideAnimating else { return }
        guard let win = overlayWindow, let btn = win.button else { return }
        if let scene = activeWindowScene {
            let sceneBounds = scene.coordinateSpace.bounds
            if !win.frame.equalTo(sceneBounds) {
                win.frame = sceneBounds
            }
        }
        let b = win.bounds
        let c = btn.center
        let clamped = clampedPillCenter(c, inBounds: b)
        if abs(clamped.x - c.x) > 0.5 || abs(clamped.y - c.y) > 0.5 {
            btn.center = clamped
        }
    }

    private func floatingButtonMoved(to center: CGPoint) {
        guard let win = overlayWindow, let btn = win.button else { return }
        let b = win.bounds
        var clamped = clampedPillCenter(center, inBounds: b)
        let edge = 8.0 + LBFloatingButton.diameter / 2.0
        let mid = b.width / 2.0
        clamped.x = (clamped.x < mid) ? edge : (b.width - edge)
        UIView.animate(withDuration: 0.2) {
            btn.center = clamped
        }
        let d = UserDefaults.standard
        d.set(Double(clamped.x), forKey: kLBPillCenterXKey)
        d.set(Double(clamped.y), forKey: kLBPillCenterYKey)
    }

    // MARK: Now Playing slide-hide

    /// Poll PlayerService.showNowPlaying on the foreground tick. On
    /// entering Coda's Now Playing page the disc slides off the nearest
    /// screen edge; on leaving it slides back to its rest position.
    /// Unresolvable symbol => nil => leave the disc exactly as is.
    private func updateNowPlayingSlideHide() {
        guard let open = LBPlayerControl.showNowPlaying(log: { [weak self] msg in
            self?.appendLog(msg)
        }) else { return }
        if open != nowPlayingPageOpen {
            nowPlayingPageOpen = open
            appendLog("showNowPlaying = \(open ? "true（进入正在播放页，唱片滑出隐藏）" : "false（退出正在播放页，唱片滑回）")")
        }
        if open, !discSlideHidden {
            slideDiscOut()
        } else if !open, discSlideHidden {
            slideDiscIn()
        }
    }

    private func slideDiscOut() {
        guard let win = overlayWindow, let btn = win.button else { return }
        discSlideHidden = true
        let rest = btn.isDragging ? btn.cancelDragForSlideHide() : btn.center
        discRestCenter = rest
        btn.center = rest
        guard showFloatingButton else {
            btn.isHidden = true
            return
        }
        btn.isHidden = false
        let width = win.bounds.width
        let offX = rest.x < width / 2.0
            ? -(LBFloatingButton.diameter / 2.0 + 16.0)
            : width + LBFloatingButton.diameter / 2.0 + 16.0
        discSlideAnimating = true
        UIView.animate(withDuration: 0.35, delay: 0,
                       options: [.curveEaseIn, .beginFromCurrentState]) {
            btn.center = CGPoint(x: offX, y: rest.y)
        } completion: { [weak self] _ in
            guard let self = self else { return }
            self.discSlideAnimating = false
            if self.discSlideHidden { btn.isHidden = true }
        }
    }

    private func slideDiscIn() {
        guard let win = overlayWindow, let btn = win.button else {
            discSlideHidden = false
            return
        }
        discSlideHidden = false
        let rest = clampedPillCenter(discRestCenter ?? btn.center, inBounds: win.bounds)
        discRestCenter = nil
        guard showFloatingButton else {
            btn.center = rest
            btn.isHidden = true
            return
        }
        let width = win.bounds.width
        let offX = rest.x < width / 2.0
            ? -(LBFloatingButton.diameter / 2.0 + 16.0)
            : width + LBFloatingButton.diameter / 2.0 + 16.0
        btn.layer.removeAllAnimations()
        btn.center = CGPoint(x: offX, y: rest.y)
        btn.isHidden = false
        discSlideAnimating = true
        UIView.animate(withDuration: 0.35, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState]) {
            btn.center = rest
        } completion: { [weak self] _ in
            self?.discSlideAnimating = false
        }
    }

    private func topPresentingViewController() -> UIViewController? {
        var key: UIWindow?
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows where w !== overlayWindow {
                if w.isKeyWindow { key = w; break }
            }
            if key != nil { break }
        }
        if key == nil {
            for scene in UIApplication.shared.connectedScenes {
                guard let ws = scene as? UIWindowScene else { continue }
                for w in ws.windows where w !== overlayWindow {
                    if !w.isHidden && w.windowLevel.rawValue <= UIWindow.Level.normal.rawValue { key = w; break }
                }
                if key != nil { break }
            }
        }
        var vc = key?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed {
            vc = presented
        }
        return vc
    }

    func openSettings() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.openSettings() }
            return
        }
        if settingsOpen {
            if let host = settingsHost, host.presentingViewController != nil { return }
            settingsOpen = false
            settingsHost = nil
        }
        guard let top = topPresentingViewController() else {
            appendLog("找不到可用于展示设置页的界面", isError: true)
            return
        }
        settingsOpen = true
        settingsOpenedAt = lbNow()
        updateFloatingButtonVisibility()
        let host = UIHostingController(rootView: CodaLBRootView())
        // Semantic background follows the system appearance live; no
        // overrideUserInterfaceStyle anywhere, so an open sheet tracks
        // light/dark switches.
        host.view.backgroundColor = .systemGroupedBackground
        host.title = "ListenBrainz"
        host.modalPresentationStyle = .formSheet
        settingsHost = host
        host.presentationController?.delegate = self
        top.present(host, animated: true)
        host.presentationController?.delegate = self
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        settingsDidClose()
    }

    func settingsDidClose() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.settingsDidClose() }
            return
        }
        settingsOpen = false
        settingsHost = nil
        updateFloatingButtonVisibility()
        updateFloatingButtonAppearance()
        syncFloatingRecord(forceCoverRetry: true)
    }

    @objc private func settingsClosedNotification() {
        settingsDidClose()
    }

    private func checkSettingsDismissed() {
        guard settingsOpen else { return }
        if lbNow() - settingsOpenedAt < 1.5 { return }
        guard let host = settingsHost else {
            settingsDidClose()
            return
        }
        if host.isBeingPresented || host.isBeingDismissed { return }
        if host.presentingViewController == nil || host.viewIfLoaded?.window == nil {
            settingsDidClose()
        }
    }

    // MARK: Three-finger long press

    private func ensureThreeFingerGesture() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.ensureThreeFingerGesture() }
            return
        }
        let sceneWindows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        for window in sceneWindows {
            // 只注入主（key、normal 层级）窗口；设置页是该窗口内的 presented VC，
            // 弹窗/键盘等独立窗口不注入，并清理此前误注入的窗口。
            let eligible = window !== overlayWindow && window.isKeyWindow &&
                window.windowLevel.rawValue <= UIWindow.Level.normal.rawValue &&
                !window.isHidden && window.alpha > 0.01
            let existing = window.gestureRecognizers?.filter { $0 is LBThreeFingerGesture } ?? []
            if !eligible {
                existing.forEach { window.removeGestureRecognizer($0) }
                continue
            }
            if !existing.isEmpty { continue }
            let g = LBThreeFingerGesture(target: self, action: #selector(handleThreeFingerLongPress(_:)))
            g.numberOfTouchesRequired = 3
            g.minimumPressDuration = 0.8
            g.allowableMovement = 35.0
            g.cancelsTouchesInView = false
            g.delaysTouchesBegan = false
            g.delaysTouchesEnded = false
            g.delegate = self
            window.addGestureRecognizer(g)
        }
    }

    @objc private func handleThreeFingerLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, !settingsOpen else { return }
        let feedback = UIImpactFeedbackGenerator(style: .medium)
        feedback.impactOccurred()
        appendLog(kLBThreeFingerMessage)
        openSettings()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // 与滚动/点按等单指手势可共存；遇到原生多指手势（捏合、旋转、三指长按/点按）
        // 时让行，避免与 Coda 自身手势同时触发。
        if otherGestureRecognizer is UIPinchGestureRecognizer ||
            otherGestureRecognizer is UIRotationGestureRecognizer {
            return false
        }
        if let longPress = otherGestureRecognizer as? UILongPressGestureRecognizer,
           longPress.numberOfTouchesRequired >= 3 {
            return false
        }
        if let tap = otherGestureRecognizer as? UITapGestureRecognizer,
           tap.numberOfTouchesRequired >= 3 {
            return false
        }
        return true
    }

    // MARK: Playback monitoring

    private func creditCurrentTrackUpToNow() {
        guard let cur = currentTrack, cur.confirmed, cur.lastRate > 0.05 else { return }
        let now = lbNow()
        let dt = now - cur.lastObservedAt
        if dt <= 0.0 {
            cur.lastObservedAt = now
            return
        }
        // 按上一观察区间的播放速率计入已听时长（2 倍速听 1 秒墙钟 = 推进 2 秒曲目；
        // 速率刚变化时以旧速率结算该区间，误差至多一个观察间隔）。异常大速率钳制到 4。
        var credited = dt * min(cur.lastRate, 4.0)
        let cap = cur.duration > 1.0 ? cur.duration + 5.0 : 600.0
        if credited > cap { credited = cap }
        cur.listenedSeconds += credited
        cur.creditedSinceAnchor += credited
        cur.lastObservedAt = now
        maybeSubmitCurrentTrack()
    }

    func observeInfo(_ info: [String: Any]?) {
        if !Thread.isMainThread {
            let copy = info
            DispatchQueue.main.async { [weak self] in self?.observeInfo(copy) }
            return
        }
        guard let info = info else {
            if currentTrack != nil {
                creditCurrentTrackUpToNow()
                finishCurrentTrack(reason: "播放信息清空")
            }
            return
        }

        let rawTitle = lbString(info[MPMediaItemPropertyTitle])
        let artist = lbString(info[MPMediaItemPropertyArtist])
        let album = lbString(info[MPMediaItemPropertyAlbumTitle])
        let duration = lbDouble(info[MPMediaItemPropertyPlaybackDuration])
        let elapsed = lbDouble(info[MPNowPlayingInfoPropertyElapsedPlaybackTime])
        let rate = lbDouble(info[MPNowPlayingInfoPropertyPlaybackRate])

        if rawTitle.isEmpty {
            if currentTrack != nil {
                creditCurrentTrackUpToNow()
                finishCurrentTrack(reason: "播放信息清空")
            }
            return
        }

        let now = lbNow()
        var cur = currentTrack
        if cur != nil { creditCurrentTrackUpToNow() }
        var isNew = false
        if cur == nil {
            isNew = true
        } else if let existing = cur {
            // 身份判定综合标题/歌手/专辑/时长/进度连续性：
            // 空→非空是元数据补全；双非空冲突但标题不变、进度连续、时长一致时
            // 视为歌手/专辑后期修正，不重置已听时长。只有冲突同时伴随标题变化、
            // 进度回落、时长明显不同或进度不连续，才判定真切歌。
            let titleChanged = rawTitle != existing.lastRawTitle
            let artistConflict = !artist.isEmpty && !existing.artist.isEmpty && artist != existing.artist
            let albumConflict = !album.isEmpty && !existing.album.isEmpty && album != existing.album
            let durationConflict = duration > 1.0 && existing.duration > 1.0 &&
                abs(duration - existing.duration) > max(4.0, existing.duration * 0.08)
            let dtSinceObserved = max(0.0, now - existing.lastObservedAt)
            let effectiveRate = existing.lastRate > 0.05 ? existing.lastRate
                : (existing.progressPlaying ? 1.0 : 0.0)
            let expectedElapsed = existing.lastElapsed + dtSinceObserved * effectiveRate
            let progressContinuous = abs(elapsed - expectedElapsed) <=
                max(2.5, dtSinceObserved * 0.5 + 1.5)
            let elapsedReset = elapsed < 2.0 && existing.lastElapsed > 2.0

            if artistConflict || albumConflict {
                if titleChanged || elapsedReset || durationConflict || !progressContinuous {
                    isNew = true
                }
            }
            if !isNew && titleChanged {
                if existing.lastRawTitle.isEmpty {
                    isNew = true
                } else if elapsedReset || (durationConflict && !progressContinuous) {
                    isNew = true
                } else {
                    if existing.lastLoggedLyricTitle.isEmpty {
                        appendLog("标题被显示行改写，保留真歌名「\(existing.title)」（当前行：\(rawTitle)）")
                    }
                    existing.lastLoggedLyricTitle = rawTitle
                }
            }
            if !isNew && !titleChanged {
                // 单曲循环/拖回开头重播：进度回落到接近 0，且此前已实际播放过
                // 一定秒数或比例。短歌（如 8s）完整播完一遍即可识别，不再要求 >10s；
                // 回落上限随观察间隔放宽，容忍后台 5s tick 期间已重播数秒。
                let playedEnough = existing.confirmed &&
                    (existing.listenedSeconds >= 5.0 ||
                     (existing.duration > 1.0 && existing.lastElapsed >= 3.0 &&
                      existing.lastElapsed >= existing.duration * 0.6))
                let resetCeiling = max(2.0, min(6.0, dtSinceObserved + 1.0))
                if playedEnough && elapsed <= resetCeiling &&
                    existing.lastElapsed > elapsed + 3.0 && !progressContinuous {
                    isNew = true
                }
            }
        }

        if isNew {
            if let old = cur { finishCurrentTrack(reason: "切换曲目"); _ = old }
            let fresh = LBTrackState()
            fresh.title = rawTitle
            fresh.artist = artist
            fresh.album = album
            fresh.lastRawTitle = rawTitle
            fresh.duration = duration
            fresh.lastElapsed = elapsed
            fresh.lastObservedAt = now
            fresh.lastProgressAt = now
            // No advance observed yet: a rate=0 track first seen paused
            // must not spin on the still-advancing window. rate >0.05
            // spins via ratePlaying regardless of confirmation.
            fresh.lastAdvanceAt = 0
            fresh.lastRate = rate
            fresh.everRatePlaying = rate > 0.05
            fresh.startedAt = now
            fresh.firstSeenAt = now
            fresh.firstElapsed = elapsed
            fresh.progressAnchorAt = now
            fresh.progressAnchorElapsed = elapsed
            currentTrack = fresh
            cur = fresh
            appendLog(String(format: "检测到曲目: %@ - %@ | 时长 %.0fs | %@ rate %.2f 进度 %.1fs",
                             fresh.title, fresh.artist, fresh.duration, appStateLabel, rate, elapsed))
        } else if let existing = cur {
            // 元数据补全（空→非空）与后期修正（进度连续时的双非空冲突）都只更新
            // 身份字段，保留 listenedSeconds/submitted 等收听状态。
            var identityUpdated = false
            if !artist.isEmpty && artist != existing.artist {
                if !existing.artist.isEmpty {
                    let key = "\(existing.artist) → \(artist)"
                    if existing.lastLoggedArtistCorrection != key {
                        existing.lastLoggedArtistCorrection = key
                        appendLog("歌手元数据修正: \(key)（进度连续，保留已听时长）")
                    }
                }
                existing.artist = artist
                identityUpdated = true
            }
            if !album.isEmpty && album != existing.album {
                if !existing.album.isEmpty {
                    let key = "\(existing.album) → \(album)"
                    if existing.lastLoggedAlbumCorrection != key {
                        existing.lastLoggedAlbumCorrection = key
                        appendLog("专辑元数据修正: \(key)（进度连续，保留已听时长）")
                    }
                }
                existing.album = album
                identityUpdated = true
            }
            if duration > 1.0 && abs(duration - existing.duration) > 0.2 {
                let oldDuration = existing.duration
                existing.duration = duration
                if oldDuration <= 1.0 || abs(duration - oldDuration) > 1.5 {
                    appendLog(String(format: "更新曲目时长: %.0fs → %.0fs", oldDuration, duration))
                }
            }
            if existing.lastRawTitle.isEmpty { existing.lastRawTitle = rawTitle }
            // 身份补全走 5s 节流落盘，避免元数据抖动时高频写 UserDefaults；
            // 确认/提交/进后台时另有 force 落盘兜底。
            if identityUpdated {
                persistCurrentTrack(force: false)
                if !floatingCoverLoaded {
                    floatingTrackKey = ""
                    floatingCoverNextRetryAt = 0
                }
            }
        }

        guard let current = cur else { return }
        if current.artworkImage == nil,
           let artwork = info[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork,
           let image = artwork.image(at: CGSize(width: 256, height: 256)) {
            current.artworkImage = image
        }
        let ratePlaying = rate > 0.05
        let appState = UIApplication.shared.applicationState
        let inBackground = appState == .background

        // Explicit-pause state machine + commensurate-advance test,
        // shared by the unconfirmed and confirmed branches below.
        // An advance is commensurate when the elapsed increment fits
        // the wall clock since the last sample or since the anchor
        // (tolerance 1.5s + 5%): a stale-info jump after frozen
        // elapsed fits the anchor, a seek jump fits neither.
        let observedSegmentDelta = elapsed - current.lastElapsed
        let observedSegmentWall = max(0.0, now - current.lastObservedAt)
        let observedAnchorAt = current.confirmed ? current.progressAnchorAt : current.firstSeenAt
        let observedAnchorElapsed = current.confirmed ? current.progressAnchorElapsed : current.firstElapsed
        let observedAnchorWall = max(0.0, now - observedAnchorAt)
        let observedAnchorDelta = elapsed - observedAnchorElapsed
        let commensurateAdvance = observedSegmentDelta > 0.03 &&
            (observedSegmentDelta <= observedSegmentWall + 1.5 + observedSegmentWall * 0.05 ||
             (observedAnchorDelta > 0.03 &&
              observedAnchorDelta <= observedAnchorWall + 1.5 + observedAnchorWall * 0.05))
        let previousRate = current.lastRate
        let wasRatePlaying = previousRate > 0.05
        if ratePlaying {
            current.everRatePlaying = true
            current.explicitPaused = false
        } else if !isNew && wasRatePlaying {
            // Observed pause transition: stop the disc now, and keep
            // paused wall time out of the anchor reconciliation.
            // Latch even if this sample's elapsed advanced (that is
            // usually just the advance up to the pause moment); if
            // later samples keep advancing commensurately it is
            // rate=0 playback and the branch below unlatches.
            current.explicitPaused = true
            current.progressPlaying = false
        } else if current.explicitPaused && commensurateAdvance {
            // Elapsed resumed advancing despite rate=0: real playback.
            current.explicitPaused = false
            appendLog(String(format: "elapsed 继续推进，解除显式暂停（rate=0 播放）: %@ - %@ | rate %.2f 进度 %.1fs | %@",
                             current.title, current.artist, rate, elapsed, appStateLabel))
        }
        if !isNew && wasRatePlaying != ratePlaying {
            appendLog(String(format: "rate 跳变: %.2f→%.2f | %@ - %@ | 进度 %.1fs | %@ | confirmed:%@ explicitPaused:%@",
                             previousRate, rate, current.title, current.artist,
                             elapsed, appStateLabel,
                             current.confirmed ? "是" : "否",
                             current.explicitPaused ? "是" : "否"))
        }
        if current.explicitPaused && current.everRatePlaying && !commensurateAdvance {
            // Anchor forward while explicitly paused (frozen or seek
            // samples alike): a later seek/resume reconciles from
            // here, so paused time can never fund back-credit. Only
            // an observed transition gets this treatment -- a track
            // that has only ever reported rate=0 keeps its anchor so
            // the stale-jump back-credit path still works, and a
            // stalled tick (process suspended) observes no pause, so
            // genuine playback during the stall still reconciles.
            current.progressAnchorAt = now
            current.progressAnchorElapsed = elapsed
            current.creditedSinceAnchor = 0
            if !current.confirmed {
                current.firstSeenAt = now
                current.firstElapsed = elapsed
            }
        }

        if !current.confirmed {
            // Coda 有时长时间报 rate=0 且 NowPlaying 进度冻结（如整首歌 91s
            // 后才刷新到 90.3s），只靠 rate 会迟迟不确认、已听从确认时刻起算
            // 导致漏报。因此进度推进本身也作为播放证据，并对迟到确认补计：
            // 自首次检测以来进度增量不超过墙钟流逝（+容差）说明一直在播，
            // 补计增量；增量远超墙钟是 seek 跳过，只计最近一段真实推进。
            let segmentDelta = elapsed - current.lastElapsed
            let segmentWall = max(0.0, now - current.lastObservedAt)
            let progressAdvanced = segmentDelta > 0.03
            let plausibleAdvance = progressAdvanced &&
                segmentDelta <= segmentWall * 4.0 + 2.0
            let anchorWall = max(0.0, now - current.firstSeenAt)
            let anchorDelta = elapsed - current.firstElapsed
            let staleJumpPlaying = progressAdvanced && anchorDelta > 0.03 &&
                anchorDelta <= anchorWall + 1.5 + anchorWall * 0.05
            let backgroundPlaying = ratePlaying && (inBackground || (gHasSeenPlayback && appState != .active))
            // While explicitly paused, only a commensurate advance may
            // confirm: the looser plausibleAdvance window would let a
            // paused seek confirm and back-credit the seek distance.
            if ((ratePlaying && progressAdvanced) || plausibleAdvance ||
                staleJumpPlaying || backgroundPlaying) &&
                (!current.explicitPaused || commensurateAdvance) {
                var backCredit = 0.0
                if anchorDelta > 0.03 &&
                    anchorDelta <= anchorWall + 1.5 + anchorWall * 0.05 {
                    backCredit = anchorDelta
                } else if plausibleAdvance {
                    backCredit = segmentDelta
                }
                if current.duration > 1.0 {
                    backCredit = min(backCredit, current.duration)
                }
                current.confirmed = true
                gHasSeenPlayback = true
                // 补计时把确认时刻回推到实际开始附近，listened_at 才准确；
                // 无补计时仍为确认时刻，不被 seek 后的 elapsed 污染。
                current.confirmedAt = now - backCredit
                current.startedAt = now - max(0.0, elapsed)
                current.lastProgressAt = now
                // Only a commensurate advance (or live rate) refreshes
                // the still-advancing window; a seek jump must not
                // spin the disc for the next 4s.
                if commensurateAdvance || ratePlaying {
                    current.lastAdvanceAt = now
                }
                current.lastObservedAt = now
                current.lastElapsed = elapsed
                current.lastRate = rate
                current.listenedSeconds = backCredit
                current.progressAnchorAt = now
                current.progressAnchorElapsed = elapsed
                current.creditedSinceAnchor = 0
                current.progressPlaying = commensurateAdvance && !current.explicitPaused
                appendLog(String(format: "confirmed 变化: false→true | %@ - %@ | rate %.2f 进度 %.1fs | %@",
                                 current.title, current.artist, rate, elapsed, appStateLabel))
                let source = (backgroundPlaying && !progressAdvanced) ? "后台判定"
                    : (staleJumpPlaying && !plausibleAdvance ? "进度补计" : "进度推进")
                appendLog(String(format: "▶ 开始播放（%@）: %@ - %@ | 时长 %.0fs | 进度 %.1fs%@",
                                 source, current.title, current.artist, current.duration, elapsed,
                                 backCredit > 1.0 ? String(format: " | 补计已听 %.0fs", backCredit) : ""))
                persistCurrentTrack(force: true)
                sendPlayingNowIfNeeded(for: current)
                // 补计后可能已达门槛（如听了大半才确认），立即提交 single。
                maybeSubmitCurrentTrack()
                postStateChange()
            } else {
                current.lastElapsed = elapsed
                current.lastObservedAt = now
                current.lastRate = rate
                syncFloatingRecord()
            }
            return
        }

        // 已听对账：rate>0 时墙钟结算已在 creditCurrentTrackUpToNow 计入；
        // rate=0 时靠进度推进计入。进度冻结后跳变时用锚点对账：锚点以来
        // 增量不超过墙钟（+容差）是信息陈旧期间的真实播放，补齐差额；
        // 增量远超墙钟是 seek，跳过部分不计。creditedSinceAnchor 防重复补计。
        let segmentDelta = elapsed - current.lastElapsed
        if segmentDelta > 0.03 {
            // Only commensurate advances refresh the spin window: a
            // paused seek jump fits neither sample nor anchor wall
            // clock and must not spin the disc or look like playback.
            if commensurateAdvance && !current.explicitPaused {
                current.lastAdvanceAt = now
                current.progressPlaying = true
            } else if !ratePlaying {
                current.progressPlaying = false
            }
            let anchorWall = max(0.0, now - current.progressAnchorAt)
            let anchorDelta = elapsed - current.progressAnchorElapsed
            if anchorDelta > 0.03 &&
                anchorDelta <= anchorWall + 1.5 + anchorWall * 0.05 {
                var extra = anchorDelta - current.creditedSinceAnchor
                if current.duration > 1.0 {
                    extra = min(extra, max(0.0, current.duration + 5.0 - current.listenedSeconds))
                }
                if extra > 0.03 {
                    current.listenedSeconds += extra
                    if extra > 3.0 {
                        appendLog(String(format: "进度补计已听 +%.0fs（累计 %.0fs）: %@ - %@",
                                         extra, current.listenedSeconds,
                                         current.title, current.artist))
                    }
                }
            }
            current.progressAnchorAt = now
            current.progressAnchorElapsed = elapsed
            current.creditedSinceAnchor = 0
        } else if segmentDelta < -0.03 {
            // 拖回/seek 回退：重置锚点，后续推进重新对账（重播判定在上方）。
            current.progressAnchorAt = now
            current.progressAnchorElapsed = elapsed
            current.creditedSinceAnchor = 0
        } else if !ratePlaying && now - current.lastAdvanceAt > 4.0 {
            // Unified with the disc still-advancing window (was 2.5s).
            current.progressPlaying = false
        }
        current.lastObservedAt = now
        current.lastElapsed = elapsed
        current.lastRate = rate
        // playing_now 失败后 playingNowSent 会被重置，播放中（含暂停恢复后的
        // 下一次 tick/swizzle）在此补发；尝试间隔由 lastPlayingNowAttemptAt 节流。
        // rate=0 但进度推进同样视为播放中。
        if ratePlaying || current.progressPlaying { sendPlayingNowIfNeeded(for: current) }
        maybeSubmitCurrentTrack()
        persistCurrentTrack(force: false)
        syncFloatingRecord()
    }

    private func finishCurrentTrack(reason: String) {
        guard let cur = currentTrack else { return }
        creditCurrentTrackUpToNow()
        maybeSubmitCurrentTrack()
        if cur.confirmed {
            appendLog(String(format: "结束播放（%@）: %@ - %@ | 已听 %.0fs | 已上报:%@",
                             reason, cur.title, cur.artist, cur.listenedSeconds,
                             cur.submitted ? "是" : "否"))
        }
        currentTrack = nil
        optimisticDiscPlaying = nil
        optimisticDiscUntil = 0
        clearPersistedCurrentTrack()
        postStateChange()
    }

    // MARK: Current track persistence

    /// 已确认曲目的身份、listened_at、已听秒数与 submitted 落盘，进程被杀/重启后
    /// 恢复，避免已提交曲目重复上报、未达门槛的已听时长丢失。非 force 时 5s 节流。
    private func persistCurrentTrack(force: Bool) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.persistCurrentTrack(force: force) }
            return
        }
        guard let cur = currentTrack, cur.confirmed else { return }
        let now = lbNow()
        if !force && now - lastTrackPersistAt < 5.0 { return }
        lastTrackPersistAt = now
        let dict: [String: Any] = [
            "v": NSNumber(value: 1),
            "title": cur.title,
            "artist": cur.artist,
            "album": cur.album,
            "lastRawTitle": cur.lastRawTitle,
            "duration": NSNumber(value: cur.duration),
            "lastElapsed": NSNumber(value: cur.lastElapsed),
            "listenedSeconds": NSNumber(value: cur.listenedSeconds),
            "startedAt": NSNumber(value: cur.startedAt),
            "confirmedAt": NSNumber(value: cur.confirmedAt),
            "listenedAt": NSNumber(value: cur.listenedAt),
            "submitted": NSNumber(value: cur.submitted),
            "savedAt": NSNumber(value: now)
        ]
        UserDefaults.standard.set(dict, forKey: kLBCurrentTrackKey)
    }

    private func clearPersistedCurrentTrack() {
        lastTrackPersistAt = 0
        UserDefaults.standard.removeObject(forKey: kLBCurrentTrackKey)
    }

    /// 启动恢复：超过 2 小时、时间异常或无标题的记录直接丢弃。恢复后 lastRate=0，
    /// 不把进程死亡期间的时间计入已听；playingNowSent 不恢复，播放中会重新补发。
    /// 若首个播放信息与恢复曲目不匹配，observeInfo 的切歌判定会结束它
    /// （已 submitted 的不会重复提交，未提交但已达门槛的会补交一次）。
    private func restorePersistedCurrentTrack() {
        let d = UserDefaults.standard
        guard let dict = d.dictionary(forKey: kLBCurrentTrackKey) else { return }
        let now = lbNow()
        let savedAt = lbDouble(dict["savedAt"])
        let title = lbString(dict["title"])
        guard !title.isEmpty, savedAt > 0,
              now - savedAt <= kLBCurrentTrackRestoreMaxAge, savedAt - now <= 300.0 else {
            d.removeObject(forKey: kLBCurrentTrackKey)
            return
        }
        let track = LBTrackState()
        track.title = title
        track.artist = lbString(dict["artist"])
        track.album = lbString(dict["album"])
        track.lastRawTitle = lbString(dict["lastRawTitle"]).isEmpty ? title : lbString(dict["lastRawTitle"])
        track.duration = max(0.0, lbDouble(dict["duration"]))
        track.lastElapsed = max(0.0, lbDouble(dict["lastElapsed"]))
        track.listenedSeconds = max(0.0, lbDouble(dict["listenedSeconds"]))
        track.startedAt = lbDouble(dict["startedAt"])
        track.confirmedAt = lbDouble(dict["confirmedAt"])
        if track.confirmedAt <= 0 { track.confirmedAt = track.startedAt > 0 ? track.startedAt : savedAt }
        track.listenedAt = lbManagerIntClamped(lbDouble(dict["listenedAt"]))
        track.submitted = lbBool(dict["submitted"])
        track.confirmed = true
        track.playingNowSent = false
        track.lastRate = 0
        track.lastObservedAt = now
        track.lastProgressAt = now
        // Unknown whether playback survived the restart: no
        // still-advancing credit, so the disc stays still until a
        // live rate or a commensurate advance is observed.
        track.lastAdvanceAt = 0
        track.firstSeenAt = now
        track.firstElapsed = track.lastElapsed
        track.progressAnchorAt = now
        track.progressAnchorElapsed = track.lastElapsed
        currentTrack = track
        appendLog(String(format: "恢复上次曲目状态: %@ - %@ | 已听 %.0fs | 已上报:%@ | confirmed:true rate 0.00 进度 %.1fs",
                         track.title, track.artist, track.listenedSeconds,
                         track.submitted ? "是" : "否", track.lastElapsed))
    }

    private func thresholdSeconds(for track: LBTrackState) -> Double {
        // 未知时长无法按比例计算：120s 实际收听已是充分证据（远超误触/试听），
        // 又不像 240s 那样让无时长元数据的短歌/直播片段永远达不到门槛。
        let threshold = track.duration > 0.5
            ? min(track.duration * thresholdPercent / 100.0, 240.0)
            : 120.0
        return max(1.0, threshold)
    }

    private func sendPlayingNowIfNeeded(for track: LBTrackState) {
        guard track.confirmed, !track.playingNowSent else { return }
        guard isEnabled, playingNowEnabled else { return }
        if token.isEmpty {
            if !track.missingTokenLogged {
                track.missingTokenLogged = true
                appendLog("尚未配置 ListenBrainz Token，跳过上报（点 LB 悬浮球配置）", isError: true)
                lastError = "未配置 Token"
                updateFloatingButtonAppearance()
                postStateChange()
            }
            return
        }
        let now = lbNow()
        if track.lastPlayingNowAttemptAt > 0 &&
            now - track.lastPlayingNowAttemptAt < kLBPlayingNowRetryInterval {
            return
        }
        track.lastPlayingNowAttemptAt = now
        let attemptAt = now
        track.playingNowSent = true
        let item = itemForTrack(track, playedNow: true, listenedAt: 0)
        let label = "\(track.title) - \(track.artist)"
        submitListen(type: "playing_now", item: item, label: label, isSingle: false,
                     enqueueOnFailure: false) { [weak self] outcome, _ in
            guard let self = self else { return }
            switch outcome {
            case .success:
                self.lastError = nil
            case .retryable:
                // 可重试失败（含账号切换丢弃）：重置标记，播放中的下一次
                // tick/swizzle 或暂停恢复时补发，间隔由上方 30s 节流防刷屏。
                // 若期间已发起新尝试（attemptAt 变化），旧回调不得重置新标记。
                if track.lastPlayingNowAttemptAt == attemptAt {
                    track.playingNowSent = false
                }
            case .permanent:
                // 服务端明确拒绝则不反复补发；重新登录 Token 时会重置标记。
                break
            }
            self.postStateChange()
        }
    }

    private func maybeSubmitCurrentTrack() {
        guard let cur = currentTrack, cur.confirmed, !cur.submitted else { return }
        guard isEnabled else { return }
        if token.isEmpty {
            if !cur.missingTokenLogged {
                cur.missingTokenLogged = true
                appendLog("尚未配置 ListenBrainz Token，跳过上报（点 LB 悬浮球配置）", isError: true)
                lastError = "未配置 Token"
                updateFloatingButtonAppearance()
            }
            return
        }
        let threshold = thresholdSeconds(for: cur)
        if cur.listenedSeconds + 0.25 < threshold { return }
        cur.submitted = true
        // listened_at 口径：取插件实际确认开始播放的时刻 confirmedAt。
        // 理论开始 startedAt（确认时刻 - elapsed）会被拖动进度污染，回溯等于
        // 把没听过的时间算进去；confirmedAt 只差确认延迟（通常数秒），且随
        // 曲目状态持久化，重启恢复同一值、submitted 标记保证不重复上报。
        let listenedBase = cur.confirmedAt > 0 ? cur.confirmedAt : cur.startedAt
        cur.listenedAt = lbManagerIntClamped(floor(listenedBase))
        persistCurrentTrack(force: true)
        let label = "\(cur.title) - \(cur.artist)"
        appendLog(String(format: "达到上报门槛（已听 %.0fs / 门槛 %.0fs），提交 single: %@",
                         cur.listenedSeconds, threshold, label))
        let item = itemForTrack(cur, playedNow: false, listenedAt: cur.listenedAt)
        submitListen(type: "single", item: item, label: label, isSingle: true,
                     enqueueOnFailure: true) { [weak self] outcome, _ in
            guard let self = self else { return }
            if outcome == .success { self.lastError = nil }
            self.postStateChange()
        }
    }

    private func itemForTrack(_ track: LBTrackState, playedNow: Bool, listenedAt: Int) -> [String: Any] {
        var additional: [String: Any] = [
            "media_player": "Coda",
            "music_service": "coda",
            "submission_client": kLBClientName,
            "submission_client_version": kLBVersion
        ]
        if track.duration > 0.0 {
            additional["duration"] = NSNumber(value: lbManagerIntClamped(track.duration.rounded()))
        }
        var metadata: [String: Any] = [
            "artist_name": track.artist.isEmpty ? "Unknown artist" : track.artist,
            "track_name": track.title.isEmpty ? "Unknown track" : track.title,
            "additional_info": additional
        ]
        if !track.album.isEmpty { metadata["release_name"] = track.album }
        if playedNow {
            return ["track_metadata": metadata]
        }
        return ["listened_at": NSNumber(value: listenedAt), "track_metadata": metadata]
    }

    // MARK: ListenBrainz API

    func validateAndSaveToken(_ rawToken: String, completion: ((Bool, String) -> Void)?) {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty {
            completion?(false, "请输入 ListenBrainz User Token。")
            return
        }
        guard let url = URL(string: kLBAPIBase + "/1/validate-token") else {
            completion?(false, "无法生成请求地址。")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15.0
        req.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let generationAtStart = accountGeneration

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let valid = (json?["valid"] as? Bool) ?? ((json?["valid"] as? NSNumber)?.boolValue ?? false)
            let ok = error == nil && status >= 200 && status < 300 && valid
            DispatchQueue.main.async {
                guard let self = self else { return }
                if generationAtStart != self.accountGeneration {
                    // 校验期间账号已被保存/清除：旧校验结果不得覆盖新账号状态。
                    // 若当前保存的正是本次 Token（重复点击），按已登录处理。
                    if ok && self.token == token {
                        let name = self.userName.isEmpty ? "ListenBrainz" : self.userName
                        completion?(true, "已登录 ListenBrainz：\(name)")
                    } else {
                        self.appendLog("Token 校验结果已忽略（账号状态已变化）", isError: true)
                        completion?(false, "账号状态已变化，已忽略本次校验结果。")
                    }
                    return
                }
                if ok {
                    var name = lbString(json?["user_name"])
                    if name.isEmpty { name = "ListenBrainz" }
                    let previousToken = self.token
                    let previousUser = self.userName
                    self.storeToken(token)
                    UserDefaults.standard.set(name, forKey: kLBUserNameKey)
                    // Only an account change clears the offline queue:
                    // rotating the token for the same user must keep
                    // pending listens queued under that account. (A
                    // stored token with no stored user name cannot be
                    // proven same-account, so that still clears.)
                    if !previousToken.isEmpty && previousUser != name {
                        self.clearPendingQueue(reason: "切换 ListenBrainz 账号")
                    } else if !previousToken.isEmpty && previousToken != token
                                && !self.pendingQueue.isEmpty {
                        self.appendLog("同账号轮换 Token，保留待重试队列（\(self.pendingQueue.count) 条）")
                    }
                    self.lastError = nil
                    self.appendLog("Token 校验成功，已登录: \(name)")
                    self.updateFloatingButtonAppearance()
                    self.postStateChange()
                    self.flushPendingQueue()
                    if let cur = self.currentTrack, cur.confirmed {
                        // 新账号/新 Token 下重新发送 playing_now（旧账号的已发送标记作废）。
                        cur.playingNowSent = false
                        cur.lastPlayingNowAttemptAt = 0
                        cur.missingTokenLogged = false
                        self.sendPlayingNowIfNeeded(for: cur)
                        self.maybeSubmitCurrentTrack()
                    }
                    completion?(true, "已登录 ListenBrainz：\(name)")
                } else {
                    let detail: String
                    if let error = error {
                        detail = error.localizedDescription
                    } else if status == 401 {
                        detail = "Token 无效（HTTP 401）"
                    } else {
                        let trimmed = text.count > 160 ? String(text.prefix(160)) : text
                        detail = "HTTP \(status) \(trimmed)"
                    }
                    self.lastError = detail
                    self.appendLog("Token 校验失败: \(detail)", isError: true)
                    self.updateFloatingButtonAppearance()
                    self.postStateChange()
                    completion?(false, detail)
                }
            }
        }
        task.resume()
    }

    private func submitListen(type: String,
                              item: [String: Any],
                              label: String,
                              isSingle: Bool,
                              enqueueOnFailure: Bool,
                              completion: ((LBSubmitOutcome, String?) -> Void)?) {
        // 发起时绑定账号代次与用户名：回调时账号已切换则丢弃结果、不入队，
        // 避免旧账号的失败记录被新账号的队列重试上报。
        let generationAtStart = accountGeneration
        let userNameAtStart = userName
        let token = self.token
        if token.isEmpty {
            completion?(.permanent, "缺少 Token")
            return
        }
        let body: [String: Any] = ["listen_type": type, "payload": [item]]
        guard let json = try? JSONSerialization.data(withJSONObject: body) else {
            appendLog("构造 \(type) 请求失败: JSON 编码失败", isError: true)
            completion?(.permanent, "JSON 编码失败")
            return
        }
        guard let url = URL(string: kLBAPIBase + "/1/submit-listens") else {
            completion?(.permanent, "无法生成请求地址。")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15.0
        req.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = json

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard generationAtStart == self.accountGeneration &&
                        userNameAtStart == self.userName else {
                    self.appendLog("\(type) 结果已丢弃（账号已切换）: \(label)")
                    completion?(.retryable, "账号已切换，结果已丢弃")
                    self.postStateChange()
                    return
                }
                let ok = error == nil && status >= 200 && status < 300
                if ok {
                    self.appendLog("\(type) 成功 (HTTP \(status)): \(label)")
                    self.lastError = nil
                    completion?(.success, nil)
                } else {
                    let detail: String
                    if let error = error {
                        detail = error.localizedDescription
                    } else {
                        let trimmed = text.count > 180 ? String(text.prefix(180)) : text
                        detail = "HTTP \(status) \(trimmed)"
                    }
                    let outcome: LBSubmitOutcome
                    if error != nil || status == 0 || status == 408 || status == 429 || status >= 500 {
                        outcome = .retryable
                    } else {
                        outcome = .permanent
                    }
                    self.appendLog("\(type) 失败: \(detail) | \(label)", isError: true)
                    self.lastError = detail
                    if enqueueOnFailure && isSingle && outcome == .retryable {
                        self.enqueuePendingItem(item, label: label)
                    }
                    completion?(outcome, detail)
                }
                self.postStateChange()
            }
        }
        task.resume()
    }

    // 队列条目为包装格式 {"_lb_id": UUID, "item": payload}，UUID 不进入 API payload；
    // 旧版本持久化的是裸 payload item，读取时 normalizedPendingEntry 容错补 UUID。
    private static func normalizedPendingEntry(_ entry: [String: Any]) -> [String: Any] {
        if entry["item"] as? [String: Any] != nil {
            var copy = entry
            if lbString(copy["_lb_id"]).isEmpty {
                copy["_lb_id"] = UUID().uuidString
            }
            return copy
        }
        let wrapped: [String: Any] = ["_lb_id": UUID().uuidString, "item": entry]
        return wrapped
    }

    private static func pendingEntryID(_ entry: [String: Any]) -> String {
        lbString(entry["_lb_id"])
    }

    private static func pendingPayloadItem(_ entry: [String: Any]) -> [String: Any] {
        if let item = entry["item"] as? [String: Any] { return item }
        return entry
    }

    private func enqueuePendingItem(_ item: [String: Any], label: String) {
        if pendingQueue.count >= kLBMaxPending {
            // 满员时删最旧的非发送中条目，绝不删 in-flight 项（其回调还要按 ID 对账）。
            if let idx = pendingQueue.firstIndex(where: {
                !inFlightPendingIDs.contains(Self.pendingEntryID($0))
            }) {
                pendingQueue.remove(at: idx)
            } else {
                appendLog("待重试队列已满且均为发送中，丢弃新记录: \(label)", isError: true)
                return
            }
        }
        let wrapped: [String: Any] = ["_lb_id": UUID().uuidString, "item": item]
        pendingQueue.append(wrapped)
        UserDefaults.standard.set(pendingQueue, forKey: kLBPendingKey)
        appendLog("已加入待重试队列（\(pendingQueue.count) 条）: \(label)")
    }

    private func label(forPendingEntry entry: [String: Any]) -> String {
        let md = Self.pendingPayloadItem(entry)["track_metadata"] as? [String: Any]
        let title = lbString(md?["track_name"])
        let artist = lbString(md?["artist_name"])
        if title.isEmpty { return "待重试记录" }
        return "\(title) - \(artist)"
    }

    private func flushPendingQueue() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.flushPendingQueue() }
            return
        }
        if flushingPending || pendingQueue.isEmpty { return }
        if token.isEmpty { return }
        let entry = pendingQueue[0]
        let entryID = Self.pendingEntryID(entry)
        let item = Self.pendingPayloadItem(entry)
        let label = self.label(forPendingEntry: entry)
        let generation = accountGeneration
        flushingPending = true
        activeFlushID = entryID
        inFlightPendingIDs.insert(entryID)
        lastFlushAttempt = lbNow()
        submitListen(type: "single", item: item, label: label, isSingle: false,
                     enqueueOnFailure: false) { [weak self] outcome, _ in
            guard let self = self else { return }
            self.inFlightPendingIDs.remove(entryID)
            // 只有仍是当前 flush 时才复位状态，避免旧回调误关新账号的 flush。
            let wasActiveFlush = self.activeFlushID == entryID
            if wasActiveFlush {
                self.activeFlushID = nil
                self.flushingPending = false
            }
            guard generation == self.accountGeneration else {
                // 账号已切换（队列多半已清空）或同账号重新保存 Token（条目仍在队首）：
                // 只要当前没有别的 flush 在跑且队列非空，就以新代次重新 flush。
                if !self.flushingPending && !self.pendingQueue.isEmpty {
                    DispatchQueue.main.async { self.flushPendingQueue() }
                }
                return
            }
            switch outcome {
            case .success, .permanent:
                self.flushFailures = 0
                self.flushDelay = 60.0
                // 只删自己发送的那一条（按 UUID），不误删期间入队/移位的新条目。
                if let idx = self.pendingQueue.firstIndex(where: {
                    Self.pendingEntryID($0) == entryID
                }) {
                    self.pendingQueue.remove(at: idx)
                    UserDefaults.standard.set(self.pendingQueue, forKey: kLBPendingKey)
                    if outcome == .success {
                        self.appendLog("待重试队列剩余 \(self.pendingQueue.count) 条")
                    } else {
                        self.appendLog("待重试记录被服务端拒绝，已丢弃（剩余 \(self.pendingQueue.count) 条）: \(label)", isError: true)
                    }
                }
                if !self.pendingQueue.isEmpty {
                    DispatchQueue.main.async { self.flushPendingQueue() }
                }
            case .retryable:
                self.flushFailures += 1
                let exponent = Double(min(self.flushFailures - 1, 4))
                self.flushDelay = min(600.0, 60.0 * pow(2.0, exponent))
                self.lastFlushAttempt = lbNow()
                self.appendLog("待重试队列将 \(lbManagerIntClamped(self.flushDelay)) 秒后重试（连续失败 \(self.flushFailures) 次）")
            }
        }
    }

    // MARK: Status

    var statusText: String {
        var s = ""
        if token.isEmpty {
            s += "账号：未配置 Token\n"
        } else if !userName.isEmpty {
            s += "账号：\(userName)\n"
        } else {
            s += "账号：已保存 Token\n"
        }
        if !isEnabled {
            s += "自动上报：已关闭"
        } else if let cur = currentTrack {
            if !cur.confirmed {
                s += "播放：检测到「\(cur.title) - \(cur.artist)」，等待真实播放…"
            } else {
                let threshold = thresholdSeconds(for: cur)
                s += String(format: "正在播放：%@ - %@\n已听 %.0fs / 门槛 %.0fs%@",
                            cur.title, cur.artist, cur.listenedSeconds, threshold,
                            cur.submitted ? "（已提交）" : "")
                if cur.listenedSeconds < threshold && !cur.submitted {
                    s += String(format: "\n距离上报还差 %.0fs", max(0.0, threshold - cur.listenedSeconds))
                }
            }
        } else {
            s += "播放：暂未检测到播放"
        }
        if let err = lastError, !err.isEmpty {
            s += "\n最近错误：\(err)"
        }
        return s
    }
}

// MARK: - Constructor & NowPlaying swizzle

private func lbInstallNowPlayingSwizzle() {
    if gSwizzleInstalled { return }
    gSwizzleInstalled = true
    let cls: AnyClass? = NSClassFromString("MPNowPlayingInfoCenter")
    let sel = NSSelectorFromString("setNowPlayingInfo:")
    guard let cls = cls, let method = class_getInstanceMethod(cls, sel) else {
        NSLog("[CodaLB] WARNING: setNowPlayingInfo: not found; falling back to 1s polling")
        return
    }
    let original = unsafeBitCast(method_getImplementation(method), to: SetNowPlayingInfoIMP.self)
    gOrigSetNowPlayingInfo = original
    let replacement: SetNowPlayingInfoIMP = { object, cmd, info in
        gOrigSetNowPlayingInfo?(object, cmd, info)
        let copy = info as? [String: Any]
        gSwizzleLock.lock()
        gPendingNowPlayingInfo = copy
        gHasPendingNowPlayingInfo = true
        if gNowPlayingDispatchScheduled {
            gSwizzleLock.unlock()
            return
        }
        gNowPlayingDispatchScheduled = true
        gSwizzleLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + kLBSwizzleCoalesceInterval) {
            gSwizzleLock.lock()
            let latest: [String: Any]? = gHasPendingNowPlayingInfo ? gPendingNowPlayingInfo : nil
            gPendingNowPlayingInfo = nil
            gHasPendingNowPlayingInfo = false
            gNowPlayingDispatchScheduled = false
            gSwizzleLock.unlock()
            CodaLBManager.shared.observeInfo(latest)
        }
    }
    gSwizzledSetNowPlayingInfoIMP = replacement
    if let impl = gSwizzledSetNowPlayingInfoIMP {
        method_setImplementation(method, unsafeBitCast(impl, to: IMP.self))
        NSLog("[CodaLB] MPNowPlayingInfoCenter setNowPlayingInfo: swizzled")
    }
}

@_cdecl("CodaLBInit")
public func CodaLBInit() {
    autoreleasepool {
        guard ProcessInfo.processInfo.processName == "CodaIOS" else { return }
        lbInstallNowPlayingSwizzle()
        DispatchQueue.main.async {
            CodaLBManager.shared.start()
        }
    }
}