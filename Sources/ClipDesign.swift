import SwiftUI
import CoreText

typealias K = KRNLTokens.Color

/// Fonts and print artwork are bundled in each process. This works offline and in extensions.
enum ClipAssets {
    #if os(macOS)
    static func artwork(_ name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    }
    #else
    static func artwork(_ name: String) -> UIImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else { return nil }
        return UIImage(contentsOfFile: url.path)
    }
    #endif
    static let printImage = artwork("KRNLPrint")
    static let onInk = artwork("krnl")
    static let onPaper = artwork("krnl-on-paper")
    static let fonts = ["Geist-Medium", "Geist-SemiBold", "GeistMono-Medium"]
    static func registerFonts(in bundle: Bundle = .main) {
        for name in fonts {
            if let url = bundle.url(forResource: name, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }
}

extension Font {
    static func read(_ size: CGFloat = 14, relativeTo role: TextStyle = .body) -> Font {
        .custom("Geist-Medium", size: size, relativeTo: role)
    }
    static func label(_ size: CGFloat = 14, relativeTo role: TextStyle = .headline) -> Font {
        .custom("Geist-SemiBold", size: size, relativeTo: role)
    }
    static func fact(_ size: CGFloat = 11) -> Font {
        .custom("GeistMono-Medium", size: size, relativeTo: .caption)
    }
}

/// A selected tab and the sheet beside it share one uninterrupted edge.
struct JoinedRow: Shape {
    var join: CGFloat = 13
    var radius: CGFloat = 10

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.height / 2)
        let j = min(join, rect.width / 3)
        let x = rect.maxX, y = rect.maxY
        var p = Path()
        p.move(to: CGPoint(x: x, y: rect.minY - j))
        p.addQuadCurve(to: CGPoint(x: x - j, y: rect.minY), control: CGPoint(x: x, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY + r), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX, y: y - r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: y), control: CGPoint(x: rect.minX, y: y))
        p.addLine(to: CGPoint(x: x - j, y: y))
        p.addQuadCurve(to: CGPoint(x: x, y: y + j), control: CGPoint(x: x, y: y))
        p.closeSubpath()
        return p
    }
}

/// On a narrow surface the same connection runs down into the page.
struct JoinedTab: Shape {
    var join: CGFloat = 10
    func path(in r: CGRect) -> Path {
        let j = min(join, r.width / 3, r.height / 2)
        var p = Path()
        p.move(to: CGPoint(x: r.minX - j, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - j), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + j))
        p.addQuadCurve(to: CGPoint(x: r.minX + j, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - j, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + j), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - j))
        p.addQuadCurve(to: CGPoint(x: r.maxX + j, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct PrintStrip: View {
    var height: CGFloat
    var caption: String

    var body: some View {
        K.print.frame(height: height)
            .overlay {
                #if os(macOS)
                if let printImage = ClipAssets.printImage {
                    Image(nsImage: printImage).resizable().scaledToFill().accessibilityHidden(true)
                }
                #else
                if let printImage = ClipAssets.printImage {
                    Image(uiImage: printImage).resizable().scaledToFill().accessibilityHidden(true)
                }
                #endif
            }
            .clipped()
            .overlay(alignment: .bottomLeading) {
                Text(verbatim: caption).font(.fact(11)).tracking(0.45).foregroundStyle(K.chalk)
                    .padding(.horizontal, 9).padding(.vertical, 5).background(K.frame)
                    .padding(12)
            }
            .clipShape(RoundedRectangle(cornerRadius: KRNLTokens.Radius.page, style: .continuous))
    }
}

struct KRNLWordmark: View {
    var dark = true
    var width: CGFloat = 58
    private var logo: Image {
        #if os(macOS)
        Image(nsImage: (dark ? ClipAssets.onInk : ClipAssets.onPaper) ?? NSImage())
        #else
        Image(uiImage: (dark ? ClipAssets.onInk : ClipAssets.onPaper) ?? UIImage())
        #endif
    }

    var body: some View {
        logo.resizable().scaledToFit().frame(width: width, height: width * 232 / 745)
            .accessibilityLabel("KRNL")
    }
}

#if os(macOS)
enum ClipAppearance: String, CaseIterable {
    case mixed = "Mixed", light = "Light", dark = "Dark"
    static let key = "clip.appearance"
    var frame: Color { self == .light ? K.pale : K.frame }
    var frameText: Color { self == .light ? K.ink : K.chalk }
    var quiet: Color { self == .light ? K.muted : K.quiet }
    var divider: Color { self == .light ? K.line : K.divider }
    var hover: Color { self == .light ? K.fog : K.hover }
    var page: Color { self == .dark ? K.carbon : (self == .light ? K.white : K.sheet) }
    var text: Color { self == .dark ? K.chalk : K.ink }
    var muted: Color { self == .dark ? K.ash : K.muted }
    var line: Color { self == .dark ? K.smoke : K.line }
    var selection: Color { self == .dark ? K.sheet : K.ink }
    var selectedText: Color { self == .dark ? K.ink : K.chalk }
    var selectedScheme: ColorScheme { self == .dark ? .light : .dark }
    var hoverText: Color { self == .dark ? K.muted : K.ash }
    var tint: Color { self == .dark ? K.coral : K.focus }
    var scheme: ColorScheme { self == .dark ? .dark : .light }
    var frameScheme: ColorScheme { self == .light ? .light : .dark }
}

struct ClipButton: ButtonStyle {
    var primary = false
    @Environment(\.colorScheme) var scheme
    @Environment(\.isEnabled) var enabled
    @Environment(\.controlSize) var size

    func makeBody(configuration: Configuration) -> some View {
        let ink = scheme == .dark ? K.chalk : K.ink
        let small = size == .small || size == .mini
        return configuration.label
            .font(.label(small ? 11.5 : 13))
            .padding(.horizontal, small ? 9 : 13)
            .frame(minHeight: small ? 26 : (size == .large ? 36 : 32))
            .foregroundStyle(primary ? (scheme == .dark ? K.ink : K.sheet) : ink)
            .background(primary ? ink : ink.opacity(configuration.isPressed ? 0.14 : 0.065),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed && primary ? 0.77 : 1) : 0.4)
    }
}

struct ShortcutKey: View {
    let text: String
    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .padding(.horizontal, 5).frame(minWidth: 19, minHeight: 19)
            .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}
#endif
