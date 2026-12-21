import SwiftUI

/// Use the same vocabulary and samples in the editor, share extension and Mac inspector.
struct CoverSample: View {
    let mode: Mark.Redaction

    var body: some View {
        Group {
            switch mode {
            case .solid: K.ink
            case .paper: K.sheet
            case .hatch:
                Canvas { context, size in
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(K.ink))
                    var p = Path()
                    for x in stride(from: -size.height, to: size.width, by: 5) {
                        p.move(to: CGPoint(x: x, y: size.height))
                        p.addLine(to: CGPoint(x: x + size.height, y: 0))
                    }
                    context.stroke(p, with: .color(K.copy), lineWidth: 1.6)
                }
            case .match, .pixelate, .blur:
                Image(systemName: mode.symbol).font(.system(size: 14, weight: .medium))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 21, height: 16)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .overlay {
            if mode == .solid || mode == .paper || mode == .hatch {
                RoundedRectangle(cornerRadius: 3).strokeBorder(K.field.opacity(0.7), lineWidth: 0.7)
            }
        }
        .accessibilityHidden(true)
    }
}

struct CoverChoices: View {
    let current: Mark.Redaction
    let choose: (Mark.Redaction) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 6) {
            ForEach(Mark.Redaction.allCases, id: \.self) { mode in
                let active = current == mode
                Button { choose(mode) } label: {
                    HStack(spacing: 0) {
                        CoverSample(mode: mode).padding(.trailing, 7)
                        Text(mode.title).font(.label(fontSize, relativeTo: .subheadline))
                            .lineLimit(1).minimumScaleFactor(0.85)
                        Spacer(minLength: 3)
                        if active {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: height)
                    .background(Color.primary.opacity(active ? 0.08 : 0.035), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(active ? (scheme == .dark ? K.coral : K.focus) : Color.primary.opacity(0.14),
                                      lineWidth: active ? 1.5 : 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.title)
                .accessibilityHint(mode.explanation)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        Text(current.explanation)
            .font(.read(fontSize, relativeTo: .footnote))
            .foregroundStyle(current.isOpaque ? (scheme == .dark ? K.ash : K.muted) : (scheme == .dark ? K.coral : K.focus))
            .fixedSize(horizontal: false, vertical: true)
    }

    #if os(macOS)
    private let height: CGFloat = 32
    private let fontSize: CGFloat = 12
    #else
    private let height: CGFloat = 44
    private let fontSize: CGFloat = 15
    #endif
}

struct EffectNotice: View {
    let count: Int
    let replace: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(count == 1 ? "1 area still uses an effect" : "\(count) areas still use effects",
                  systemImage: "exclamationmark.triangle")
                .font(.label(size, relativeTo: .footnote))
            Text("Blur and pixelation can leave details visible.")
                .font(.read(size, relativeTo: .footnote))
                .fixedSize(horizontal: false, vertical: true)
            Button("Replace effects with ink", action: replace)
                .font(.label(size, relativeTo: .footnote)).buttonStyle(.plain).underline()
                .frame(minHeight: height)
        }
        .foregroundStyle(scheme == .dark ? K.apricot : K.focus)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(K.attention.opacity(0.085), in: RoundedRectangle(cornerRadius: 8))
    }

    #if os(macOS)
    private let size: CGFloat = 12
    private let height: CGFloat = 24
    #else
    private let size: CGFloat = 15
    private let height: CGFloat = 44
    #endif
}
