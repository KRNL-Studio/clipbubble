import SwiftUI
import UIKit

/// Shared by the app, share extension, image editor and keyboard. Colors resolve
/// against the view's trait collection so extensions follow the host appearance.
enum Brand {
    static let tint = dynamic(K.focus, K.coral)
    static let text = dynamic(K.ink, K.chalk)
    static let muted = dynamic(K.muted, K.ash)
    static let background = dynamic(K.sheet, K.carbon)
    static let card = dynamic(K.white, K.charcoal)
    static let wash = dynamic(K.fog, K.smoke)
    static let hairline = dynamic(K.line, K.smoke)
    static let selected = dynamic(K.ink, K.sheet)
    static let onSelected = dynamic(K.sheet, K.ink)
    static let success = dynamic(K.moss, K.mint)
    static let danger = dynamic(K.danger, K.scarlet)
    static let canvas = dynamic(K.pale, K.night)
    static let uiBackground = UIColor(background)
    static let radius: CGFloat = 13

    private static func dynamic(_ light: Color, _ dark: Color) -> Color {
        let day = UIColor(light), night = UIColor(dark)
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? night : day })
    }

    static func styleBars() {
        func title(_ style: UIFont.TextStyle, size: CGFloat) -> UIFont {
            let base = UIFont(name: "Geist-SemiBold", size: size) ?? UIFont.systemFont(ofSize: size, weight: .semibold)
            return UIFontMetrics(forTextStyle: style).scaledFont(for: base)
        }
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: title(.largeTitle, size: 32), .kern: -1]
        UINavigationBar.appearance().titleTextAttributes = [.font: title(.headline, size: 17)]
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
}

enum ComputerOS {
    static func symbol(_ os: String?) -> String {
        switch os {
        case "windows": return "pc"
        case "linux": return "desktopcomputer"
        default: return "laptopcomputer"
        }
    }

    static func name(_ os: String?) -> String {
        switch os {
        case "windows": return "Windows"
        case "linux": return "Linux"
        default: return "macOS"
        }
    }
}

/// An SF Symbol on a tinted rounded square, as in the Settings app.
struct IconTile: View {
    let symbol: String
    var color: Color = Brand.tint
    var size: CGFloat = 30
    var filled = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(filled ? K.ink : color)
            .frame(width: size, height: size)
            .background(filled ? color : color.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct MobileButton: ButtonStyle {
    var primary = true
    var compact = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.label(compact ? 15 : 16, relativeTo: compact ? .subheadline : .body))
            .foregroundStyle(primary ? Brand.onSelected : Brand.text)
            .padding(.horizontal, compact ? 11 : 14).padding(.vertical, compact ? 6 : 10)
            .frame(minHeight: compact ? 44 : 48)
            .background(primary ? Brand.selected : Brand.wash, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.74 : 1) : 0.42)
    }
}

extension View {
    func brandCard(padding: CGFloat = 16, radius: CGFloat = Brand.radius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self.padding(padding)
            .background(Brand.card, in: shape)
            .overlay(shape.strokeBorder(Brand.hairline, lineWidth: 0.7))
    }

    func brandForm() -> some View {
        scrollContentBackground(.hidden).background(Brand.background)
            .font(.read(16)).tint(Brand.tint)
    }
}

extension View {
    /// Glass belongs to controls. Opaque history items keep a constant reading contrast.
    func controlGlass(accent: Bool = false) -> some View {
        modifier(ControlSurface(accent: accent))
    }

    @ViewBuilder func addSheetSurface() -> some View {
        if #available(iOS 26.0, *) { self }
        else { self.presentationBackground(Brand.background) }
    }
}

private struct ControlSurface: ViewModifier {
    let accent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            if accent {
                content.foregroundStyle(.white).glassEffect(.regular.tint(K.print).interactive(), in: Circle())
            } else {
                content.glassEffect(.regular, in: Capsule())
            }
        } else if accent {
            content.foregroundStyle(.white).background(K.focus, in: Circle())
        } else {
            content.background(Brand.wash, in: Capsule())
        }
    }
}
