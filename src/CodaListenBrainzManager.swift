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

let kLBVersion = "2.2.5" // spinning record floating disc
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

private let lbTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss"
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
    SecItemDelete(base as CFDictionary)
    var attrs = base
    attrs[kSecValueData as String] = Data(token.utf8)
    attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
}

private func lbKeychainDeleteToken() {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kLBKeychainService,
        kSecAttrAccount as String: kLBKeychainAccount
    ]
    SecItemDelete(query as CFDictionary)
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
            let r = radius * (0.495 + 0.472 * t)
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

        // Soft diagonal gloss bands, like the translucent record reference.
        // Only a faint sheen rotates with the disc; the main diagonal
        // gloss lives in LBVinylGlossView outside the rotator so the light
        // source stays fixed while the grooves spin underneath.
        drawGlossBand(ctx: ctx, center: center, radius: radius, angle: -CGFloat.pi / 4.0,
                      peak: 0.34, alpha: 0.06, spread: 0.30)

        let innerHalo = UIBezierPath(ovalIn: CGRect(x: center.x - radius * 0.50,
                                                    y: center.y - radius * 0.50,
                                                    width: radius, height: radius))
        innerHalo.lineWidth = 1.0
        UIColor(white: 1.0, alpha: 0.13).setStroke()
        innerHalo.stroke()

        // Crisp rim reflections keep the 70pt disc readable.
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

    private func drawGlossBand(ctx: CGContext, center: CGPoint, radius: CGFloat,
                               angle: CGFloat, peak: CGFloat, alpha: CGFloat, spread: CGFloat) {
        let circle = UIBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                 width: radius * 2.0, height: radius * 2.0))
        ctx.saveGState()
        circle.addClip()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: angle)
        let colors = [
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: alpha).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor
        ] as CFArray
        let lower = max(0.0, peak - spread)
        let upper = min(1.0, peak + spread)
        let mid1 = max(0.0, peak - spread * 0.45)
        let mid2 = min(1.0, peak + spread * 0.45)
        let locations: [CGFloat] = [0.0, lower, mid1, mid2, 1.0]
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: colors, locations: locations) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: -radius),
                                   end: CGPoint(x: 0, y: radius), options: [])
        }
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
            let r = radius * (0.50 + 0.455 * t)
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

        // Soft glassy diagonal highlight across the frosted surface.
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: -CGFloat.pi / 4.0)
        let glossColors = [
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: dark ? 0.24 : 0.16).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor
        ] as CFArray
        if let gloss = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: glossColors, locations: [0.0, 0.14, 0.34, 0.62, 1.0]) {
            ctx.drawLinearGradient(gloss, start: CGPoint(x: 0, y: -radius),
                                   end: CGPoint(x: 0, y: radius), options: [])
        }
        ctx.restoreGState()
        ctx.restoreGState()

        let rim = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.55, dy: 0.55))
        rim.lineWidth = 1.1
        ringStroke(0.42).setStroke()
        rim.stroke()
        let inner = UIBezierPath(ovalIn: CGRect(x: center.x - radius * 0.495,
                                                y: center.y - radius * 0.495,
                                                width: radius * 0.99, height: radius * 0.99))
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

private final class LBGlassSheenView: UIView {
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
        let w = bounds.width
        let h = bounds.height
        if w <= 0 || h <= 0 { return }
        let space = CGColorSpaceCreateDeviceRGB()

        let edge = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        let dark = traitCollection.userInterfaceStyle == .dark
        let edgeColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.26)
                : UIColor(white: 0.0, alpha: 0.10)
        }
        edgeColor.setStroke()
        edge.lineWidth = 1.0
        edge.stroke()

        ctx.saveGState()
        let rimPath = UIBezierPath(ovalIn: bounds.insetBy(dx: 1.25, dy: 1.25))
        ctx.addPath(rimPath.cgPath)
        ctx.setLineWidth(1.5)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let rimColors = [
            UIColor(white: 1.0, alpha: dark ? 0.96 : 0.55).cgColor,
            UIColor(white: 1.0, alpha: 0.20).cgColor,
            UIColor(white: 1.0, alpha: dark ? 0.70 : 0.38).cgColor,
            UIColor(white: 1.0, alpha: 0.12).cgColor
        ] as CFArray
        if let rimGrad = CGGradient(colorsSpace: space, colors: rimColors, locations: nil) {
            ctx.drawLinearGradient(rimGrad, start: .zero, end: CGPoint(x: w, y: h),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx.restoreGState()

        ctx.saveGState()
        let glossClip = UIBezierPath(ovalIn: CGRect(x: w * 0.15, y: h * 0.075, width: w * 0.70, height: h * 0.36))
        glossClip.addClip()
        let glossColors = [
            UIColor(white: 1.0, alpha: dark ? 0.62 : 0.34).cgColor,
            UIColor(white: 1.0, alpha: 0.0).cgColor
        ] as CFArray
        if let glossGrad = CGGradient(colorsSpace: space, colors: glossColors, locations: nil) {
            ctx.drawLinearGradient(glossGrad,
                                   start: CGPoint(x: w * 0.5, y: h * 0.06),
                                   end: CGPoint(x: w * 0.5, y: h * 0.48),
                                   options: [])
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: dark ? 0.36 : 0.20).cgColor)
        ctx.setLineWidth(1.1)
        ctx.addArc(center: CGPoint(x: w / 2.0, y: h / 2.0), radius: w / 2.0 - 3.0,
                   startAngle: CGFloat.pi * 0.22, endAngle: CGFloat.pi * 0.78, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }
}


/// Fixed diagonal gloss + rim light for the vinyl material. Kept outside
/// the rotator so highlights do not spin with the disc.
private final class LBVinylGlossView: UIView {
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
        // Two soft diagonal light bands (upper-left key light, faint bounce).
        for (angle, peak, alpha, spread) in [(-CGFloat.pi / 4.0, CGFloat(0.32), CGFloat(0.26), CGFloat(0.30)),
                                             (CGFloat.pi * 0.75, CGFloat(0.44), CGFloat(0.09), CGFloat(0.26))] {
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: angle)
            let colors = [
                UIColor(white: 1.0, alpha: 0.0).cgColor,
                UIColor(white: 1.0, alpha: 0.0).cgColor,
                UIColor(white: 1.0, alpha: alpha).cgColor,
                UIColor(white: 1.0, alpha: 0.0).cgColor,
                UIColor(white: 1.0, alpha: 0.0).cgColor
            ] as CFArray
            let locations: [CGFloat] = [0.0, max(0.0, peak - spread), peak,
                                        min(1.0, peak + spread), 1.0]
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: colors, locations: locations) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: -radius),
                                       end: CGPoint(x: 0, y: radius), options: [])
            }
            ctx.restoreGState()
        }
        // Edge translucency: light catching the bevel, strongest top-left.
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.55).cgColor)
        ctx.setLineWidth(1.4)
        ctx.addArc(center: center, radius: radius - 0.9,
                   startAngle: -CGFloat.pi * 0.95, endAngle: -CGFloat.pi * 0.45, clockwise: false)
        ctx.strokePath()
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.20).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addArc(center: center, radius: radius - 0.9,
                   startAngle: CGFloat.pi * 0.05, endAngle: CGFloat.pi * 0.45, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
        ctx.restoreGState()
    }
}

private final class LBFloatingButton: UIButton, UIGestureRecognizerDelegate {
    static let diameter: CGFloat = 70.0
    private static let spinDuration: CFTimeInterval = 7.0
    private static let spinAnimationKey = "lb.disc.spin"

    var onTap: (() -> Void)?
    var onMoved: ((CGPoint) -> Void)?

    private let pan = UIPanGestureRecognizer()
    private var dragStartCenter: CGPoint = .zero
    private var dragMaxDistance: CGFloat = 0
    private var suppressTapUntil: Double = 0
    private var statusColor: UIColor = UIColor(white: 0.55, alpha: 1.0)
    private var material: String = ""
    private var spinning = false
    private var glassTint = UIColor(red: 0.96, green: 0.55, blue: 0.16, alpha: 1.0)
    private var tintTimer: Timer?

    private let glassBackdrop = UIVisualEffectView(effect: nil)
    private let rotator = UIView()
    private let vinylSurface = LBVinylSurfaceView()
    private let frostedRings = LBFrostedDiscRingsView()
    private let sheenView = LBGlassSheenView()
    private let vinylGloss = LBVinylGlossView()
    private let coverView = UIView()
    private let coverImageView = UIImageView()
    private let previousCoverImageView = UIImageView()
    private let placeholderView = LBDiscPlaceholderView()
    private let spindleView = UIView()
    private let statusDot = UIView()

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
        // Fixed-light overlays sit outside the rotator: grooves and cover
        // spin, highlights stay put like a real record under a lamp.
        addSubview(vinylGloss)
        addSubview(sheenView)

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

        spindleView.backgroundColor = UIColor(white: 0.06, alpha: 0.92)
        spindleView.layer.borderWidth = 0.6
        spindleView.isUserInteractionEnabled = false
        rotator.addSubview(spindleView)

        statusDot.isUserInteractionEnabled = false
        statusDot.backgroundColor = statusColor
        statusDot.layer.borderWidth = 2.0
        statusDot.layer.shadowColor = UIColor.black.cgColor
        statusDot.layer.shadowOpacity = 0.25
        statusDot.layer.shadowRadius = 2.0
        statusDot.layer.shadowOffset = CGSize(width: 0, height: 1.0)
        addSubview(statusDot)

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
        vinylGloss.frame = b
        sheenView.frame = b
        let coverSide = side * 0.44
        coverView.frame = CGRect(x: b.midX - coverSide / 2.0, y: b.midY - coverSide / 2.0,
                                 width: coverSide, height: coverSide)
        coverView.layer.cornerRadius = coverSide / 2.0
        coverImageView.frame = coverView.bounds
        previousCoverImageView.frame = coverView.bounds
        placeholderView.frame = coverView.bounds
        placeholderView.layer.cornerRadius = coverSide / 2.0
        let spindleSide: CGFloat = 5.0
        spindleView.frame = CGRect(x: b.midX - spindleSide / 2.0, y: b.midY - spindleSide / 2.0,
                                   width: spindleSide, height: spindleSide)
        spindleView.layer.cornerRadius = spindleSide / 2.0
        let dotSide: CGFloat = 10.0
        statusDot.frame = CGRect(x: b.width - dotSide - 1.0, y: b.height - dotSide - 1.0,
                                 width: dotSide, height: dotSide)
        statusDot.layer.cornerRadius = dotSide / 2.0
        layer.shadowPath = UIBezierPath(ovalIn: b).cgPath
    }

    func updateStatusColor(_ color: UIColor) {
        statusColor = color
        statusDot.backgroundColor = color
    }

    /// CGColor borders do not track dynamic colors, so resolve them for
    /// the current appearance and re-apply on appearance flips. The status
    /// dot ring uses systemBackground (white in light, black in dark) so
    /// the dot stays separated from the disc in both modes.
    private func applyAppearanceColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let isVinyl = material != kLBFloatingMaterialFrosted
        coverView.layer.borderColor = (isVinyl
            ? UIColor(white: 1.0, alpha: 0.72)
            : (dark ? UIColor(white: 1.0, alpha: 0.55)
                    : UIColor(white: 0.0, alpha: 0.20))).cgColor
        spindleView.layer.borderColor = UIColor(white: 1.0, alpha: 0.85).cgColor
        statusDot.layer.borderColor = UIColor.systemBackground
            .resolvedColor(with: traitCollection).cgColor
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
        vinylSurface.isHidden = !isVinyl
        vinylGloss.isHidden = !isVinyl
        frostedRings.isHidden = isVinyl
        sheenView.isHidden = isVinyl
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
            } else if rotator.layer.animation(forKey: Self.spinAnimationKey) == nil {
                // Restore the animation if the system dropped it while the app
                // was backgrounded or the overlay window was re-attached.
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
        case .changed:
            let t = recognizer.translation(in: parent)
            dragMaxDistance = max(dragMaxDistance, hypot(t.x, t.y))
            guard dragMaxDistance > 6.0 else { return }
            var c = dragStartCenter
            c.x += t.x
            c.y += t.y
            let half = bounds.width / 2.0
            let margin: CGFloat = 8.0
            c.x = max(margin + half, min(parent.bounds.width - margin - half, c.x))
            c.y = max(half + 24.0, min(parent.bounds.height - half - 20.0, c.y))
            center = c
        case .ended, .cancelled, .failed:
            if dragMaxDistance > 6.0 {
                suppressTapUntil = Date().timeIntervalSince1970 + 0.6
                onMoved?(center)
            }
            dragMaxDistance = 0
        default:
            break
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
        lbKeychainDeleteToken()
        let d = UserDefaults.standard
        d.removeObject(forKey: kLBTokenKey)
        d.removeObject(forKey: kLBUserNameKey)
        clearPendingQueue(reason: "清除 Token")
        lastError = nil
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
        UserDefaults.standard.set(logLines, forKey: kLBLogLinesKey)
        NotificationCenter.default.post(name: Notification.Name(kLBLogChangedNotification), object: nil)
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
        if token.isEmpty {
            btn.updateStatusColor(UIColor(white: 0.55, alpha: 1.0))
        } else if let err = lastError, !err.isEmpty {
            btn.updateStatusColor(.systemRed)
        } else {
            btn.updateStatusColor(UIColor(red: 0.949, green: 0.302, blue: 0.620, alpha: 1.0))
        }
        btn.alpha = token.isEmpty ? 0.82 : 1.0
        btn.setNeedsDisplay()
        syncFloatingRecord()
    }

    private func syncFloatingRecord(forceCoverRetry: Bool = false) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.syncFloatingRecord(forceCoverRetry: forceCoverRetry) }
            return
        }
        guard let btn = overlayWindow?.button else { return }
        btn.setMaterial(floatingMaterial)
        let cur = currentTrack
        let ratePlaying = (cur?.lastRate ?? 0.0) > 0.05
        let stillAdvancing = cur.map { lbNow() - $0.lastAdvanceAt < 4.0 } ?? false
        let playing = (cur?.confirmed ?? false) && (ratePlaying || stillAdvancing)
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
                self.appendLog("悬浮球封面未命中（第 \(attempt) 次，\(Int(delay))s 后重试）: \(track.title) - \(track.artist)")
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
        win.button?.isHidden = !showButton
        win.isHidden = (!showButton || settingsOpen)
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
            let expectedElapsed = existing.lastElapsed +
                (existing.lastRate > 0.05 ? dtSinceObserved * existing.lastRate : 0.0)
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
            fresh.lastAdvanceAt = now
            fresh.lastRate = rate
            fresh.startedAt = now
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

        if !current.confirmed {
            let elapsedAdvanced = ratePlaying && elapsed > current.lastElapsed + 0.03
            let backgroundPlaying = ratePlaying && (inBackground || (gHasSeenPlayback && appState != .active))
            if elapsedAdvanced || backgroundPlaying {
                current.confirmed = true
                gHasSeenPlayback = true
                current.confirmedAt = now
                // startedAt 是按 elapsed 回推的理论开始，仅作参考：elapsed 可能含
                // 拖动进度，不能当作已听时间，listened_at 不使用它。
                current.startedAt = now - max(0.0, elapsed)
                current.lastProgressAt = now
                current.lastAdvanceAt = now
                current.lastObservedAt = now
                current.lastElapsed = elapsed
                current.lastRate = rate
                current.listenedSeconds = 0
                let source = (backgroundPlaying && !elapsedAdvanced) ? "后台判定" : "进度推进"
                appendLog(String(format: "▶ 开始播放（%@）: %@ - %@ | 时长 %.0fs | 进度 %.1fs",
                                 source, current.title, current.artist, current.duration, elapsed))
                persistCurrentTrack(force: true)
                sendPlayingNowIfNeeded(for: current)
                postStateChange()
            } else {
                current.lastElapsed = elapsed
                current.lastObservedAt = now
                current.lastRate = rate
                syncFloatingRecord()
            }
            return
        }

        if elapsed > current.lastElapsed + 0.03 {
            current.lastAdvanceAt = now
        }
        current.lastObservedAt = now
        current.lastElapsed = elapsed
        current.lastRate = rate
        // playing_now 失败后 playingNowSent 会被重置，播放中（含暂停恢复后的
        // 下一次 tick/swizzle）在此补发；尝试间隔由 lastPlayingNowAttemptAt 节流。
        if ratePlaying { sendPlayingNowIfNeeded(for: current) }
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
        track.listenedAt = Int(lbDouble(dict["listenedAt"]))
        track.submitted = lbBool(dict["submitted"])
        track.confirmed = true
        track.playingNowSent = false
        track.lastRate = 0
        track.lastObservedAt = now
        track.lastProgressAt = now
        track.lastAdvanceAt = now
        currentTrack = track
        appendLog(String(format: "恢复上次曲目状态: %@ - %@ | 已听 %.0fs | 已上报:%@",
                         track.title, track.artist, track.listenedSeconds,
                         track.submitted ? "是" : "否"))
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
        cur.listenedAt = Int(floor(listenedBase))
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
            additional["duration"] = NSNumber(value: Int(llround(track.duration)))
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
                    if !previousToken.isEmpty && (previousToken != token || previousUser != name) {
                        self.clearPendingQueue(reason: "切换 ListenBrainz 账号")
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
                self.appendLog("待重试队列将 \(Int(self.flushDelay)) 秒后重试（连续失败 \(self.flushFailures) 次）")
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