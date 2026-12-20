import UIKit
import UniformTypeIdentifiers

/// Lightweight iOS Share Extension that stages the shared PDF/CSV/statement into the
/// shared App Group container and hands off immediately to the main Lupine app.
final class ShareViewController: UIViewController {
    private static let appGroupID = "group.com.cameronbothner.lupine"
    private static let urlScheme = "lupine-import"

    private struct Manifest: Codable {
        var id: String
        var filename: String
        var createdAt: Date
    }

    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private var handoffURL: URL?
    private var pendingOpenURL: URL?
    private var isAppeared = false
    private var didStartImport = false

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        guard !didStartImport else { return }
        didStartImport = true
        Task { await processSharedItems() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isAppeared = true
        if let url = pendingOpenURL {
            pendingOpenURL = nil
            openHostApp(url: url)
        }
    }

    private func setupUI() {
        let background = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0x0E / 255.0, green: 0x10 / 255.0, blue: 0x13 / 255.0, alpha: 1)
                : UIColor(red: 0xFF / 255.0, green: 0xFF / 255.0, blue: 0xFF / 255.0, alpha: 1)
        }
        let ink = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0xEC / 255.0, green: 0xEF / 255.0, blue: 0xF3 / 255.0, alpha: 1)
                : UIColor(red: 0x14 / 255.0, green: 0x17 / 255.0, blue: 0x1B / 255.0, alpha: 1)
        }
        let muted = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0x8F / 255.0, green: 0x98 / 255.0, blue: 0xA3 / 255.0, alpha: 1)
                : UIColor(red: 0x5B / 255.0, green: 0x64 / 255.0, blue: 0x70 / 255.0, alpha: 1)
        }
        let accent = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0xBA / 255.0, green: 0x95 / 255.0, blue: 0xEE / 255.0, alpha: 1)
                : UIColor(red: 0x67 / 255.0, green: 0x3F / 255.0, blue: 0xA8 / 255.0, alpha: 1)
        }
        let hairline = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0x29 / 255.0, green: 0x2E / 255.0, blue: 0x36 / 255.0, alpha: 1)
                : UIColor(red: 0xE1 / 255.0, green: 0xE4 / 255.0, blue: 0xE9 / 255.0, alpha: 1)
        }

        view.backgroundColor = background
        view.tintColor = accent

        iconView.contentMode = .scaleAspectFill
        iconView.clipsToBounds = true
        iconView.layer.cornerRadius = 14
        iconView.layer.cornerCurve = .continuous
        iconView.layer.borderWidth = 0.5
        iconView.layer.borderColor = hairline.cgColor
        if let iconURL = Bundle(for: ShareViewController.self).url(forResource: "lupine-icon", withExtension: "png"),
           let image = UIImage(contentsOfFile: iconURL.path) {
            iconView.image = image
        } else {
            iconView.backgroundColor = accent.withAlphaComponent(0.12)
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.text = "Opening Lupine"
        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = ink
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0

        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = muted
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0
        detailLabel.alpha = 0
        detailLabel.isHidden = true

        actionButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        actionButton.addTarget(self, action: #selector(handleActionButton), for: .touchUpInside)
        actionButton.alpha = 0
        actionButton.isHidden = true

        let stack = UIStackView(arrangedSubviews: [iconView, titleLabel, detailLabel, actionButton])
        stack.axis = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(6, after: titleLabel)
        stack.setCustomSpacing(16, after: detailLabel)
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -8),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -32),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
        ])
    }

    @objc private func handleActionButton() {
        if let url = handoffURL {
            openHostApp(url: url)
        } else {
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func processSharedItems() async {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            showFailure("No shared file was provided.")
            return
        }

        let providers = items.compactMap(\.attachments).flatMap { $0 }
        guard !providers.isEmpty else {
            showFailure("No supported attachment was found.")
            return
        }

        do {
            guard let extracted = try await extractFirstFile(from: providers) else {
                showFailure("Could not read a PDF, CSV, text file, or image from the shared item.")
                return
            }

            let inboxID = try stageInSharedInbox(data: extracted.data, filename: extracted.filename)
            guard let url = URL(string: "\(Self.urlScheme)://inbox/\(inboxID)") else {
                showFailure("Could not construct handoff URL.")
                return
            }

            handoffURL = url
            if isAppeared {
                openHostApp(url: url)
            } else {
                pendingOpenURL = url
            }
        } catch {
            showFailure(error.localizedDescription)
        }
    }

    private func showOutcome(title: String, detail: String, buttonTitle: String) {
        titleLabel.text = title
        detailLabel.text = detail
        detailLabel.isHidden = false
        actionButton.setTitle(buttonTitle, for: .normal)
        actionButton.isHidden = false
        UIView.animate(withDuration: 0.2) {
            self.detailLabel.alpha = 1
            self.actionButton.alpha = 1
        }
    }

    private func showFailure(_ message: String) {
        handoffURL = nil
        showOutcome(title: "Couldn’t Share to Lupine", detail: message, buttonTitle: "Close")
    }

    private func openHostApp(url: URL) {
        // Walk the responder chain to call UIApplication.open(_:options:completionHandler:)
        // which works across iOS 17–27 Share Extensions.
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { [weak self] success in
                    DispatchQueue.main.async {
                        if success {
                            self?.extensionContext?.completeRequest(returningItems: nil)
                        } else {
                            self?.showManualOpenFallback()
                        }
                    }
                }
                return
            }
            responder = current.next
        }

        // Fallback via NSExtensionContext.open(_:completionHandler:)
        extensionContext?.open(url) { [weak self] success in
            DispatchQueue.main.async {
                if success {
                    self?.extensionContext?.completeRequest(returningItems: nil)
                } else {
                    self?.showManualOpenFallback()
                }
            }
        }
    }

    private func showManualOpenFallback() {
        handoffURL = nil
        showOutcome(
            title: "Ready to Import",
            detail: "Open the Lupine app to review and import this file.",
            buttonTitle: "Done"
        )
    }

    private func stageInSharedInbox(data: Data, filename: String) throws -> String {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.appGroupID
        ) else {
            throw NSError(
                domain: "LupineShareExtension",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Shared App Group container is unavailable."]
            )
        }

        let id = UUID().uuidString
        let itemDir = container
            .appendingPathComponent("ImportInbox", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        let finalName = safeName.isEmpty ? "statement" : safeName
        try data.write(to: itemDir.appendingPathComponent(finalName, isDirectory: false), options: .atomic)

        let manifest = Manifest(id: id, filename: finalName, createdAt: Date())
        let manifestData = try JSONEncoder().encode(manifest)
        try manifestData.write(to: itemDir.appendingPathComponent("manifest.json", isDirectory: false), options: .atomic)
        return id
    }

    private func extractFirstFile(from providers: [NSItemProvider]) async throws -> (data: Data, filename: String)? {
        let orderedTypes: [(UTType, String)] = [
            (.fileURL, ""),
            (.pdf, "pdf"),
            (.commaSeparatedText, "csv"),
            (.tabSeparatedText, "tsv"),
            (.plainText, "txt"),
            (.png, "png"),
            (.heic, "heic"),
            (.jpeg, "jpg"),
            (.webP, "webp"),
            (.tiff, "tiff"),
            (.image, "png"),
            (.data, ""),
        ]

        for provider in providers {
            for (utType, defaultExt) in orderedTypes {
                guard provider.hasItemConformingToTypeIdentifier(utType.identifier) else { continue }
                if utType == .fileURL {
                    if let result = try? await loadFileURL(from: provider) {
                        return result
                    }
                } else if let result = try await loadFileRepresentation(from: provider, type: utType, defaultExt: defaultExt) {
                    return result
                }
            }
        }
        return nil
    }

    private func loadFileURL(from provider: NSItemProvider) async throws -> (data: Data, filename: String)? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let url: URL?
                if let u = item as? URL {
                    url = u
                } else if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = nil
                }
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let bytes = try Data(contentsOf: url)
                    continuation.resume(returning: (bytes, url.lastPathComponent))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func loadFileRepresentation(from provider: NSItemProvider, type: UTType, defaultExt: String) async throws -> (data: Data, filename: String)? {
        let suggestedName = provider.suggestedName
        let fallbackBase = type.conforms(to: .image) ? "screenshot" : "statement"
        let fileResult: (data: Data, filename: String)? = try? await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let url {
                    do {
                        let bytes = try Data(contentsOf: url)
                        var name = url.lastPathComponent
                        if name.isEmpty || name == "file" {
                            name = suggestedName ?? fallbackBase
                        }
                        if URL(fileURLWithPath: name).pathExtension.isEmpty, !defaultExt.isEmpty {
                            name += ".\(defaultExt)"
                        }
                        continuation.resume(returning: (bytes, name))
                        return
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                }
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        if let fileResult { return fileResult }

        return try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, dataError in
                if let data {
                    var name = suggestedName ?? fallbackBase
                    if URL(fileURLWithPath: name).pathExtension.isEmpty, !defaultExt.isEmpty {
                        name += ".\(defaultExt)"
                    }
                    continuation.resume(returning: (data, name))
                } else if let dataError {
                    continuation.resume(throwing: dataError)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
