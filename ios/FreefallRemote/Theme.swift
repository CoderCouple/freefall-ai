import FFBridge
import SwiftUI
import UIKit

/// Freefall design tokens. Dark first: Obsidian background, Periwinkle the single accent.
enum FF {
    static let obsidian = Color(hex: 0x0B0D10)
    static let carbon = Color(hex: 0x13151A)
    static let graphite = Color(hex: 0x1C1F26)
    static let elevated = Color(hex: 0x272A33)
    static let border = Color(hex: 0x30343E)
    static let periwinkle = Color(hex: 0x8B9AFF)
    static let glacier = Color(hex: 0xC7D2FE)
    static let frost = Color(hex: 0xE5E7EB)
    static let muted = Color(hex: 0x9CA3AF)
    static let slate = Color(hex: 0x6B7280)
    static let success = Color(hex: 0x34D399)
    static let warning = Color(hex: 0xFBBF24)
    static let error = Color(hex: 0xF87171)

    /// Inter when bundled, otherwise the system font.
    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let name: String
        switch weight {
        case .bold, .heavy, .black: name = "Inter-Bold"
        case .semibold: name = "Inter-SemiBold"
        case .medium: name = "Inter-Medium"
        default: name = "Inter-Regular"
        }
        return UIFont(name: name, size: size) != nil ? .custom(name, size: size) : .system(size: size, weight: weight)
    }

    /// JetBrains Mono when bundled, otherwise the system monospaced font.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        let name = weight == .bold || weight == .semibold ? "JetBrainsMono-Bold" : "JetBrainsMono-Medium"
        return UIFont(name: name, size: size) != nil ? .custom(name, size: size) : .system(size: size, weight: weight, design: .monospaced)
    }

    static func color(for state: BridgeState) -> Color {
        switch state {
        case .listening: return glacier
        case .thinking, .guiding: return periwinkle
        case .executing: return success
        case .approval: return warning
        case .idle: return slate
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}

/// A Carbon card with a hairline Border.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FF.carbon, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(FF.border, lineWidth: 1))
    }
}

struct Label12: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(FF.mono(11)).tracking(1.2).foregroundStyle(FF.slate)
    }
}
