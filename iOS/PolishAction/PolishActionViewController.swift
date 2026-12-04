import SwiftUI
import UniformTypeIdentifiers

/// The share sheet's Polish action. It uses the editor without starting the app's history or sync engine.
final class PolishActionViewController: UIViewController {
    private let host = UIHostingController(rootView: AnyView(EmptyView()))
    private var input: PolishStagedImage?
    private var loadTask: Task<Void, Never>?
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        host.didMove(toParent: self)

        host.rootView = AnyView(VStack(spacing: 16) {
            ProgressView("Opening image…")
            Button("Cancel") { [weak self] in self?.finish() }.frame(minHeight: 44)
        }.frame(maxWidth: .infinity, maxHeight: .infinity))

        guard let action = extensionContext,
              let providers = (action.inputItems as? [NSExtensionItem])?.flatMap({ $0.attachments ?? [] }),
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) else {
            showFailure()
            return
        }

        loadTask = Task { [weak self] in
            let staged = await Self.stage(provider)
            guard let self, !Task.isCancelled, !finished else { return }
            if let staged {
                input = staged
                let suite = Bundle.main.object(forInfoDictionaryKey: "PolishAppGroup") as? String
                let defaults = suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
                host.rootView = AnyView(PolishEditor(url: staged.url, preferences: PolishPreferences(defaults: defaults),
                                                     memoryLimited: true, onClose: { [weak self] in self?.finish() }))
            } else {
                showFailure()
            }
        }
    }

    private static func stage(_ provider: NSItemProvider) async -> PolishStagedImage? {
        let concreteTypes = provider.registeredTypeIdentifiers.filter {
            guard let type = UTType($0) else { return false }
            return type != .image && type.conforms(to: .image)
        }
        for type in concreteTypes + [UTType.image.identifier] {
            if Task.isCancelled { return nil }
            if let image = try? await stageFile(provider, as: type) { return image }
        }
        // Some hosts publish only a data representation. Stage it before starting the editor.
        guard !Task.isCancelled else { return nil }
        let type = concreteTypes.first ?? UTType.image.identifier
        return try? await withCheckedThrowingContinuation { result in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                do {
                    guard let data else { throw error ?? CocoaError(.fileReadCorruptFile) }
                    let suffix = UTType(type)?.preferredFilenameExtension ?? "image"
                    let staged = try PolishStagedImage(filename: "Screenshot." + suffix)
                    try data.write(to: staged.url)
                    result.resume(returning: staged)
                } catch {
                    result.resume(throwing: error)
                }
            }
        }
    }

    private static func stageFile(_ provider: NSItemProvider, as type: String) async throws -> PolishStagedImage {
        try await withCheckedThrowingContinuation { result in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileReadCorruptFile) }
                    let filename: String
                    if url.pathExtension.isEmpty, let suffix = UTType(type)?.preferredFilenameExtension {
                        filename = "Screenshot." + suffix
                    } else {
                        filename = url.lastPathComponent
                    }
                    let staged = try PolishStagedImage(filename: filename)
                    try FileManager.default.copyItem(at: url, to: staged.url)
                    result.resume(returning: staged)
                } catch {
                    result.resume(throwing: error)
                }
            }
        }
    }

    private func showFailure() {
        host.rootView = AnyView(ContentUnavailableView {
            Label("Couldn’t open image", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text("Choose one image to open in Polish.")
        } actions: {
            Button("Close") { [weak self] in self?.finish() }.frame(minHeight: 44)
        })
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        loadTask?.cancel()
        loadTask = nil
        extensionContext?.completeRequest(returningItems: nil)
    }
}
