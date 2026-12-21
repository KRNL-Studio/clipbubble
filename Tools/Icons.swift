// Run from the repository root on macOS:
// swiftc Sources/{KRNLTokens,ClipMark}.swift Tools/Icons.swift -o .build/icons && .build/icons
import AppKit
import SwiftUI

@main enum Icons {
    static let master = CGRect(x: 0, y: 0, width: 100, height: 100)
    static let paths = [ClipPlate.Layer.front, .back].map { ClipPlate(layer: $0).path(in: master).cgPath }
    static let charcoal = "#181816", bone = "#F5F4ED", orange = "#ED5017"
    enum Use: Equatable { case mac, ios, dark, tinted, glyph }
    static func color(_ hex: String) -> CGColor {
        let n = Int(hex.dropFirst(), radix: 16)!
        return CGColor(srgbRed: CGFloat(n >> 16) / 255, green: CGFloat(n >> 8 & 255) / 255,
                       blue: CGFloat(n & 255) / 255, alpha: 1)
    }
    static func palette(_ use: Use) -> [String] {
        if use == .tinted { return ["#000000", "#FFFFFF", "#A8A8A8"] }
        return [use == .dark ? "#0E0E0D" : charcoal, bone, orange]
    }

    static func png(_ size: Int, _ use: Use) -> Data {
        let alpha = use == .mac || use == .glyph
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        let colors = palette(use).map(color)
        context.translateBy(x: 0, y: CGFloat(size))
        context.scaleBy(x: CGFloat(size) / 100, y: -CGFloat(size) / 100)
        if use == .mac {
            let margin: CGFloat = size <= 32 ? 3 : 10
            let tile = CGPath(roundedRect: master.insetBy(dx: margin, dy: margin), cornerWidth: 18.5,
                              cornerHeight: 18.5, transform: nil)
            context.addPath(tile)
            context.setFillColor(colors[0])
            context.fillPath()
            context.setStrokeColor(color("#454542"))
            context.setLineWidth(0.85)
            context.addPath(tile)
            context.strokePath()
            context.translateBy(x: margin, y: margin)
            context.scaleBy(x: 1 - margin / 50, y: 1 - margin / 50)
        } else if use != .glyph {
            context.setFillColor(colors[0])
            context.fill(master)
        }
        let inset: CGFloat = use == .glyph || size <= 32 ? 0 : 7
        context.translateBy(x: inset, y: inset)
        context.scaleBy(x: 1 - inset / 50, y: 1 - inset / 50)
        for i in paths.indices {
            context.addPath(paths[i])
            context.setFillColor(colors[i + 1])
            context.fillPath()
        }
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    static func pathData(_ path: CGPath) -> String {
        var result = ""
        path.applyWithBlock { element in
            let command = element.pointee
            func xy(_ i: Int) -> String { "\(Int(command.points[i].x.rounded())) \(Int(command.points[i].y.rounded()))" }
            switch command.type {
            case .moveToPoint: result += "M" + xy(0)
            case .addLineToPoint: result += "L" + xy(0)
            case .addQuadCurveToPoint: result += "Q" + xy(0) + " " + xy(1)
            case .closeSubpath: result += "Z"
            default: fatalError("Unsupported icon segment")
            }
        }
        return result
    }

    static func svg(_ use: Use) -> String {
        let colors = palette(use)
        let tile = use == .mac
            ? ##"<rect x="10" y="10" width="80" height="80" rx="18.5" fill="\##(charcoal)" stroke="#454542" stroke-width=".85"/>"##
            : #"<rect width="100" height="100" fill="\#(colors[0])"/>"#
        let inset = use == .mac ? 15.6 : 7
        let art = paths.indices.map { #"<path fill="\#(colors[$0+1])" d="\#(pathData(paths[$0]))"/>"# }.joined()
        let group = use == .glyph ? art : tile + #"<g transform="translate(\#(inset) \#(inset)) scale(\#(use == .mac ? 0.688 : 0.86))">\#(art)</g>"#
        return #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="1024" height="1024">\#(group)</svg>"# + "\n"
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
