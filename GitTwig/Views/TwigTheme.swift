import SwiftUI

/// Semantic colors keep text readable in both system appearances.
/// Views use these tokens only — never `Color.accentColor` or literal RGB values.
enum TwigTheme {
    static let leaf = adaptive(light: 0x166B50, dark: 0x6CDBAC)
    static let sky = adaptive(light: 0x285EA8, dark: 0x88BFFF)
    static let plum = adaptive(light: 0x7844A0, dark: 0xD0A1F5)
    static let amber = adaptive(light: 0x925700, dark: 0xF2C16E)
    static let rose = adaptive(light: 0xB03A62, dark: 0xF59AB5)
    static let teal = adaptive(light: 0x0F7285, dark: 0x6FD3E0)
    /// Errors and destructive states.
    static let danger = adaptive(light: 0xB3261E, dark: 0xFF8A80)
    /// Muted brown for AI checkpoints and other secondary history.
    static let bark = adaptive(light: 0x7A5C3E, dark: 0xC9AE8C)

    /// Lane 0 (the main line through HEAD) is always `leaf`.
    static let lanes: [Color] = [leaf, plum, amber, sky, rose, teal]

    static func lane(_ index: Int) -> Color {
        lanes[((index % lanes.count) + lanes.count) % lanes.count]
    }

    static let surface = Color(nsColor: .textBackgroundColor)
    static let chrome = Color(nsColor: .windowBackgroundColor)

    /// Heights of the three fixed bars above the graph.
    enum Bar {
        static let header: CGFloat = 44
        static let strip: CGFloat = 36
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255,
                alpha: 1
            )
        })
    }
}
