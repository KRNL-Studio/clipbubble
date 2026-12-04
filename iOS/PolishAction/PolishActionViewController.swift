import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The share sheet's Polish action. It uses the editor without starting the app's history or sync engine.
final class PolishActionViewController: UIViewController {
    private let state = ActionState()
    private lazy var host = UIHostingController(rootView: PolishActionRootView(state: state) { [weak self] in
        self?.finish()
    })
    private var input: PolishStagedImage?
    private var loadTask: Task<Void, Never>?
    private var finished = false

    deinit {
        loadTask?.cancel()
        input = nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = PolishTheme.uiBackground
        host.view.backgroundColor = .clear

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

        guard let action = extensionContext,
              let providers = (action.inputItems as? [NSExtensionItem])?.flatMap({ $0.attachments ?? [] }),
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) else {
            state.phase = .failed("Choose one image to open in Polish.")
            return
        }

        loadTask = Task { [weak self] in
            let staged = await Self.stage(provider)
            guard let self, !Task.isCancelled, !finished else { return }
            loadTask = nil
            if let staged {
                input = staged
                let suite = Bundle.main.object(forInfoDictionaryKey: "PolishAppGroup") as? String
                let defaults = suite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
                state.phase = .ready(staged.url, PolishPreferences(defaults: defaults))
            } else {
                PolishHaptics.error()
                state.phase = .failed("This image couldn’t be loaded from the host app. Try saving it to Photos first.")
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
        return try? await stageData(provider, as: type)
    }

    private static func stageFile(_ provider: NSItemProvider, as type: String) async throws -> PolishStagedImage {
        let box = ProgressBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                let progress = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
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
                box.set(progress)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func stageData(_ provider: NSItemProvider, as type: String) async throws -> PolishStagedImage {
        let box = ProgressBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                let progress = provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                    do {
                        guard let data, !data.isEmpty else { throw error ?? CocoaError(.fileReadCorruptFile) }
                        let suffix = UTType(type)?.preferredFilenameExtension ?? "image"
                        let staged = try PolishStagedImage(filename: "Screenshot." + suffix)
                        try data.write(to: staged.url, options: .atomic)
                        result.resume(returning: staged)
                    } catch {
                        result.resume(throwing: error)
                    }
                }
                box.set(progress)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        loadTask?.cancel()
        loadTask = nil
        // Dismiss with the editor still on screen: blanking it first faded the sheet to an empty background as it
        // slid away. Once the host has taken the sheet down, drop the editor, then the staged file it read from.
        let teardown: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) { self.state.phase = .closed }
            self.input = nil
        }
        guard let context = extensionContext else { return teardown() }
        context.completeRequest(returningItems: nil) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { teardown() } }
        }
    }
}

// MARK: - Cancellation & Root Host View

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: Progress?
    private var cancelled = false

    func set(_ progress: Progress) {
        let shouldCancel = lock.withLock {
            self.progress = progress
            return cancelled
        }
        if shouldCancel { progress.cancel() }
    }

    func cancel() {
        let target = lock.withLock { () -> Progress? in
            cancelled = true
            return progress
        }
        target?.cancel()
    }
}

@MainActor
private final class ActionState: ObservableObject {
    enum Phase {
        case loading
        case ready(URL, PolishPreferences)
        case failed(String)
        case closed

        var transitionKey: Int {
            switch self {
            case .loading: 0
            case .ready: 1
            case .failed: 2
            case .closed: 3
            }
        }
    }

    @Published var phase: Phase = .loading
}

private struct PolishActionRootView: View {
    @ObservedObject var state: ActionState
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            PolishTheme.background.ignoresSafeArea()

            switch state.phase {
            case .loading:
                loadingView
                    .transition(.opacity)

            case .ready(let url, let preferences):
                PolishEditor(
                    url: url,
                    preferences: preferences,
                    memoryLimited: true,
                    onClose: close
                )
                .transition(.opacity)

            case .failed(let message):
                failureView(message)
                    .transition(.opacity)

            case .closed:
                Color.clear
            }
        }
        .fontDesign(.rounded)
        .tint(PolishTheme.tint)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: state.phase.transitionKey)
    }

    private var loadingView: some View {
        VStack(spacing: 18) {
            PolishIconTile(symbol: "sparkles", color: PolishTheme.sky, size: 52, filled: true)

            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(PolishTheme.tint)
                    Text("Opening Image…")
                        .font(.headline.weight(.bold))
                }
                Text("Staging your screenshot for Polish")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                PolishHaptics.soft()
                close()
            } label: {
                Text("Cancel")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(PolishTheme.wash, in: Capsule())
            }
            .buttonStyle(PolishScaleButtonStyle())
            .frame(minHeight: 44)
        }
        .padding(24)
        .frame(maxWidth: 300)
        .polishStudioCard()
        .padding(24)
    }

    private func failureView(_ message: String) -> some View {
        VStack(spacing: 18) {
            PolishIconTile(symbol: "photo.badge.exclamationmark", color: PolishTheme.rose, size: 56, filled: true)

            VStack(spacing: 6) {
                Text("Couldn’t Open Image")
                    .font(.title3.weight(.bold))
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button("Close") {
                PolishHaptics.soft()
                close()
            }
            .buttonStyle(PolishGlowButtonStyle())
            .frame(minHeight: 44)
        }
        .padding(24)
        .frame(maxWidth: 320)
        .polishStudioCard()
        .padding(24)
    }
}
