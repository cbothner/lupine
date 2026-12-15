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

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private var handoffURL: URL?
    private var didStartImport = false

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartImport else { return }
        didStartImport = true
        Task { await processSharedItems() }
    }

    private func setupUI() {
        view.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.96)
        view.tintColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor(red: 0xBA / 255.0, green: 0x95 / 255.0, blue: 0xEE / 255.0, alpha: 1)
                : UIColor(red: 0x67 / 255.0, green: 0x3F / 255.0, blue: 0xA8 / 255.0, alpha: 1)
        }

        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16
        card.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.text = "Importing to Lupine"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0

        detailLabel.text = "Preparing file…"
        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0

        spinner.startAnimating()

        actionButton.setTitle("Close", for: .normal)
        actionButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        actionButton.addTarget(self, action: #selector(handleActionButton), for: .touchUpInside)
        actionButton.isHidden = true

        let stack = UIStackView(arrangedSubviews: [spinner, titleLabel, detailLabel, actionButton])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(stack)
        view.addSubview(card)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 28),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -28),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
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
                showFailure("Could not read a PDF, CSV, or text file from the shared item.")
                return
            }

            let inboxID = try stageInSharedInbox(data: extracted.data, filename: extracted.filename)
            guard let url = URL(string: "\(Self.urlScheme)://inbox/\(inboxID)") else {
                showFailure("Could not construct handoff URL.")
                return
            }

            handoffURL = url
            detailLabel.text = "Opening Lupine with \(extracted.filename)…"
            openHostApp(url: url)
        } catch {
            showFailure(error.localizedDescription)
        }
    }

    private func showFailure(_ message: String) {
        spinner.stopAnimating()
        spinner.isHidden = true
        titleLabel.text = "Couldn’t Share to Lupine"
        detailLabel.text = message
        handoffURL = nil
        actionButton.setTitle("Close", for: .normal)
        actionButton.isHidden = false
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
        spinner.stopAnimating()
        spinner.isHidden = true
        titleLabel.text = "Ready to Import"
        detailLabel.text = "Open the Lupine app to review and import this file."
        handoffURL = nil
        actionButton.setTitle("Done", for: .normal)
        actionButton.isHidden = false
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
        let fileResult: (data: Data, filename: String)? = try? await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let url {
                    do {
                        let bytes = try Data(contentsOf: url)
                        var name = url.lastPathComponent
                        if name.isEmpty || name == "file" {
                            name = suggestedName ?? "statement"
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
                    var name = suggestedName ?? "statement"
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
