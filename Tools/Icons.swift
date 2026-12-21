// Run from the repository root on macOS:
// swiftc Sources/ClipMark.swift Tools/Icons.swift -o .build/icons && .build/icons
import AppKit
import SwiftUI

@main enum Icons {
    static let side = PressArtwork.side
    static let bounds = CGRect(x: 0, y: 0, width: side, height: side)
    enum Use { case mac, ios, dark, tinted, glyph }

    static func palette(_ use: Use) -> (base: String, ink: String) {
        switch use {
        case .dark: return ("#161411", "#FF5010")
        case .tinted: return ("#101010", "#FFFFFF")
        default: return ("#FF5010", "#161411")
        }
    }

    static func color(_ hex: String) -> CGColor {
        let n = Int(hex.dropFirst(), radix: 16)!
        return CGColor(srgbRed: CGFloat(n >> 16) / 255, green: CGFloat(n >> 8 & 255) / 255,
                       blue: CGFloat(n & 255) / 255, alpha: 1)
    }

    static func tile(_ use: Use, _ size: Int) -> CGPath {
        guard use == .mac || use == .glyph else { return CGPath(rect: bounds, transform: nil) }
        let inset: CGFloat = use == .glyph ? 0 : (size <= 32 ? 3.6 : 12)
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let r = rect.width * 0.235
        return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    static func png(_ size: Int, _ use: Use) -> Data {
        let alpha = use == .mac || use == .glyph
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        let colors = palette(use)
        let scale = CGFloat(size) / side
        context.translateBy(x: 0, y: CGFloat(size))
        context.scaleBy(x: scale, y: -scale)
        let mask = tile(use, size)
        let box = mask.boundingBoxOfPath
        context.addPath(mask)
        context.clip()
        context.setFillColor(color(colors.base))
        context.fill(bounds)
        context.translateBy(x: box.minX, y: box.minY)
        context.scaleBy(x: box.width / side, y: box.height / side)
        context.setFillColor(color(colors.ink))
        context.addPath(PressArtwork.artwork(pixels: box.width * scale))
        context.fillPath()
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    static func number(_ v: CGFloat) -> String { String(Double((v * 100).rounded() / 100)) }

    static func pathData(_ path: CGPath) -> String {
        var result = ""
        path.applyWithBlock { element in
            let command = element.pointee
            func xy(_ i: Int) -> String { "\(number(command.points[i].x)) \(number(command.points[i].y))" }
            switch command.type {
            case .moveToPoint: result += "M" + xy(0)
            case .addLineToPoint: result += "L" + xy(0)
            case .addQuadCurveToPoint: result += "Q" + xy(0) + " " + xy(1)
            case .addCurveToPoint: result += "C" + xy(0) + " " + xy(1) + " " + xy(2)
            case .closeSubpath: result += "Z"
            @unknown default: fatalError("Unsupported icon segment")
            }
        }
        return result
    }

    // The small SVG is also a pair of plain, self-contained paths for the Windows renderer.
    static func svg(_ use: Use) -> String {
        let colors = palette(use)
        let mask = tile(use, 1024)
        let background = #"<path fill="\#(colors.base)" d="\#(pathData(mask))"/>"#
        let art: String
        if use == .glyph {
            let ink = PressArtwork.solid.intersection(mask)
            art = #"<path fill="\#(colors.ink)" d="\#(pathData(ink))"/>"#
        } else {
            let dots = PressArtwork.dots.map {
                #"<circle cx="\#(number($0.midX))" cy="\#(number($0.midY))" r="\#(number($0.width / 2))"/>"#
            }.joined()
            let transform = use == .mac ? "translate(12 12) scale(.8)" : "translate(0 0)"
            art = #"<defs><clipPath id="tile">\#(background)</clipPath></defs><g clip-path="url(#tile)"><g fill="\#(colors.ink)" transform="\#(transform)">\#(dots)</g></g>"#
        }
        return #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120" width="1024" height="1024">\#(background)\#(art)</svg>"# + "\n"
    }

    static func main() throws {
        func save(_ data: Data, _ destination: String) throws {
            try data.write(to: URL(fileURLWithPath: destination), options: .atomic)
        }
        for (file, use) in [("icon", Use.mac), ("icon-ios", .ios), ("icon-ios-dark", .dark), ("mark", .glyph)] {
            try save(Data(svg(use).utf8), "Assets/\(file).svg")
        }
        let catalog = "iOS/Sources/Assets.xcassets/AppIcon.appiconset"
        try save(png(1024, .ios), "\(catalog)/icon.png")
        try save(png(1024, .dark), "\(catalog)/icon-dark.png")
        try save(png(1024, .tinted), "\(catalog)/icon-tinted.png")
        try save(png(1024, .ios), "iOS/PolishAction/Assets.xcassets/AppIcon.appiconset/icon.png")
        try save(png(1024, .ios), "iOS/AppStore/design/img/app-icon.png")
        try save(png(1024, .mac), "Assets/clipbubble-app-icon.png")
        try save(Data(svg(.glyph).utf8), "Linux/clipbubble/mark.svg")
        let set = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).iconset")
        try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: set) }
        for side in [16, 32, 128, 256, 512] {
            for scale in 1...2 {
                let name = "icon_\(side)x\(side)\(scale == 1 ? "" : "@2x").png"
                try save(png(side * scale, .mac), set.appendingPathComponent(name).path)
            }
        }
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        build.arguments = ["--convert", "icns", "--output", "Assets/AppIcon.icns", set.path]
        try build.run()
        build.waitUntilExit()
        precondition(build.terminationStatus == 0)

        // ICO directory followed by a complete PNG at each Windows shell size.
        let sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
        var header = Data([0, 0, 1, 0, UInt8(sizes.count), 0]), payload = Data()
        for size in sizes {
            let data = png(size, .mac), edge = UInt8(truncatingIfNeeded: size)
            header.append(contentsOf: [edge, edge, 0, 0, 1, 0, 32, 0])
            for value in [data.count, 6 + 16 * sizes.count + payload.count] {
                withUnsafeBytes(of: UInt32(value).littleEndian) { header.append(contentsOf: $0) }
            }
            payload.append(data)
        }
        try save(header + payload, "Windows/ClipBubble.ico")
    }
}
