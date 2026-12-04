import SwiftUI
import UIKit

/// ClipBubble's look: soft pastels led by light blue, on a cool off-white (light) or deep navy-black (dark).
enum Brand {
    /// Buttons, links and selection: a blue deep enough for text to stay readable.
    static let tint = dynamic(light: 0x2F7FD8, dark: 0x9CCBFF)
    /// The pastels. Text and glyphs on them use `ink`.
    static let sky = Color(hex: 0xA9D4FF)
    static let periwinkle = Color(hex: 0xC4D3FF)
    static let lavender = Color(hex: 0xD6C9FF)
    static let mint = Color(hex: 0xBDEBD6)
    static let peach = Color(hex: 0xFFD8C2)
    static let butter = Color(hex: 0xFFEDB3)
    static let rose = Color(hex: 0xFFC9CE)
    static let cloud = Color(hex: 0xE3E9F1)
    static let ink = Color(hex: 0x17212E)
    /// The mascot, as in the app icon (Assets/icon-ios.svg).
    static let bubble = Color(hex: 0x8EC5FF)

    static let background = dynamic(light: 0xF4F7FB, dark: 0x0B0E13)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x161B23)
    /// Behind icons and unselected chips.
    static let wash = dynamic(light: 0xE9F0F8, dark: 0x212935)
    static let hairline = dynamic(light: 0xE2E9F1, dark: 0x262F3B)
    /// Lifts a card off the background in light mode. Dark mode separates cards by tone and hairline instead, where a
    /// shadow would only muddy the edge.
    static let cardShadow = Color(UIColor {
        $0.userInterfaceStyle == .dark ? .clear : UIColor(red: 0.09, green: 0.13, blue: 0.18, alpha: 0.06)
    })
    /// A whisper of light along a card's top edge in dark mode, the way a raised surface catches it.
    static let rim = Color(UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.06) : .clear
    })

    /// A quiet wash from light blue to lavender.
    static let gradient = LinearGradient(colors: [sky, periwinkle, lavender], startPoint: .topLeading, endPoint: .bottomTrailing)

    static let radius: CGFloat = 22

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }

    /// Rounded navigation titles, set once at launch. Only the fonts: the bars keep the system's own background.
    static func styleBars() {
        func rounded(_ style: UIFont.TextStyle, _ weight: UIFont.Weight) -> UIFont {
            let base = UIFont.preferredFont(forTextStyle: style)
            let font = UIFont.systemFont(ofSize: base.pointSize, weight: weight)
            guard let descriptor = font.fontDescriptor.withDesign(.rounded) else { return font }
            return UIFont(descriptor: descriptor, size: base.pointSize)
        }
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: rounded(.largeTitle, .heavy)]
        UINavigationBar.appearance().titleTextAttributes = [.font: rounded(.headline, .bold)]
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

/// The app icon's character: a glossy bubble with a face, and the frosted copy it came from, behind it.
///
/// Lit like the icon, from the top left: the body falls from a pale sky highlight to a deeper periwinkle-blue edge,
/// with a glass rim, a crisp specular, and oval eyes that catch the light twice. The copy behind is translucent
/// periwinkle with a bright rim. The layout footprint matches the flat mascot it replaced, so every screen keeps its
/// spacing, and fine detail (the second catchlight, lower-lid glints, cheeks) appears only where it can be seen.
struct Mascot: View {
    var size: CGFloat = 44
    var ring = true
    var color = Brand.bubble

    var body: some View {
        let s = size, d = s * 0.86
        let tone = Tone(color)
        ZStack {
            if ring {
                copy(d: s * 0.72)
                    .offset(x: s * 0.25, y: -s * 0.25)
                // A hairline of air between the two, so they read apart at any size.
                Circle().fill(.black).frame(width: s * 0.93, height: s * 0.93).blendMode(.destinationOut)
            }
            bubble(d: d, tone: tone)
            face
        }
        .compositingGroup()
        .frame(width: ring ? s * 1.2 : d, height: ring ? s * 1.2 : d)
        .offset(x: ring ? -s * 0.08 : 0, y: ring ? s * 0.08 : 0)
        .accessibilityHidden(true)
    }

    /// The copy: frosted periwinkle glass, bright along its rim.
    private func copy(d: CGFloat) -> some View {
        let s = size
        return ZStack {
            Circle().fill(RadialGradient(stops: [.init(color: Color(hex: 0xF4F3FF).opacity(0.85), location: 0),
                                                 .init(color: Color(hex: 0xC3CAFF).opacity(0.8), location: 0.45),
                                                 .init(color: Color(hex: 0x9298FF).opacity(0.9), location: 0.85),
                                                 .init(color: Color(hex: 0x6C66F2), location: 1)],
                                         center: UnitPoint(x: 0.38, y: 0.32), startRadius: 0, endRadius: d * 0.72))
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.95), .white.opacity(0.15), .white.opacity(0.55)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                                  lineWidth: max(0.75, s * 0.028))
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.75), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: d * 0.4, height: d * 0.2)
                .rotationEffect(.degrees(-30))
                .offset(x: -d * 0.12, y: -d * 0.24)
        }
        .frame(width: d, height: d)
    }

    private func bubble(d: CGFloat, tone: Tone) -> some View {
        let s = size
        return ZStack {
            // Body: sky light at the top left falling off to a periwinkle-blue edge.
            Circle().fill(RadialGradient(stops: [.init(color: tone.lit, location: 0),
                                                 .init(color: tone.glow, location: 0.28),
                                                 .init(color: tone.base, location: 0.64),
                                                 .init(color: tone.shade, location: 1)],
                                         center: UnitPoint(x: 0.36, y: 0.3), startRadius: 0, endRadius: d * 0.78))
            // Glass rim: bright where the light hits, a cooler shadow underneath.
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0.1), tone.lit.opacity(0.7)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                                  lineWidth: max(0.5, s * 0.024))
            // Specular: a crisp lozenge of light, top left.
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.95), .white.opacity(0.1)], startPoint: .top, endPoint: .bottom))
                .frame(width: d * 0.36, height: d * 0.18)
                .rotationEffect(.degrees(-32))
                .offset(x: -d * 0.16, y: -d * 0.27)
            if s >= 24 {
                // A pinpoint glint on the left edge, as in the icon.
                Circle().fill(.white.opacity(0.9)).frame(width: d * 0.045, height: d * 0.045)
                    .offset(x: -d * 0.35, y: -d * 0.02)
            }
        }
        .frame(width: d, height: d)
        .shadow(color: tone.shade.opacity(0.35), radius: s * 0.045, y: s * 0.03)
    }

    private var face: some View {
        let s = size
        return ZStack {
            if s >= 28 {
                // Warmth: soft cheeks just below and outside the eyes.
                HStack(spacing: s * 0.27) { cheek; cheek }.offset(y: s * 0.075)
            }
            HStack(spacing: s * 0.13) { eye; eye }.offset(y: -s * 0.05)
            Smile().stroke(Brand.ink, style: StrokeStyle(lineWidth: s * 0.048, lineCap: .round))
                .frame(width: s * 0.22, height: s * 0.07).offset(y: s * 0.14)
        }
    }

    private var eye: some View {
        let s = size
        return Ellipse()
            .fill(LinearGradient(stops: [.init(color: Color(hex: 0x2A4373), location: 0),
                                         .init(color: Color(hex: 0x0C1733), location: 0.55)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: s * 0.1, height: s * 0.135)
            .overlay(alignment: .topLeading) {
                Circle().fill(.white.opacity(0.95)).frame(width: s * 0.042, height: s * 0.042)
                    .padding(.top, s * 0.022).padding(.leading, s * 0.018)
            }
            .overlay(alignment: .bottomTrailing) {
                if s >= 28 {
                    Circle().fill(.white.opacity(0.85)).frame(width: s * 0.018, height: s * 0.018)
                        .padding(.bottom, s * 0.042).padding(.trailing, s * 0.018)
                }
            }
            .overlay(alignment: .bottom) {
                if s >= 28 {
                    // The bubble's own light caught along the lower lid.
                    LowerLid().stroke(Color(hex: 0x8FB8F0).opacity(0.85), style: StrokeStyle(lineWidth: s * 0.01, lineCap: .round))
                        .frame(width: s * 0.06, height: s * 0.016).padding(.bottom, s * 0.018)
                }
            }
    }

    private var cheek: some View {
        let s = size
        return Ellipse()
            .fill(RadialGradient(colors: [Color(hex: 0xFF9DB2).opacity(0.6), Color(hex: 0xFF9DB2).opacity(0)], center: .center,
                                 startRadius: 0, endRadius: s * 0.065))
            .frame(width: s * 0.13, height: s * 0.08)
    }

    private struct Smile: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: r.minX, y: r.minY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.midX, y: r.maxY * 1.9))
            return p
        }
    }

    private struct LowerLid: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: r.minX, y: r.minY))
            p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY), control: CGPoint(x: r.midX, y: r.maxY * 1.6))
            return p
        }
    }

    /// The bubble's tones, from its base color: a sky highlight and glow above it, a periwinkle-blue shade below.
    struct Tone {
        let lit: Color, glow: Color, base: Color, shade: Color

        init(_ color: Color) {
            let ui = UIColor(color)
            base = color
            lit = Color(uiColor: ui.mixed(with: UIColor(hex: 0xFFFFFF), by: 0.82))
            glow = Color(uiColor: ui.mixed(with: UIColor(hex: 0xEAF5FF), by: 0.45))
            shade = Color(uiColor: ui.mixed(with: UIColor(hex: 0x4F6FE6), by: 0.6))
        }
    }
}

extension UIColor {
    /// This color moved `t` of the way to `other`, in sRGB.
    func mixed(with other: UIColor, by t: CGFloat) -> UIColor {
        var (r1, g1, b1, a1): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        guard getRed(&r1, green: &g1, blue: &b1, alpha: &a1), other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else { return self }
        let t = min(max(t, 0), 1)
        return UIColor(red: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t, blue: b1 + (b2 - b1) * t, alpha: a1 + (a2 - a1) * t)
    }
}

/// A computer's operating system, as icons and labels show it.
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
            .foregroundStyle(filled ? Brand.ink : color)
            .frame(width: size, height: size)
            .background(filled ? color : color.opacity(0.14), in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The main action on a screen: a light blue capsule.
struct GlowButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.bold)).fontDesign(.rounded)
            .foregroundStyle(Brand.ink)
            .padding(.horizontal, 22).padding(.vertical, 14)
            .background(Brand.sky, in: Capsule())
            .shadow(color: Brand.sky.opacity(configuration.isPressed ? 0.2 : 0.45), radius: 12, y: 5)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(isEnabled ? 1 : 0.55)
            .animation(configuration.isPressed ? .snappy(duration: 0.12) : .spring(duration: 0.35, bounce: 0.35),
                       value: configuration.isPressed)
    }
}

extension View {
    /// A rounded card on the warm background.
    func brandCard(padding: CGFloat = 16, radius: CGFloat = Brand.radius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self.padding(padding)
            // The shadow is cast by the plain shape behind the content, never by the content (thumbnails, text), so
            // long lists of cards stay cheap to scroll.
            .background { shape.fill(Brand.card).shadow(color: Brand.cardShadow, radius: 8, y: 2) }
            .overlay(shape.strokeBorder(Brand.hairline, lineWidth: 0.5))
            .overlay(shape.strokeBorder(LinearGradient(colors: [Brand.rim, .clear], startPoint: .top, endPoint: .center),
                                        lineWidth: 0.75))
    }

    /// A Form or List on the warm background instead of system gray.
    func brandForm() -> some View {
        scrollContentBackground(.hidden).background(Brand.background)
    }
}
