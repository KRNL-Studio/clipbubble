import SwiftUI

/// Two offset copies. The return stroke from the rear sheet passes through the C.
/// This 100-unit drawing also supplies the paths for every packaged icon (Tools/Icons.swift).
struct ClipPlate: Shape {
    enum Layer { case front, back }
    let layer: Layer

    func path(in rect: CGRect) -> Path {
        var p = Path()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width / 100, y: rect.minY + y * rect.height / 100)
        }
        func line(_ x: CGFloat, _ y: CGFloat) { p.addLine(to: point(x, y)) }
        func bend(_ x: CGFloat, _ y: CGFloat, _ toX: CGFloat, _ toY: CGFloat) {
            p.addQuadCurve(to: point(toX, toY), control: point(x, y))
        }
        switch layer {
        case .front:
            p.move(to: point(70, 48))
            line(58, 48); line(58, 47); bend(58, 43, 54, 43)
            line(27, 43); bend(23, 43, 23, 47)
            line(23, 73); bend(23, 77, 27, 77)
            line(54, 77); bend(58, 77, 58, 73)
            line(58, 72); line(70, 72); line(70, 75)
            bend(70, 89, 56, 89); line(25, 89); bend(11, 89, 11, 75)
            line(11, 45); bend(11, 31, 25, 31)
            line(56, 31); bend(70, 31, 70, 45)
        case .back:
            p.move(to: point(31, 24))
            line(31, 18); bend(31, 11, 38, 11)
            line(74, 11); bend(89, 11, 89, 26)
            line(89, 52); bend(89, 66, 75, 66)
            line(41, 66); bend(39, 66, 39, 64)
            line(39, 56); bend(39, 54, 41, 54)
            line(72, 54); bend(76, 54, 76, 50)
            line(76, 28); bend(76, 24, 72, 24)
        }
        p.closeSubpath()
        return p
    }
}

struct ClipMark: View {
    var size: CGFloat
    var paper = KRNLTokens.Color.sheet
    var signal = KRNLTokens.Color.attention

    var body: some View {
        ZStack {
            ClipPlate(layer: .front).fill(paper)
            ClipPlate(layer: .back).fill(signal)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct ClipBadge: View {
    var size: CGFloat
    var body: some View {
        let tile = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        ClipMark(size: size * 0.86)
            .frame(width: size, height: size)
            .background(KRNLTokens.Color.frame, in: tile)
            .overlay(tile.strokeBorder(KRNLTokens.Color.smoke, lineWidth: max(0.5, size / 80)))
            .accessibilityHidden(true)
    }
}
