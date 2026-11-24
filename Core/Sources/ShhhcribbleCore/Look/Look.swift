import Foundation

/// A colour with its light and dark values, as plain sRGB numbers.
///
/// The core has no AppKit, UIKit or SwiftUI, so it holds numbers and each app
/// builds its own dynamic colour from them (the Mac in `DesignSystem.swift`,
/// the iPhone and its widget in theirs). One place for the values; each
/// platform keeps its own way of drawing them.
public struct LookColor: Equatable, Sendable {
    public let light: UInt32
    public let dark: UInt32

    public init(light: UInt32, dark: UInt32) {
        self.light = light
        self.dark = dark
    }

    /// Red, green and blue from 0 to 1.
    public static func components(_ hex: UInt32) -> (red: Double, green: Double, blue: Double) {
        (Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }
}

/// The values the Mac app, the iPhone app and the widget share.
///
/// Hendri's pick on 2026-11-24 (the look round, C): one blue, system
/// backgrounds everywhere, round checkboxes. The brand lives in the icon.
/// Backgrounds, text and fills are the system's own and are not listed here.
/// Type is not shared either: each platform keeps its own sizes for the same
/// roles, because 13 pt body text is right on a Mac and 17 pt on an iPhone.
public enum Look {
    /// The one accent: selection text, links, the record button, a done tick.
    /// Above 4.5:1 on the system's light and dark backgrounds, the grey ones
    /// included. Hendri picked #006AFA; it measured 4.24:1 on the iPhone's
    /// grouped grey (#F2F2F7), so the light value is the nearest blue that
    /// passes there and on the Mac's sidebar grey (2026-11-24).
    public static let accent = LookColor(light: 0x0064EB, dark: 0x3D8BFF)

    /// The fill behind white words: a filled button, the record button.
    /// The light value in both modes (Hendri's pick, 2026-11-24, "C. Light-mode
    /// blue"): white on the dark accent #3D8BFF is only 3.3:1, on this 5.2:1.
    public static let accentFill = LookColor(light: 0x0064EB, dark: 0x0064EB)

    /// Blue words on a grey control (a bordered button, the iPhone's grey
    /// pills). #3D8BFF reaches 4.2:1 on the dark grey #2C2C2E; this 5:1. The
    /// light value is deeper than the accent: #0064EB measured 4.47:1 on the
    /// iPhone's grey button (#EDEDEF), this 4.93:1.
    public static let accentOnGrey = LookColor(light: 0x005EDD, dark: 0x5A9CFF)

    /// An overdue task's due words sit on this fill. Never the only sign:
    /// the word "overdue" is always written.
    public static let overdueFill = LookColor(light: 0xFDE3DE, dark: 0x3B0A04)
    public static let overdueText = LookColor(light: 0x8A1F11, dark: 0xFFB4A8)

    /// Corner radii by role.
    public static let radiusBadge: Double = 3
    public static let radiusControl: Double = 7
    public static let radiusCard: Double = 12
    public static let radiusBanner: Double = 16

    /// WCAG contrast ratio between two sRGB colours, from 1 to 21.
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private static func luminance(_ hex: UInt32) -> Double {
        let c = LookColor.components(hex)
        func channel(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(c.red) + 0.7152 * channel(c.green) + 0.0722 * channel(c.blue)
    }
}
