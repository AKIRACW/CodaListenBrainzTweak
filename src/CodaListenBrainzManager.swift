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

let kLBVersion = "2.1.2"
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
    var duration: Double = 0
    var lastElapsed: Double = 0
    var lastObservedAt: Double = 0
    var lastRate: Double = 0
    var lastProgressAt: Double = 0
    var lastAdvanceAt: Double = 0
    var listenedSeconds: Double = 0
    var startedAt: Double = 0
    var listenedAt: Int = 0
    var confirmed = false
    var playingNowSent = false
    var submitted = false
    var missingTokenLogged = false
}

// MARK: - Floating vinyl / frosted disc button

private final class LBVinylSurfaceView: UIView {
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
        let boundsRect = CGRect(x: center.x - radius, y: center.y - radius,
                                width: radius * 2.0, height: radius * 2.0)
        let circle = UIBezierPath(ovalIn: boundsRect)
        let space = CGColorSpaceCreateDeviceRGB()

        ctx.saveGState()
        circle.addClip()

        // Glossy black vinyl base with a slightly lighter, glass-like outer rim.
        let baseColors = [
            UIColor(white: 0.235, alpha: 1.0).cgColor,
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
        let grooveCount = 42
        for i in 0..<grooveCount {
            let t = CGFloat(i) / CGFloat(max(1, grooveCount - 1))
            let r = radius * (0.50 + 0.465 * t)
            let ring = UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r,
                                                   width: r * 2.0, height: r * 2.0))
            let isBand = i % 11 == 0
            if isBand {
                ring.lineWidth = 0.72
                UIColor(white: 1.0, alpha: 0.19).setStroke()
            } else if i % 3 == 2 {
                ring.lineWidth = 0.40
                UIColor(white: 0.0, alpha: 0.28).setStroke()
            } else {
                ring.lineWidth = 0.42
                UIColor(white: 1.0, alpha: i % 2 == 0 ? 0.11 : 0.055).setStroke()
            }
            ring.stroke()
        }

        // Soft diagonal gloss bands, like the translucent record reference.
        drawGlossBand(ctx: ctx, center: center, radius: radius, angle: -CGFloat.pi / 4.0,
                      peak: 0.34, alpha: 0.20, spread: 0.30)
        drawGlossBand(ctx: ctx, center: center, radius: radius, angle: CGFloat.pi * 0.75,
                      peak: 0.46, alpha: 0.07, spread: 0.26)

        let innerHalo = UIBezierPath(ovalIn: CGRect(x: center.x - radius * 0.50,
                                                    y: center.y - radius * 0.50,
                                                    width: radius, height: radius))
        innerHalo.lineWidth = 1.0
        UIColor(white: 1.0, alpha: 0.13).setStroke()
        innerHalo.stroke()

        // Crisp rim reflections keep the 64pt disc readable.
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

private final class LBFrostedDiscRingsView: UIView {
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
        let circle = UIBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                 width: radius * 2.0, height: radius * 2.0))

        ctx.saveGState()
        circle.addClip()
        let tint = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.10)
                : UIColor(white: 1.0, alpha: 0.22)
        }
        let washColors = [
            tint.withAlphaComponent(0.0).cgColor,
            tint.withAlphaComponent(0.75).cgColor,
            tint.withAlphaComponent(0.15).cgColor
        ] as CFArray
        if let wash = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                 colors: washColors, locations: [0.0, 0.62, 1.0]) {
            ctx.drawRadialGradient(wash, startCenter: center, startRadius: radius * 0.40,
                                   endCenter: center, endRadius: radius, options: [])
        }

        let count = 36
        for i in 0..<count {
            let t = CGFloat(i) / CGFloat(max(1, count - 1))
            let r = radius * (0.50 + 0.455 * t)
            let ring = UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r,
                                                   width: r * 2.0, height: r * 2.0))
            if i % 9 == 0 {
                ring.lineWidth = 0.72
                UIColor(white: 1.0, alpha: 0.25).setStroke()
            } else {
                ring.lineWidth = 0.40
                UIColor(white: 1.0, alpha: i % 2 == 0 ? 0.13 : 0.055).setStroke()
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
            UIColor(white: 1.0, alpha: 0.24).cgColor,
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
        UIColor(white: 1.0, alpha: 0.42).setStroke()
        rim.stroke()
        let inner = UIBezierPath(ovalIn: CGRect(x: center.x - radius * 0.495,
                                                y: center.y - radius * 0.495,
                                                width: radius * 0.99, height: radius * 0.99))
        inner.lineWidth = 1.0
        UIColor(white: 1.0, alpha: 0.24).setStroke()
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

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let w = bounds.width
        let h = bounds.height
        if w <= 0 || h <= 0 { return }
        let space = CGColorSpaceCreateDeviceRGB()

        let edge = UIBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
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
            UIColor(white: 1.0, alpha: 0.96).cgColor,
            UIColor(white: 1.0, alpha: 0.20).cgColor,
            UIColor(white: 1.0, alpha: 0.70).cgColor,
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
            UIColor(white: 1.0, alpha: 0.62).cgColor,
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
        ctx.setStrokeColor(UIColor(white: 1.0, alpha: 0.36).cgColor)
        ctx.setLineWidth(1.1)
        ctx.addArc(center: CGPoint(x: w / 2.0, y: h / 2.0), radius: w / 2.0 - 3.0,
                   startAngle: CGFloat.pi * 0.22, endAngle: CGFloat.pi * 0.78, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }
}

private final class LBFloatingButton: UIButton, UIGestureRecognizerDelegate {
    static let diameter: CGFloat = 64.0
    private static let spinDuration: CFTimeInterval = 5.0
    private static let spinAnimationKey = "lb.disc.spin"

    var onTap: (() -> Void)?
    var onMoved: ((CGPoint) -> Void)?

    private let pan = UIPanGestureRecognizer()
    private var dragStartCenter: CGPoint = .zero
    private var statusColor: UIColor = UIColor(white: 0.55, alpha: 1.0)
    private var material: String = ""
    private var spinning = false

    private let glassBackdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let rotator = UIView()
    private let vinylSurface = LBVinylSurfaceView()
    private let frostedRings = LBFrostedDiscRingsView()
    private let sheenView = LBGlassSheenView()
    private let coverView = UIView()
    private let coverImageView = UIImageView()
    private let placeholderView = LBDiscPlaceholderView()
    private let spindleView = UIView()
    private let statusDot = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.30
        layer.shadowRadius = 12.0
        layer.shadowOffset = CGSize(width: 0, height: 5)
        clipsToBounds = false
        accessibilityLabel = "ListenBrainz 唱片悬浮球"
        accessibilityHint = "点击打开 ListenBrainz 播放上报设置，可拖动"
        accessibilityTraits = .button

        glassBackdrop.isUserInteractionEnabled = false
        glassBackdrop.clipsToBounds = true
        glassBackdrop.layer.cornerCurve = .circular
        glassBackdrop.contentView.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 1.0, alpha: 0.10)
                : UIColor(white: 1.0, alpha: 0.28)
        }
        addSubview(glassBackdrop)

        rotator.isUserInteractionEnabled = false
        rotator.backgroundColor = .clear
        rotator.clipsToBounds = true
        rotator.layer.cornerCurve = .circular
        addSubview(rotator)

        rotator.addSubview(vinylSurface)
        rotator.addSubview(frostedRings)
        rotator.addSubview(sheenView)

        coverView.backgroundColor = .clear
        coverView.clipsToBounds = true
        coverView.layer.borderWidth = 1.0
        coverView.layer.borderColor = UIColor(white: 1.0, alpha: 0.72).cgColor
        rotator.addSubview(coverView)

        coverImageView.contentMode = .scaleAspectFill
        coverImageView.clipsToBounds = true
        coverImageView.isHidden = true
        coverView.addSubview(placeholderView)
        coverView.addSubview(coverImageView)

        spindleView.backgroundColor = UIColor(white: 0.06, alpha: 0.92)
        spindleView.layer.borderWidth = 0.6
        spindleView.layer.borderColor = UIColor(white: 1.0, alpha: 0.65).cgColor
        spindleView.isUserInteractionEnabled = false
        rotator.addSubview(spindleView)

        statusDot.isUserInteractionEnabled = false
        statusDot.backgroundColor = statusColor
        statusDot.layer.borderWidth = 2.0
        statusDot.layer.borderColor = UIColor.white.cgColor
        statusDot.layer.shadowColor = UIColor.black.cgColor
        statusDot.layer.shadowOpacity = 0.25
        statusDot.layer.shadowRadius = 2.0
        statusDot.layer.shadowOffset = CGSize(width: 0, height: 1.0)
        addSubview(statusDot)

        setMaterial(kLBFloatingMaterialVinyl)

        pan.addTarget(self, action: #selector(handlePan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = true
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
        sheenView.frame = rotator.bounds
        let coverSide = side * 0.44
        coverView.frame = CGRect(x: b.midX - coverSide / 2.0, y: b.midY - coverSide / 2.0,
                                 width: coverSide, height: coverSide)
        coverView.layer.cornerRadius = coverSide / 2.0
        coverImageView.frame = coverView.bounds
        placeholderView.frame = coverView.bounds
        placeholderView.layer.cornerRadius = coverSide / 2.0
        let spindleSide: CGFloat = 3.0
        spindleView.frame = CGRect(x: b.midX - spindleSide / 2.0, y: b.midY - spindleSide / 2.0,
                                   width: spindleSide, height: spindleSide)
        spindleView.layer.cornerRadius = spindleSide / 2.0
        let dotSide: CGFloat = 10.0
        statusDot.frame = CGRect(x: b.width - dotSide - 3.0, y: b.height - dotSide - 3.0,
                                 width: dotSide, height: dotSide)
        statusDot.layer.cornerRadius = dotSide / 2.0
        layer.shadowPath = UIBezierPath(ovalIn: b).cgPath
    }

    func updateStatusColor(_ color: UIColor) {
        statusColor = color
        statusDot.backgroundColor = color
    }

    func setMaterial(_ value: String) {
        let normalized = value == kLBFloatingMaterialFrosted ? kLBFloatingMaterialFrosted : kLBFloatingMaterialVinyl
        guard normalized != material else { return }
        material = normalized
        let isVinyl = normalized == kLBFloatingMaterialVinyl
        vinylSurface.isHidden = !isVinyl
        frostedRings.isHidden = isVinyl
        sheenView.isHidden = isVinyl
        glassBackdrop.isHidden = isVinyl
        coverView.layer.borderWidth = isVinyl ? 1.0 : 1.2
        coverView.layer.borderColor = isVinyl
            ? UIColor(white: 1.0, alpha: 0.72).cgColor
            : UIColor(white: 1.0, alpha: 0.55).cgColor
        setNeedsLayout()
    }

    func setCoverImage(_ image: UIImage?) {
        coverImageView.image = image
        coverImageView.isHidden = (image == nil)
        placeholderView.isHidden = (image != nil)
    }

    func setPlaying(_ playing: Bool) {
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

    @objc private func handleTap() {
        onTap?()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pan {
            let t = pan.translation(in: superview)
            return hypot(t.x, t.y) > 5.0
        }
        return true
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let parent = superview else { return }
        switch recognizer.state {
        case .began:
            dragStartCenter = center
        case .changed:
            let t = recognizer.translation(in: parent)
            var c = dragStartCenter
            c.x += t.x
            c.y += t.y
            let half = bounds.width / 2.0
            let margin: CGFloat = 8.0
            c.x = max(margin + half, min(parent.bounds.width - margin - half, c.x))
            c.y = max(half + 24.0, min(parent.bounds.height - half - 20.0, c.y))
            center = c
        case .ended, .cancelled:
            onMoved?(center)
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
        return button.hitTest(p, with: event) ?? button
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
    private var pendingGeneration = 0
    private var cachedToken: String?
    private var logLines: [String] = []
    private var pendingQueue: [[String: Any]] = []
    private var currentTrack: LBTrackState?
    private var overlayWindow: LBOverlayWindow?
    private var floatingTrackKey = ""
    private var floatingCoverRequest = 0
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
            pendingQueue = Array(savedPending.suffix(kLBMaxPending))
        }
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
            if newValue, let cur = currentTrack, cur.confirmed, !cur.playingNowSent {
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
            appendLog(normalized == kLBFloatingMaterialFrosted ? "悬浮球材质已切换为磨砂玻璃" : "悬浮球材质已切换为黑胶唱片")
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

    var token: String {
        if let cached = cachedToken { return cached }
        if let stored = lbKeychainReadToken(), !stored.isEmpty {
            cachedToken = stored
            return stored
        }
        if let legacy = UserDefaults.standard.string(forKey: kLBTokenKey), !legacy.isEmpty {
            if lbKeychainSaveToken(legacy) {
                UserDefaults.standard.removeObject(forKey: kLBTokenKey)
            }
            cachedToken = legacy
            return legacy
        }
        cachedToken = ""
        return ""
    }

    private func storeToken(_ newToken: String) {
        cachedToken = newToken
        if lbKeychainSaveToken(newToken) {
            UserDefaults.standard.removeObject(forKey: kLBTokenKey)
        } else {
            UserDefaults.standard.set(newToken, forKey: kLBTokenKey)
        }
    }

    var userName: String {
        UserDefaults.standard.string(forKey: kLBUserNameKey) ?? ""
    }

    private func clearPendingQueue(reason: String) {
        guard !pendingQueue.isEmpty else {
            pendingGeneration += 1
            flushingPending = false
            flushFailures = 0
            flushDelay = 60.0
            return
        }
        pendingQueue.removeAll()
        UserDefaults.standard.set(pendingQueue, forKey: kLBPendingKey)
        pendingGeneration += 1
        flushingPending = false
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
        cachedToken = ""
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
        let line = "[\(lbTimeStamp())] \(isError ? "❌ " : "")\(message)"
        NSLog("[CodaLB] %@", line)
        guard logEnabled else { return }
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

    private func syncFloatingRecord() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.syncFloatingRecord() }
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
                btn.setCoverImage(nil)
            }
            return
        }
        let key = "\(track.title)|\(track.artist)|\(track.album)"
        guard key != floatingTrackKey else { return }
        floatingTrackKey = key
        floatingCoverRequest += 1
        let request = floatingCoverRequest
        btn.setCoverImage(nil)
        lbLoadFloatingCover(track: track.title, artist: track.artist, album: track.album) { [weak self] image in
            guard let self = self, self.floatingCoverRequest == request, self.floatingTrackKey == key else { return }
            self.overlayWindow?.button?.setCoverImage(image)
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
        ensureOverlay()
        updateFloatingButtonAppearance()
        timer?.invalidate()
        let t = Timer(timeInterval: 1.0, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        t.tolerance = 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
        flushPendingQueue()
    }

    @objc private func appDidBecomeActive() {
        appendLog("App 回到前台，刷新上报状态")
        ensureOverlay()
        tick()
        flushPendingQueue()
    }

    @objc private func appDidEnterBackground() {
        appendLog("App 进入后台，继续监听播放")
        observeInfo(MPNowPlayingInfoCenter.default().nowPlayingInfo)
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
        win.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 50.0)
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
            if window === overlayWindow { continue }
            if window.isHidden || window.alpha <= 0.01 { continue }
            let exists = window.gestureRecognizers?.contains(where: { $0 is LBThreeFingerGesture }) ?? false
            if exists { continue }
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
        guard recognizer.state == .began else { return }
        let feedback = UIImpactFeedbackGenerator(style: .medium)
        feedback.impactOccurred()
        appendLog(kLBThreeFingerMessage)
        openSettings()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    // MARK: Playback monitoring

    private func creditCurrentTrackUpToNow() {
        guard let cur = currentTrack, cur.confirmed, cur.lastRate > 0.05 else { return }
        let now = lbNow()
        var dt = now - cur.lastObservedAt
        if dt <= 0.0 {
            cur.lastObservedAt = now
            return
        }
        let cap = cur.duration > 1.0 ? cur.duration + 5.0 : 600.0
        if dt > cap { dt = cap }
        cur.listenedSeconds += dt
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
            let artistChanged = artist != existing.artist
            let albumChanged = album != existing.album
            let titleChanged = rawTitle != existing.lastRawTitle
            if artistChanged || albumChanged {
                isNew = true
            }
            if !isNew && titleChanged {
                if existing.lastRawTitle.isEmpty {
                    isNew = true
                } else if elapsed < 2.0 && existing.lastElapsed > 2.0 {
                    isNew = true
                } else {
                    if existing.lastLoggedLyricTitle.isEmpty {
                        appendLog("标题被显示行改写，保留真歌名「\(existing.title)」（当前行：\(rawTitle)）")
                    }
                    existing.lastLoggedLyricTitle = rawTitle
                }
            }
            if !isNew && !titleChanged && rate > 0.05 && elapsed < 2.0 &&
                existing.lastElapsed > 10.0 && existing.confirmed {
                isNew = true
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
            if duration > 1.0 && abs(duration - existing.duration) > 0.2 {
                let oldDuration = existing.duration
                existing.duration = duration
                if oldDuration <= 1.0 || abs(duration - oldDuration) > 1.5 {
                    appendLog(String(format: "更新曲目时长: %.0fs → %.0fs", oldDuration, duration))
                }
            }
            if existing.lastRawTitle.isEmpty { existing.lastRawTitle = rawTitle }
        }

        guard let current = cur else { return }
        let ratePlaying = rate > 0.05
        let appState = UIApplication.shared.applicationState
        let inBackground = appState == .background

        if !current.confirmed {
            let elapsedAdvanced = ratePlaying && elapsed > current.lastElapsed + 0.03
            let backgroundPlaying = ratePlaying && (inBackground || (gHasSeenPlayback && appState != .active))
            if elapsedAdvanced || backgroundPlaying {
                current.confirmed = true
                gHasSeenPlayback = true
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
        maybeSubmitCurrentTrack()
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
        postStateChange()
    }

    private func thresholdSeconds(for track: LBTrackState) -> Double {
        let threshold = track.duration > 0.5
            ? min(track.duration * thresholdPercent / 100.0, 240.0)
            : 240.0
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
        track.playingNowSent = true
        let item = itemForTrack(track, playedNow: true, listenedAt: 0)
        let label = "\(track.title) - \(track.artist)"
        submitListen(type: "playing_now", item: item, label: label, isSingle: false,
                     enqueueOnFailure: false) { [weak self] outcome, _ in
            guard let self = self else { return }
            if outcome == .success { self.lastError = nil }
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
        cur.listenedAt = Int(floor(cur.startedAt))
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

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let valid = (json?["valid"] as? Bool) ?? ((json?["valid"] as? NSNumber)?.boolValue ?? false)
            let ok = error == nil && status >= 200 && status < 300 && valid
            DispatchQueue.main.async {
                guard let self = self else { return }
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

    private func enqueuePendingItem(_ item: [String: Any], label: String) {
        if pendingQueue.count >= kLBMaxPending {
            pendingQueue.removeFirst()
        }
        pendingQueue.append(item)
        UserDefaults.standard.set(pendingQueue, forKey: kLBPendingKey)
        appendLog("已加入待重试队列（\(pendingQueue.count) 条）: \(label)")
    }

    private func label(forPendingItem item: [String: Any]) -> String {
        let md = item["track_metadata"] as? [String: Any]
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
        let item = pendingQueue[0]
        let label = self.label(forPendingItem: item)
        let generation = pendingGeneration
        flushingPending = true
        lastFlushAttempt = lbNow()
        submitListen(type: "single", item: item, label: label, isSingle: false,
                     enqueueOnFailure: false) { [weak self] outcome, _ in
            guard let self = self else { return }
            guard generation == self.pendingGeneration else { return }
            self.flushingPending = false
            switch outcome {
            case .success:
                self.flushFailures = 0
                self.flushDelay = 60.0
                if !self.pendingQueue.isEmpty {
                    self.pendingQueue.removeFirst()
                    UserDefaults.standard.set(self.pendingQueue, forKey: kLBPendingKey)
                    self.appendLog("待重试队列剩余 \(self.pendingQueue.count) 条")
                    DispatchQueue.main.async { self.flushPendingQueue() }
                }
            case .permanent:
                self.flushFailures = 0
                self.flushDelay = 60.0
                if !self.pendingQueue.isEmpty {
                    self.pendingQueue.removeFirst()
                    UserDefaults.standard.set(self.pendingQueue, forKey: kLBPendingKey)
                    self.appendLog("待重试记录被服务端拒绝，已丢弃（剩余 \(self.pendingQueue.count) 条）: \(label)", isError: true)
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
        DispatchQueue.main.async {
            CodaLBManager.shared.observeInfo(copy)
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