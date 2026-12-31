import AppKit
import SwiftUI

enum MiaTheme {
    private static func dynamicColor(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        })
    }

    /// Warm ivory light background / Calm charcoal studio dark background
    static let canvas = dynamicColor(
        light: NSColor(red: 0.980, green: 0.973, blue: 0.957, alpha: 1.0), // #FAF8F4
        dark: NSColor(red: 0.110, green: 0.110, blue: 0.118, alpha: 1.0)   // #1C1C1E
    )

    static let surface = dynamicColor(
        light: NSColor(red: 1.000, green: 0.996, blue: 0.988, alpha: 1.0), // #FFFDFC
        dark: NSColor(red: 0.153, green: 0.153, blue: 0.165, alpha: 1.0)   // #27272A
    )

    static let elevated = dynamicColor(
        light: NSColor(red: 0.953, green: 0.941, blue: 0.918, alpha: 1.0), // #F3F0EA
        dark: NSColor(red: 0.196, green: 0.196, blue: 0.212, alpha: 1.0)   // #323236
    )

    static let hairline = dynamicColor(
        light: NSColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.08),
        dark: NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.10)
    )

    static let primaryText = dynamicColor(
        light: NSColor(red: 0.118, green: 0.114, blue: 0.106, alpha: 1.0),
        dark: NSColor(red: 0.953, green: 0.945, blue: 0.929, alpha: 1.0)
    )

    static let secondaryText = dynamicColor(
        light: NSColor(red: 0.420, green: 0.404, blue: 0.376, alpha: 1.0),
        dark: NSColor(red: 0.659, green: 0.647, blue: 0.620, alpha: 1.0)
    )

    static let mutedText = dynamicColor(
        light: NSColor(red: 0.620, green: 0.600, blue: 0.569, alpha: 1.0),
        dark: NSColor(red: 0.471, green: 0.463, blue: 0.443, alpha: 1.0)
    )

    /// Terracotta accent for recording state and primary focal actions
    static let accent = Color(red: 0.784, green: 0.294, blue: 0.192) // #C84B31
    static let accentSoft = Color(red: 0.784, green: 0.294, blue: 0.192).opacity(0.14)

    /// Soft sage green for starred / AI-recommended takes
    static let sage = Color(red: 0.243, green: 0.557, blue: 0.388)   // #3E8E63
    static let sageSoft = Color(red: 0.243, green: 0.557, blue: 0.388).opacity(0.14)

    /// Subtle amber for ad-lib ("临场补充") badges and warnings
    static let amber = Color(red: 0.769, green: 0.518, blue: 0.114)  // #C4841D
    static let amberSoft = Color(red: 0.769, green: 0.518, blue: 0.114).opacity(0.14)
}

struct KeycapBadge: View {
    let key: String
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(MiaTheme.primaryText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(MiaTheme.elevated, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(MiaTheme.hairline, lineWidth: 1)
                )
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(MiaTheme.secondaryText)
        }
    }
}

func formatDuration(_ seconds: Double) -> String {
    let clamped = max(0, seconds)
    let total = Int(clamped.rounded())
    let m = total / 60
    let s = total % 60
    if m >= 60 {
        return String(format: "%d:%02d:%02d", m / 60, m % 60, s)
    }
    return String(format: "%02d:%02d", m, s)
}

func formatShortDuration(_ seconds: Double) -> String {
    let clamped = max(0, seconds)
    return String(format: "%.1fs", clamped)
}
