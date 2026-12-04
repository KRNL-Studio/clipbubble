import AppIntents
import Photos
import UniformTypeIdentifiers

/// Back Tap, the Action button or a shortcut: the newest screenshot in your last Polish style, without opening anything.
struct PolishLatestScreenshot: AppIntent, ForegroundContinuableIntent {
    static let title: LocalizedStringResource = "Polish Latest Screenshot"
    static let description = IntentDescription("Apply your last Polish style to the latest screenshot in Photos and return a PNG.")
    // Runs in the background; it comes forward only the first time, when Photos has to ask for access.
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        try await authorize()
        guard let asset = Self.latestScreenshot() else { throw Failure.missing }
        let resources = PHAssetResource.assetResources(for: asset)
        // The edited version when the screenshot was marked up or cropped in Photos, else the original.
        guard let resource = resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo }) else { throw Failure.missing }

        // Removes its folder when it goes out of scope, whatever happens below.
        let image = try PolishStagedImage(filename: resource.originalFilename)
        let request = PHAssetResourceRequestOptions()
        // With iCloud Photos and Optimize Storage, a screenshot taken on another device may only be in iCloud.
        request.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: image.url, options: request)
        } catch {
            throw Failure.unavailable
        }
        let preferences = PolishPreferences(defaults: Platform.defaults)
        guard let png = await PolishQuickRender.png(image.url, using: preferences) else { throw Failure.render }
        return .result(value: IntentFile(data: png, filename: Self.filename(asset), type: .png))
    }

    /// Asks once, from the foreground, where Photos can show its prompt.
    @MainActor
    private func authorize() async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = try await requestToContinueInForeground("ClipBubble needs to ask for access to your screenshots.") {
                await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
        }
        guard status == .authorized || status == .limited else { throw Failure.access }
    }

    private static func latestScreenshot() -> PHAsset? {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        // The Screenshots album, or straight from the library if the album isn't there.
        if let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumScreenshots, options: nil).firstObject {
            return PHAsset.fetchAssets(in: album, options: options).firstObject
        }
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue)
        return PHAsset.fetchAssets(with: .image, options: options).firstObject
    }

    private static func filename(_ asset: PHAsset) -> String {
        guard let date = asset.creationDate else { return "Screenshot polished.png" }
        return "Screenshot \(date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())) polished.png"
    }

    private enum Failure: LocalizedError {
        case access, missing, unavailable, render

        var errorDescription: String? {
            switch self {
            case .access: "Allow ClipBubble to read Photos in Settings to polish a screenshot."
            case .missing: "There’s no accessible screenshot in Photos."
            case .unavailable: "The latest screenshot couldn’t be downloaded. Check your connection and try again."
            case .render: "ClipBubble couldn’t polish the screenshot."
            }
        }
    }
}
