import SwiftUI

/// What an item is, as the iPhone shows and filters it.
enum Look: String, CaseIterable, Identifiable {
    case text = "Text", link = "Links", image = "Images", file = "Files"

    var id: Self { self }

    var name: String {
        switch self {
        case .text: return "Text"
        case .link: return "Link"
        case .image: return "Image"
        case .file: return "File"
        }
    }

    var symbol: String {
        switch self {
        case .text: return "text.alignleft"
        case .link: return "link"
        case .image: return "photo"
        case .file: return "doc"
        }
    }

    /// Behind the type's label, with `K.ink` text.
    var pastel: Color {
        switch self {
        case .text: return K.fog
        case .link: return K.pearl
        case .image: return K.sandal
        case .file: return K.apricot
        }
    }

    var tint: Color {
        switch self {
        case .text: return Brand.muted
        case .link: return Brand.tint
        case .image: return Brand.text
        case .file: return Brand.tint
        }
    }
}

extension Clip {
    var look: Look {
        switch kind {
        case "text": return isLink ? .link : .text
        case "image": return .image
        default: return imagePath != nil ? .image : .file
        }
    }

    /// One web address and nothing else. Every list asks this of every item, so the cheap checks come first.
    private var isLink: Bool {
        guard text.utf8.count <= 8192 else { return false }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = t.prefix(8).lowercased()
        guard head.hasPrefix("http://") || head.hasPrefix("https://"), !t.contains(where: \.isWhitespace),
              let scheme = URL(string: t)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

extension Clip {
    /// Only presentation changes. Copy, share and search still use the complete original text.
    var webPreview: (host: String, path: String)? {
        guard look == .link,
              let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host, !host.isEmpty else { return nil }
        let authority = host + (url.port.map { ":\($0)" } ?? "")
        var detail = url.percentEncodedPath == "/" ? "" : url.percentEncodedPath
        if let query = url.percentEncodedQuery, !query.isEmpty { detail += "?" + query }
        if let fragment = url.percentEncodedFragment, !fragment.isEmpty { detail += "#" + fragment }
        return (authority, detail)
    }

    var isCodeSnippet: Bool {
        guard kind == "text" else { return false }
        let start = text.prefix(200).drop(while: \.isWhitespace)
        return ["git ", "npm ", "cd ", "ssh ", "sudo ", "brew ", "$ ", "{", "func ", "let ", "const ", "import "]
            .contains { start.hasPrefix($0) }
    }
}
