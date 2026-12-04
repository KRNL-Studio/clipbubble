import AppIntents
import Photos
import UniformTypeIdentifiers

struct PolishLatestScreenshot: AppIntent {
    static let title: LocalizedStringResource = "Polish Latest Screenshot"
    static let description = IntentDescription("Apply your last Polish style to the latest screenshot in Photos and return a PNG.")
    // Photos can ask for access on the first run.
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        let permission = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard permission == .authorized || permission == .limited else { throw Failure.access }
        guard let screenshotAlbum = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum, subtype: .smartAlbumScreenshots, options: nil
        ).firstObject else { throw Failure.missing }

        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(in: screenshotAlbum, options: options).firstObject else { throw Failure.missing }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo }) else { throw Failure.missing }

        let image = try PolishStagedImage(filename: resource.originalFilename)
        let request = PHAssetResourceRequestOptions()
        request.isNetworkAccessAllowed = false
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: image.url, options: request)
        } catch {
            throw Failure.unavailable
        }
        let preferences = PolishPreferences(defaults: Platform.defaults)
        guard let png = await PolishQuickRender.png(image.url, using: preferences) else { throw Failure.render }
        return .result(value: IntentFile(data: png, filename: "Screenshot polished.png", type: .png))
    }

    private enum Failure: LocalizedError {
        case access, missing, unavailable, render

        var errorDescription: String? {
            switch self {
            case .access: "Allow ClipBubble to read Photos in Settings to polish a screenshot."
            case .missing: "There’s no accessible screenshot in Photos."
            case .unavailable: "The latest screenshot isn’t available on this device."
            case .render: "ClipBubble couldn’t polish the screenshot."
            }
        }
    }
}
