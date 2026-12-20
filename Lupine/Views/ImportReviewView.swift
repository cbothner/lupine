import SwiftUI
import Foundation
import CoreGraphics
import ImageIO

/// Fava-inspired import review sheet for files shared via the Share Sheet, Open-In,
/// Files picker, or the ledger's configured `import_dirs`.
struct ImportReviewView: View {
    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case newOnly = "New"
        case needsReview = "Needs Account"
        case duplicates = "Duplicates"
        var id: Self { self }
    }

    private struct QuickAccountTarget: Identifiable {
        let itemID: UUID
        let postingID: UUID
        let currentAccount: String
        let date: Date
        let title: String
        var id: String { "\(itemID.uuidString):\(postingID.uuidString)" }
    }

    let file: PendingImportFile
    let store: LedgerStore
    let openFile: () -> Void
    let openFolder: () -> Void
    let onClose: () -> Void

    @Environment(\.ledgerFormat) private var format
    @State private var loading = false
    @State private var result: LedgerImportExtractionResult?
    @State private var items: [ImportDraftItem] = []
    @State private var selectedImporterName: String?
    @State private var destinationFile = ""
    @State private var filter: Filter = .all
    @State private var editingItem: ImportDraftItem?
    @State private var quickAccountTarget: QuickAccountTarget?
    @State private var pickingCommonAccount = false
    @State private var commonAccount = ""
    @State private var flipSigns = false
    @State private var userOverrodeFlipSigns = false
    @State private var screenshotCurrency = "CAD"
    @State private var cachedSuggestions: LedgerEntrySuggestions?
    @State private var screenshotCurrencyChoices: [String] = []
    @State private var manuallyToggledIDs: Set<UUID> = []
    @State private var saving = false
    @State private var showSavingSpinner = false
    @State private var saveError: String?
    @State private var runError: String?
    @State private var showTraceback = false
    @State private var importedNotice: String?
    @State private var didInitialExtract = false

    private var decimalSeparator: String { Locale.current.decimalSeparator ?? "." }

    private var isImageImport: Bool {
        ScreenshotImporter.isImageFile(file.fileURL)
    }

    private var fileIconName: String {
        if isImageImport { return "photo" }
        return file.fileURL.pathExtension.lowercased() == "pdf" ? "doc.richtext" : "tablecells"
    }

    private var needsCommonAccount: Bool {
        guard result?.screenshotImport != nil else { return false }
        return acceptedItems.contains { item in
            guard let meta = item.screenshot,
                  let posting = item.postings.first(where: { $0.id == meta.commonPostingID }) else {
                return false
            }
            return posting.account.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private var pendingItems: [ImportDraftItem] {
        items.filter { !$0.isImported }
    }

    private var acceptedItems: [ImportDraftItem] {
        items.filter { $0.isAccepted && !$0.isImported }
    }

    private var duplicateCount: Int {
        items.filter(\.isDuplicate).count
    }

    private var newCount: Int {
        items.filter { !$0.isDuplicate }.count
    }

    private var needsReviewCount: Int {
        guard let document = store.document else { return 0 }
        return items.filter { !$0.isImported && $0.needsAccountReview(in: document) }.count
    }

    private var filteredItems: [ImportDraftItem] {
        guard let document = store.document else { return items }
        switch filter {
        case .all:
            return items
        case .newOnly:
            return items.filter { !$0.isDuplicate }
        case .needsReview:
            return items.filter { !$0.isImported && $0.needsAccountReview(in: document) }
        case .duplicates:
            return items.filter(\.isDuplicate)
        }
    }

    private func isOnlyMissingCommonLeg(_ item: ImportDraftItem) -> Bool {
        guard let meta = item.screenshot,
              let commonPosting = item.postings.first(where: { $0.id == meta.commonPostingID }),
              commonPosting.account.trimmingCharacters(in: .whitespaces).isEmpty else {
            return false
        }
        return item.postings.allSatisfy { posting in
            if posting.id == meta.commonPostingID {
                var copy = posting
                copy.account = "Assets:Placeholder"
                return copy.formattedLines(decimalSeparator: decimalSeparator) != nil
            }
            return posting.formattedLines(decimalSeparator: decimalSeparator) != nil
        }
    }

    private var firstAcceptedValidationError: String? {
        guard let document = store.document else { return nil }
        for item in acceptedItems {
            if isOnlyMissingCommonLeg(item) { continue }
            switch item.validationStatus(in: document, decimalSeparator: decimalSeparator) {
            case .valid, .autoBalanced, .needsBooking:
                continue
            case .invalid(let msg):
                return "\(LedgerDates.iso(item.date)) · \(item.headline): \(msg)"
            case .unbalanced:
                return "\(LedgerDates.iso(item.date)) · \(item.headline) does not balance."
            }
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.state == .starting || store.state == .opening || (store.hasSource && store.document == nil && store.folder != nil) {
                    waitingForLedgerView
                } else if !store.hasSource || store.isSample {
                    noFolderView
                } else if store.folder == nil {
                    needsFolderAccessView
                } else if loading || (isImageImport && !didInitialExtract && store.state == .ready) {
                    extractingView
                } else if let runError {
                    fatalErrorView(runError)
                } else if let result, let document = store.document {
                    reviewContent(result: result, document: document)
                } else {
                    waitingForLedgerView
                }
            }
            .background(LedgerStyle.background.ignoresSafeArea())
            .foregroundStyle(LedgerStyle.ink)
            .ledgerNavigationTitle("Import")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { onClose() }
                        .disabled(saving)
                }
                if !items.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        bulkMenu
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let document = store.document, result != nil, !items.isEmpty {
                    bottomCommitBar(document: document)
                }
            }
        }
        .tint(LedgerStyle.accent)
        .interactiveDismissDisabled(saving)
        .ledgerDelayedFlag(saving, into: $showSavingSpinner)
        .sheet(item: $editingItem) { item in
            if let document = store.document {
                ImportTransactionEditor(item: item, document: document) { updated in
                    if let idx = items.firstIndex(where: { $0.id == updated.id }) {
                        items[idx] = updated
                        manuallyToggledIDs.insert(updated.id)
                    }
                }
                .environment(\.ledgerFormat, document.presentation.format)
            }
        }
        .sheet(item: $quickAccountTarget) { target in
            if let document = store.document {
                QuickAccountPickerSheet(
                    document: document,
                    date: target.date,
                    currentAccount: target.currentAccount,
                    transactionTitle: target.title
                ) { chosenAccount in
                    applyQuickAccount(chosenAccount, itemID: target.itemID, postingID: target.postingID)
                }
            }
        }
        .sheet(isPresented: $pickingCommonAccount) {
            if let document = store.document {
                let refDate = items.first?.date ?? Date.now
                QuickAccountPickerSheet(
                    document: document,
                    date: refDate,
                    currentAccount: commonAccount,
                    transactionTitle: "Shared leg for \(pendingItems.count) transaction\(pendingItems.count == 1 ? "" : "s")",
                    navigationTitle: "Shared Account",
                    prioritizeBalanceSheet: true
                ) { chosenAccount in
                    applyCommonAccountSelection(chosenAccount, document: document)
                }
            }
        }
        .task(id: store.state == .ready && store.folder != nil && store.document != nil) {
            guard !didInitialExtract, store.state == .ready, store.folder != nil, let document = store.document else { return }
            didInitialExtract = true
            destinationFile = document.root
            await runExtraction(importerName: nil)
        }
    }

    private var noFolderView: some View {
        VStack(spacing: 12) {
            Text("No ledger open")
                .font(.headline)
            Button(action: openFile) {
                Text("Open Ledger File")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(LedgerPress())
        }
        .padding(LedgerStyle.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var needsFolderAccessView: some View {
        let folderURL = store.pendingFolderHint
        let rawName = folderURL?.lastPathComponent ?? ""
        let folderName = rawName.isEmpty ? "your ledger folder" : rawName
        let trail = folderURL.map { LedgerFiles.displayTrail(for: $0) }
        return VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("Allow access to “\(folderName)”")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if let trail {
                    Text(verbatim: trail)
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.faint)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Text("Select this folder to run your Python importers.")
                    .font(.footnote)
                    .foregroundStyle(LedgerStyle.muted)
                    .multilineTextAlignment(.center)
            }

            Button(action: openFolder) {
                Text("Select “\(folderName)”")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(LedgerStyle.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(LedgerPress())
        }
        .padding(28)
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var waitingForLedgerView: some View {
        LedgerDelayedLoading {
            StatementImportLoadingView(displayName: file.displayName, title: "Loading ledger…")
        }
    }

    @ViewBuilder
    private var extractingView: some View {
        if isImageImport {
            ScreenshotScanLoadingView(fileURL: file.fileURL, displayName: file.displayName)
        } else {
            StatementImportLoadingView(displayName: file.displayName, title: "Running importers…")
        }
    }

    private func fatalErrorView(_ message: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                filePill
                VStack(alignment: .leading, spacing: 8) {
                    Label("Import Failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LedgerStyle.clay)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(LedgerStyle.ink)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LedgerStyle.peach, in: RoundedRectangle(cornerRadius: 10))

                Button {
                    Task { await runExtraction(importerName: selectedImporterName) }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(LedgerPress())
            }
            .padding(LedgerStyle.margin)
            .frame(maxWidth: LedgerStyle.readableWidth)
            .frame(maxWidth: .infinity)
        }
    }

    private func reviewContent(result: LedgerImportExtractionResult, document: LedgerDocument) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                headerSummaryPanel(result: result, document: document)

                if let importedNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(LedgerStyle.positive)
                        Text(importedNotice)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(LedgerStyle.positive)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 10))
                }

                if let shot = result.screenshotImport {
                    if let note = shot.statusNote {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: shot.usedAI ? "sparkles" : "text.viewfinder")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(LedgerStyle.accent)
                                .padding(.top, 2)
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(LedgerStyle.muted)
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(LedgerStyle.accentTint.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if !items.isEmpty {
                        sharedLegPanel(info: shot, document: document)
                    }
                }

                if let err = result.errorMessage {
                    scriptErrorPanel(message: err, details: result.errorDetails, result: result)
                } else if result.selectedImporter == nil {
                    noMatchPanel(result: result)
                } else if items.isEmpty {
                    emptyEntriesPanel(result: result)
                } else {
                    filterBar
                    if filteredItems.isEmpty {
                        Text("No entries match this filter.")
                            .font(.footnote)
                            .foregroundStyle(LedgerStyle.muted)
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        ForEach(filteredItems) { item in
                            importCard(for: item, document: document)
                        }
                    }
                }
            }
            .padding(LedgerStyle.margin)
            .frame(maxWidth: LedgerStyle.readableWidth)
            .frame(maxWidth: .infinity)
        }
    }

    private var filePill: some View {
        HStack(spacing: 8) {
            Image(systemName: fileIconName)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(LedgerStyle.accent)
            Text(verbatim: file.displayName)
                .font(.system(.footnote, design: .monospaced).weight(.medium))
                .foregroundStyle(LedgerStyle.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .ledgerPanel(radius: 10)
    }

    private func headerSummaryPanel(result: LedgerImportExtractionResult, document: LedgerDocument) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: fileIconName)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(LedgerStyle.accent)
                Text(verbatim: file.displayName)
                    .font(.system(.footnote, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(verbatim: result.screenshotImport?.engineLabel ?? result.configPath)
                    .font(.system(.caption2, design: result.screenshotImport != nil ? .default : .monospaced))
                    .foregroundStyle(LedgerStyle.faint)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            LedgerRule()

            HStack(spacing: 8) {
                Text("Importer")
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.muted)
                Spacer(minLength: 4)
                importerPickerMenu(result: result)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !items.isEmpty {
                LedgerRule()
                HStack(spacing: 8) {
                    Text("Save to")
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.muted)
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(document.files, id: \.self) { path in
                            Button {
                                destinationFile = path
                            } label: {
                                if destinationFile == path {
                                    Label(path, systemImage: "checkmark")
                                } else {
                                    Text(path)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: destinationFile)
                                .font(.system(.caption, design: .monospaced).weight(.medium))
                                .foregroundStyle(LedgerStyle.ink)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(LedgerStyle.faint)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .ledgerInlineMenu()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .ledgerPanel(radius: 11)
    }

    private func importerPickerMenu(result: LedgerImportExtractionResult) -> some View {
        let currentName = result.selectedImporter.flatMap { name in
            result.importers.first(where: { $0.name == name })?.shortName ?? name.components(separatedBy: ".").last
        } ?? "None matched"
        let matched = result.importers.filter(\.matched)
        let others = result.importers.filter { !$0.matched }

        return Menu {
            if !matched.isEmpty {
                Section("Matched") {
                    ForEach(matched) { imp in
                        Button {
                            selectedImporterName = imp.name
                            Task { await runExtraction(importerName: imp.name) }
                        } label: {
                            if result.selectedImporter == imp.name {
                                Label(imp.shortName, systemImage: "checkmark")
                            } else {
                                Text(imp.shortName)
                            }
                        }
                    }
                }
            }
            if !others.isEmpty {
                Section("All configured importers") {
                    ForEach(others) { imp in
                        Button {
                            selectedImporterName = imp.name
                            Task { await runExtraction(importerName: imp.name) }
                        } label: {
                            if result.selectedImporter == imp.name {
                                Label(imp.shortName, systemImage: "checkmark")
                            } else {
                                Text(imp.shortName)
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: currentName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(result.selectedImporter != nil ? LedgerStyle.accent : LedgerStyle.clay)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(LedgerStyle.faint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(result.selectedImporter != nil ? LedgerStyle.accentTint : LedgerStyle.peach, in: RoundedRectangle(cornerRadius: 6))
        }
        .ledgerInlineMenu()
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(.all, count: items.count)
                filterChip(.newOnly, count: newCount)
                if needsReviewCount > 0 {
                    filterChip(.needsReview, count: needsReviewCount)
                }
                if duplicateCount > 0 {
                    filterChip(.duplicates, count: duplicateCount)
                }
            }
        }
    }

    private func filterChip(_ value: Filter, count: Int) -> some View {
        let selected = filter == value
        return Button {
            filter = value
        } label: {
            HStack(spacing: 4) {
                Text(value.rawValue)
                    .font(.caption.weight(selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(selected ? LedgerStyle.background.opacity(0.6) : LedgerStyle.inset, in: Capsule())
            }
            .foregroundStyle(selected ? LedgerStyle.accent : LedgerStyle.muted)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(selected ? LedgerStyle.accentTint : LedgerStyle.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? LedgerStyle.accent.opacity(0.4) : LedgerStyle.line, lineWidth: 0.5))
        }
        .buttonStyle(LedgerPress())
    }

    private func scriptErrorPanel(message: String, details: String?, result: LedgerImportExtractionResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(LedgerStyle.clay)
                VStack(alignment: .leading, spacing: 4) {
                    Text(result.selectedImporter.flatMap { $0.components(separatedBy: ".").last } ?? "Importer Error")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LedgerStyle.clay)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(LedgerStyle.ink)
                }
            }

            if let details, !details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DisclosureGroup("Python traceback", isExpanded: $showTraceback) {
                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(verbatim: details)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(LedgerStyle.muted)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 4)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(LedgerStyle.muted)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LedgerStyle.peach, in: RoundedRectangle(cornerRadius: 11))
    }

    private func noMatchPanel(result: LedgerImportExtractionResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("No importer recognized this file", systemImage: "questionmark.circle")
                .font(.subheadline.weight(.semibold))
            Text("Checked \(result.importers.count) importer\(result.importers.count == 1 ? "" : "s") from \(result.configPath). You can choose an importer manually from the Importer menu above.")
                .font(.footnote)
                .foregroundStyle(LedgerStyle.muted)

            let errors = result.importers.compactMap { imp -> (String, String)? in
                guard let err = imp.error, !err.isEmpty else { return nil }
                return (imp.shortName, err)
            }
            if !errors.isEmpty {
                LedgerRule()
                ForEach(errors, id: \.0) { name, err in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: name).font(.caption.weight(.semibold))
                        Text(verbatim: err).font(.caption2).foregroundStyle(LedgerStyle.clay)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ledgerPanel(radius: 11)
    }

    private func sharedLegPanel(info: ScreenshotImportInfo, document: LedgerDocument) -> some View {
        let missingAccount = commonAccount.trimmingCharacters(in: .whitespaces).isEmpty
        let matchedHint = info.accountHint.flatMap { hint in
            info.suggestedAccount == commonAccount && !commonAccount.isEmpty ? hint : nil
        }

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let matchedHint {
                    Text("Matched “\(matchedHint)”")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .lineLimit(1)
                } else if let hint = info.accountHint, missingAccount {
                    Text("Detected “\(hint)”")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.faint)
                        .lineLimit(1)
                }

                Button {
                    pickingCommonAccount = true
                } label: {
                    HStack(spacing: 8) {
                        if missingAccount {
                            Image(systemName: "plus.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(LedgerStyle.clay)
                            Text("Choose account for the common leg…")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(LedgerStyle.clay)
                        } else {
                            LedgerAccountPath(path: commonAccount)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(LedgerStyle.accent)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(missingAccount ? LedgerStyle.clay.opacity(0.75) : LedgerStyle.faint)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(missingAccount ? LedgerStyle.peach : LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(LedgerPress())
            }
            .padding(12)

            LedgerRule()

            HStack(spacing: 8) {
                Text("Amounts")
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.muted)
                Spacer(minLength: 4)
                Picker("Amounts", selection: Binding(
                    get: { flipSigns },
                    set: { next in
                        userOverrodeFlipSigns = true
                        flipSigns = next
                        for idx in items.indices {
                            ScreenshotImporter.applySignFlip(next, to: &items[idx])
                        }
                        refreshScreenshotDuplicates(document: document)
                    }
                )) {
                    Text("As shown").tag(false)
                    Text("Flip signs").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            if info.hasImplicitCurrency {
                LedgerRule()
                HStack(spacing: 8) {
                    Text("Currency")
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.muted)
                    Spacer(minLength: 4)
                    let choices = screenshotCurrencyChoices.isEmpty ? [screenshotCurrency] : screenshotCurrencyChoices
                    Menu {
                        ForEach(choices.prefix(20), id: \.self) { code in
                            Button {
                                screenshotCurrency = code
                                ScreenshotImporter.applyImplicitCurrency(code, to: &items)
                                refreshScreenshotDuplicates(document: document)
                            } label: {
                                if screenshotCurrency == code {
                                    Label(code, systemImage: "checkmark")
                                } else {
                                    Text(code)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: screenshotCurrency)
                                .font(.system(.caption, design: .monospaced).weight(.semibold))
                                .foregroundStyle(LedgerStyle.ink)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(LedgerStyle.faint)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(LedgerStyle.inset, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .ledgerInlineMenu()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .ledgerPanel(radius: 11)
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(missingAccount ? LedgerStyle.clay.opacity(0.45) : LedgerStyle.line, lineWidth: missingAccount ? 1 : 0.75)
        )
    }

    private func emptyEntriesPanel(result: LedgerImportExtractionResult) -> some View {
        let isScreenshot = result.screenshotImport != nil
        return VStack(alignment: .leading, spacing: 8) {
            Label(
                isScreenshot ? "No transactions found in this screenshot" : "No new transactions extracted",
                systemImage: isScreenshot ? "photo" : "checkmark.circle"
            )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isScreenshot ? LedgerStyle.ink : LedgerStyle.positive)
            Text(
                isScreenshot
                    ? "Try a clearer screenshot showing merchant names, dates, and amounts, or choose a different importer from the Importer menu above."
                    : "The importer recognized \(file.displayName) but returned no new entries (everything in this statement may already be in your ledger)."
            )
                .font(.footnote)
                .foregroundStyle(LedgerStyle.muted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ledgerPanel(radius: 11)
    }

    private func importCard(for item: ImportDraftItem, document: LedgerDocument) -> some View {
        let validation = item.validationStatus(in: document, decimalSeparator: decimalSeparator)
        let dimmed = !item.isAccepted || item.isImported

        return VStack(alignment: .leading, spacing: 8) {
            // Card Header: accept checkbox + aligned top metadata row + tappable payee/memo
            HStack(alignment: .top, spacing: 10) {
                Button {
                    toggleAccepted(item.id)
                } label: {
                    Image(systemName: item.isImported ? "checkmark.seal.fill" : (item.isAccepted ? "checkmark.circle.fill" : "circle"))
                        .font(.title3)
                        .foregroundStyle(item.isImported ? LedgerStyle.positive : (item.isAccepted ? LedgerStyle.positive : LedgerStyle.faint))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle().inset(by: -6))
                }
                .buttonStyle(LedgerPress())
                .disabled(item.isImported)
                .accessibilityLabel(item.isAccepted ? "Skip transaction" : "Accept transaction")

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 6) {
                        Button {
                            guard !item.isImported else { return }
                            editingItem = item
                        } label: {
                            HStack(alignment: .center, spacing: 6) {
                                Text(verbatim: LedgerDates.iso(item.date))
                                    .font(.system(.caption, design: .monospaced).weight(.medium))
                                    .foregroundStyle(LedgerStyle.muted)
                                if item.flag == "!" {
                                    Text("!")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(LedgerStyle.clay)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(LedgerStyle.peach, in: Capsule())
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(LedgerPress())
                        .disabled(item.isImported)

                        Spacer(minLength: 4)

                        statusBadges(item: item)

                        if !item.isImported {
                            Menu {
                                Button {
                                    editingItem = item
                                } label: {
                                    Label("Edit Entry", systemImage: "pencil")
                                }
                                if validation.canImport {
                                    Button {
                                        Task { await commitItems([item], document: document) }
                                    } label: {
                                        Label("Import Only This Entry", systemImage: "square.and.arrow.down")
                                    }
                                }
                                if item.isEdited {
                                    Button("Reset Edits", role: .destructive) {
                                        resetItem(item.id, document: document)
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(LedgerStyle.faint)
                                    .frame(width: 24, height: 18)
                                    .contentShape(Rectangle().inset(by: -8))
                            }
                        }
                    }

                    Button {
                        guard !item.isImported else { return }
                        editingItem = item
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            if case .transaction = item.kind {
                                if !item.payee.isEmpty {
                                    Text(verbatim: item.payee)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(dimmed ? LedgerStyle.muted : LedgerStyle.ink)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(2)
                                }
                                if !item.narration.isEmpty {
                                    Text(verbatim: item.narration)
                                        .font(item.payee.isEmpty ? .subheadline.weight(.semibold) : .footnote)
                                        .foregroundStyle(dimmed ? LedgerStyle.muted : (item.payee.isEmpty ? LedgerStyle.ink : LedgerStyle.muted))
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(2)
                                }
                                if item.payee.isEmpty && item.narration.isEmpty {
                                    Text("Untitled transaction")
                                        .font(.subheadline)
                                        .foregroundStyle(LedgerStyle.muted)
                                }
                            } else {
                                Text(verbatim: item.headline)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(dimmed ? LedgerStyle.muted : LedgerStyle.ink)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(LedgerPress())
                    .disabled(item.isImported)
                    .accessibilityHint(item.isImported ? "" : "Opens editor for payee, memo, and postings")
                }
            }

            if item.isDuplicate {
                duplicateBanner(item.duplicateOf)
            }

            if case .transaction = item.kind {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(item.postings) { posting in
                        postingPreviewRow(posting: posting, item: item, document: document, dimmed: dimmed)
                    }
                }
                .padding(.leading, 38)
            } else {
                Text(verbatim: item.rawDirective)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(LedgerStyle.muted)
                    .padding(.leading, 38)
            }

            if !item.tags.isEmpty {
                LedgerFlowLayout(spacing: 5, lineSpacing: 4) {
                    ForEach(item.tags, id: \.self) { tag in
                        Text(verbatim: tag)
                            .font(.system(.caption2, design: .monospaced).weight(.medium))
                            .foregroundStyle(LedgerStyle.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(LedgerStyle.accentTint, in: Capsule())
                    }
                }
                .padding(.leading, 38)
            }

            if !item.metaDisplay.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(item.metaDisplay, id: \.self) { meta in
                        Text(verbatim: "\(meta.key): \(meta.value)")
                            .font(.caption2)
                            .foregroundStyle(LedgerStyle.muted)
                            .lineLimit(2)
                    }
                }
                .padding(.leading, 38)
            }

            let showInlineError = !validation.canImport && item.isAccepted && !item.isImported && !isOnlyMissingCommonLeg(item)
            if showInlineError {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2)
                    Text(validationMessage(validation))
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(LedgerStyle.clay)
                .padding(.leading, 38)
            }
        }
        .padding(12)
        .background(
            (item.isImported ? LedgerStyle.mint.opacity(0.45) : (item.isAccepted ? LedgerStyle.surface : LedgerStyle.background)),
            in: RoundedRectangle(cornerRadius: 11)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(
                    item.isImported ? LedgerStyle.positive.opacity(0.35)
                        : (!validation.canImport && item.isAccepted && !isOnlyMissingCommonLeg(item) ? LedgerStyle.clay.opacity(0.6)
                        : (item.isDuplicate && !item.isAccepted ? LedgerStyle.line.opacity(0.7) : LedgerStyle.line)),
                    lineWidth: 0.75
                )
        )
    }

    @ViewBuilder
    private func statusBadges(item: ImportDraftItem) -> some View {
        HStack(spacing: 4) {
            if item.isImported {
                badge("Imported", ink: LedgerStyle.positive, fill: LedgerStyle.mint)
            } else {
                if item.isDuplicate {
                    badge("Duplicate", ink: LedgerStyle.clay, fill: LedgerStyle.peach)
                }
                if item.isEdited {
                    badge("Edited", ink: LedgerStyle.accent, fill: LedgerStyle.accentTint)
                }
            }
        }
    }

    private func badge(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(fill, in: Capsule())
    }

    private func duplicateBanner(_ info: LedgerImportDuplicateInfo?) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "doc.on.doc")
                .font(.caption2)
                .foregroundStyle(LedgerStyle.clay)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                if let info {
                    Text("Matches existing: \(info.date) · \(info.title)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(LedgerStyle.ink)
                        .lineLimit(2)
                    if !info.summary.isEmpty {
                        Text(verbatim: info.summary)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(LedgerStyle.muted)
                            .lineLimit(1)
                    }
                } else {
                    Text("Flagged as likely duplicate of an existing ledger entry.")
                        .font(.caption2)
                        .foregroundStyle(LedgerStyle.muted)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LedgerStyle.peach.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
        .padding(.leading, 38)
    }

    private func postingPreviewRow(
        posting: ImportDraftPosting,
        item: ImportDraftItem,
        document: LedgerDocument,
        dimmed: Bool
    ) -> some View {
        let needsFix = ImportDraftItem.postingNeedsReview(posting.account, on: item.date, in: document)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button {
                guard !item.isImported else { return }
                quickAccountTarget = QuickAccountTarget(
                    itemID: item.id,
                    postingID: posting.id,
                    currentAccount: posting.account,
                    date: item.date,
                    title: item.headline
                )
            } label: {
                HStack(spacing: 4) {
                    LedgerAccountPath(path: posting.account.isEmpty ? "Choose account…" : posting.account)
                        .font(.caption.weight(needsFix ? .semibold : .medium))
                        .foregroundStyle(needsFix ? LedgerStyle.clay : (dimmed ? LedgerStyle.muted : LedgerStyle.ink))
                        .multilineTextAlignment(.leading)
                    if needsFix && !item.isImported {
                        Image(systemName: "pencil")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(LedgerStyle.clay)
                    }
                }
                .padding(.horizontal, needsFix ? 7 : 0)
                .padding(.vertical, needsFix ? 3 : 0)
                .background(needsFix ? LedgerStyle.peach : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(LedgerPress())
            .disabled(item.isImported)

            Spacer(minLength: 4)

            if posting.isAutoAmount {
                Text("auto")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(LedgerStyle.faint)
            } else {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(verbatim: "\(posting.negative ? "−" : "")\(posting.quantity) \(posting.currency)")
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .foregroundStyle(dimmed ? LedgerStyle.muted : (posting.negative ? LedgerStyle.clay : LedgerStyle.positive))
                    if !posting.annotation.isEmpty {
                        Text(verbatim: posting.annotation)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(LedgerStyle.faint)
                    }
                }
            }
        }
    }

    private var bulkMenu: some View {
        Menu {
            Button("Select All New (Skip Duplicates)") {
                manuallyToggledIDs.removeAll()
                for i in items.indices where !items[i].isImported {
                    items[i].isAccepted = !items[i].isDuplicate
                }
            }
            Button("Accept All") {
                for i in items.indices where !items[i].isImported {
                    manuallyToggledIDs.insert(items[i].id)
                    items[i].isAccepted = true
                }
            }
            Button("Skip All") {
                for i in items.indices where !items[i].isImported {
                    manuallyToggledIDs.insert(items[i].id)
                    items[i].isAccepted = false
                }
            }
        } label: {
            Image(systemName: "checklist")
                .frame(minWidth: 44, minHeight: 44)
        }
        .disabled(saving)
    }

    private func bottomCommitBar(document: LedgerDocument) -> some View {
        let count = acceptedItems.count
        let validationError = firstAcceptedValidationError
        let canCommit = count > 0 && !needsCommonAccount && validationError == nil && !saving && store.canWrite

        return VStack(alignment: .leading, spacing: 8) {
            LedgerRule()
            if let saveError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill").font(.caption)
                    Text(saveError).font(.caption)
                }
                .foregroundStyle(LedgerStyle.clay)
                .padding(.horizontal, LedgerStyle.margin)
            } else if let validationError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption)
                    Text(validationError).font(.caption)
                }
                .foregroundStyle(LedgerStyle.clay)
                .padding(.horizontal, LedgerStyle.margin)
            }

            HStack(spacing: 12) {
                Button {
                    Task { await commitItems(acceptedItems, document: document) }
                } label: {
                    HStack(spacing: 8) {
                        if saving && showSavingSpinner {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                        Text(commitButtonTitle(count: count))
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 44)
                    .background(canCommit ? LedgerStyle.accent : LedgerStyle.faint.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(LedgerPress())
                .disabled(!canCommit)
            }
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 10)
        }
        .background(.bar)
    }

    private func commitButtonTitle(count: Int) -> String {
        if saving && showSavingSpinner { return "Importing…" }
        if count == 0 {
            return pendingItems.isEmpty ? "All Entries Imported" : "Select Entries to Import"
        }
        return count == 1 ? "Import 1 Entry" : "Import \(count) Entries"
    }

    private func validationMessage(_ status: ImportDraftItem.ValidationStatus) -> String {
        switch status {
        case .invalid(let msg): return msg
        case .unbalanced(let totals):
            let text = totals.amounts(preferred: store.document?.operatingCurrencies.first ?? "CAD")
                .map { format.amount($0, signed: true) }
                .joined(separator: ", ")
            return "Unbalanced by \(text)"
        case .valid, .autoBalanced, .needsBooking:
            return ""
        }
    }

    private func toggleAccepted(_ id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }), !items[idx].isImported else { return }
        manuallyToggledIDs.insert(id)
        items[idx].isAccepted.toggle()
    }

    private func applyCommonAccountSelection(_ account: String, document: LedgerDocument) {
        commonAccount = account
        ScreenshotImporter.applyCommonAccount(account, to: &items)

        if let shot = result?.screenshotImport {
            if !userOverrodeFlipSigns && shot.allAmountsUnsigned {
                let autoFlip = account.hasPrefix("Liabilities:")
                flipSigns = autoFlip
                for idx in items.indices {
                    ScreenshotImporter.applySignFlip(autoFlip, to: &items[idx])
                }
            }
            if shot.hasImplicitCurrency,
               let inferred = cachedSuggestions?.inferredCurrency(for: account, preferred: shot.defaultCurrency) {
                screenshotCurrency = inferred
                ScreenshotImporter.applyImplicitCurrency(inferred, to: &items)
            }
            updateScreenshotCurrencyChoices(info: shot)
        }
        refreshScreenshotDuplicates(document: document)
    }

    private func updateScreenshotCurrencyChoices(info: ScreenshotImportInfo) {
        guard let cachedSuggestions else {
            screenshotCurrencyChoices = [screenshotCurrency]
            return
        }
        screenshotCurrencyChoices = cachedSuggestions.currencyChoices(
            for: commonAccount.isEmpty ? nil : commonAccount,
            preferred: info.defaultCurrency,
            extra: [screenshotCurrency]
        )
    }

    private func refreshScreenshotDuplicates(document: LedgerDocument) {
        guard result?.screenshotImport != nil else { return }
        ScreenshotImporter.markDuplicates(
            in: &items,
            commonAccount: commonAccount,
            document: document,
            decimalSeparator: decimalSeparator,
            respectedManualIDs: manuallyToggledIDs
        )
    }

    private func applyQuickAccount(_ account: String, itemID: UUID, postingID: UUID) {
        guard let itemIndex = items.firstIndex(where: { $0.id == itemID }),
              let postingIndex = items[itemIndex].postings.firstIndex(where: { $0.id == postingID }) else { return }
        items[itemIndex].postings[postingIndex].account = account
        items[itemIndex].isEdited = true
        items[itemIndex].isAccepted = true
        manuallyToggledIDs.insert(itemID)
    }

    private func resetItem(_ id: UUID, document: LedgerDocument) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let defaultCur = document.operatingCurrencies.first ?? "CAD"
        let oldShot = items[idx].screenshot
        var restored = ImportDraftItem(
            id: id,
            from: items[idx].original,
            defaultCurrency: defaultCur,
            decimalSeparator: decimalSeparator
        )
        if let oldShot, restored.postings.count >= 2 {
            restored.screenshot = ScreenshotSourceMeta(
                commonPostingID: restored.postings[0].id,
                counterpartPostingID: restored.postings[1].id,
                baseAmountNegative: oldShot.baseAmountNegative,
                currencyExplicit: oldShot.currencyExplicit,
                rawDateText: oldShot.rawDateText,
                rawAmountText: oldShot.rawAmountText,
                rawNote: oldShot.rawNote,
                usedOCRSign: oldShot.usedOCRSign
            )
            restored.postings[0].account = commonAccount
            ScreenshotImporter.applySignFlip(flipSigns, to: &restored)
            if !oldShot.currencyExplicit {
                for p in restored.postings.indices {
                    restored.postings[p].currency = screenshotCurrency
                }
            }
        }
        items[idx] = restored
        manuallyToggledIDs.remove(id)
        refreshScreenshotDuplicates(document: document)
    }

    private func runExtraction(importerName: String?) async {
        guard let folder = store.folder, let document = store.document else { return }
        loading = true
        runError = nil
        saveError = nil
        importedNotice = nil
        let sep = decimalSeparator
        let targetFile = file

        do {
            let extracted = try await LedgerImportEngine.extractAsync(
                file: targetFile,
                folder: folder,
                document: document,
                importerName: importerName,
                decimalSeparator: sep
            )

            result = extracted
            selectedImporterName = extracted.selectedImporter
            items = extracted.items
            filter = .all
            manuallyToggledIDs = []
            if let shot = extracted.screenshotImport {
                let builtSuggestions = await Task.detached(priority: .userInitiated) {
                    LedgerEntrySuggestions(document: document)
                }.value
                cachedSuggestions = builtSuggestions
                let suggested = shot.suggestedAccount ?? ""
                commonAccount = suggested
                userOverrodeFlipSigns = false
                flipSigns = shot.allAmountsUnsigned && suggested.hasPrefix("Liabilities:")
                screenshotCurrency = shot.defaultCurrency
                screenshotCurrencyChoices = builtSuggestions.currencyChoices(
                    for: suggested.isEmpty ? nil : suggested,
                    preferred: shot.defaultCurrency,
                    extra: [shot.defaultCurrency]
                )
            } else {
                cachedSuggestions = nil
                screenshotCurrencyChoices = []
                commonAccount = ""
                userOverrodeFlipSigns = false
                flipSigns = false
                screenshotCurrency = document.operatingCurrencies.first ?? "CAD"
            }
            loading = false
        } catch {
            runError = error.localizedDescription
            loading = false
        }
    }

    private func commitItems(_ batch: [ImportDraftItem], document: LedgerDocument) async {
        guard !batch.isEmpty, !saving else { return }
        saving = true
        saveError = nil
        defer { saving = false }

        let sep = decimalSeparator
        var formattedEntries: [String] = []
        formattedEntries.reserveCapacity(batch.count)

        for item in batch {
            guard let text = item.formattedBeancount(decimalSeparator: sep) else {
                saveError = "Could not format entry: \(item.headline)"
                return
            }
            formattedEntries.append(text)
        }

        do {
            try await store.save(.appendEntries(path: destinationFile, entries: formattedEntries))
            let importedIDs = Set(batch.map(\.id))
            for i in items.indices where importedIDs.contains(items[i].id) {
                items[i].isImported = true
                items[i].isAccepted = false
            }
            let remainingAccepted = items.filter { $0.isAccepted && !$0.isImported }.count
            if remainingAccepted == 0 && items.allSatisfy({ $0.isImported || $0.isDuplicate }) {
                onClose()
            } else {
                importedNotice = batch.count == 1
                    ? "Imported 1 entry into \(destinationFile)."
                    : "Imported \(batch.count) entries into \(destinationFile)."
            }
        } catch {
            saveError = error.localizedDescription
        }
    }
}

/// Consistent calm loading state for ledger load and non-image statement imports.
private struct StatementImportLoadingView: View {
    let displayName: String
    let title: String

    var body: some View {
        VStack(spacing: 16) {
            LedgerActivityRing(size: 30, lineWidth: 2.5, tint: LedgerStyle.accent, dualArc: true)
            VStack(spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(LedgerStyle.ink)
                Text(verbatim: displayName)
                    .font(.caption)
                    .foregroundStyle(LedgerStyle.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Screenshot preview with a smooth Lupine purple scanning sweep (no spinner).
private struct ScreenshotScanLoadingView: View {
    let fileURL: URL
    let displayName: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previewImage: CGImage?
    @State private var loadFailed = false
    @State private var imageVisible = false
    @State private var scanVisible = false
    @State private var scanStartDate: Date?

    var body: some View {
        Group {
            if loadFailed {
                StatementImportLoadingView(displayName: displayName, title: "Reading screenshot…")
            } else {
                VStack(spacing: 22) {
                    Group {
                        if let cgImage = previewImage {
                            Image(decorative: cgImage, scale: 1.0)
                                .resizable()
                                .scaledToFit()
                                .overlay {
                                    scanOverlay
                                        .opacity(scanVisible ? 1 : 0)
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .overlay {
                                    cardChrome
                                        .opacity(scanVisible ? 1 : 0.45)
                                }
                                .shadow(
                                    color: LedgerStyle.accent.opacity(colorScheme == .dark ? (scanVisible ? 0.30 : 0.10) : (scanVisible ? 0.16 : 0.04)),
                                    radius: 24,
                                    x: 0,
                                    y: 10
                                )
                                .shadow(
                                    color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.10),
                                    radius: 10,
                                    x: 0,
                                    y: 4
                                )
                        }
                    }
                    .frame(maxWidth: 264, maxHeight: 460)
                    .padding(.horizontal, 32)

                    Text("Reading screenshot…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(LedgerStyle.ink)
                }
                .opacity(imageVisible ? 1 : 0)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: fileURL) {
            let url = fileURL
            let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1100,
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                previewImage = decoded
                withAnimation(.easeOut(duration: 0.24)) {
                    imageVisible = true
                }
                guard (try? await Task.sleep(for: .milliseconds(140))) != nil, !Task.isCancelled else { return }
                scanStartDate = .now
                withAnimation(.easeInOut(duration: 0.6)) {
                    scanVisible = true
                }
            } else {
                loadFailed = true
            }
        }
    }

    private var scanOverlay: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let width = geo.size.width
            let trailHeight = min(96, height * 0.26)
            let scanColor = LedgerStyle.accent

            if reduceMotion {
                Rectangle()
                    .fill(scanColor.opacity(colorScheme == .dark ? 0.10 : 0.06))
                    .overlay(alignment: .center) {
                        scanBeam(width: width, color: scanColor, intensity: 0.85)
                    }
            } else if let startDate = scanStartDate {
                TimelineView(.animation) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(startDate))
                    let cycle = 3.0
                    let theta = (elapsed / cycle) * 2.0 * .pi
                    let eased = 0.5 - 0.5 * cos(theta)
                    let velocity = sin(theta) // +1 moving down, -1 moving up, 0 cleanly at both turnarounds
                    let speed = abs(velocity)
                    let pad: CGFloat = 14
                    let y = pad + (height - pad * 2) * eased
                    let trailAlpha = colorScheme == .dark ? 0.34 : 0.24
                    let downOpacity = max(0, velocity)
                    let upOpacity = max(0, -velocity)
                    let beamIntensity = 0.55 + 0.45 * pow(speed, 0.7)

                    ZStack(alignment: .top) {
                        // Soft translucent wash across the screenshot to ground the beam.
                        Color.black.opacity(colorScheme == .dark ? 0.16 : 0.05)

                        // Dual trails cross-fading smoothly through zero velocity at top & bottom.
                        LinearGradient(
                            colors: [scanColor.opacity(0), scanColor.opacity(trailAlpha)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(width: width, height: trailHeight)
                        .offset(y: y - trailHeight)
                        .opacity(downOpacity)

                        LinearGradient(
                            colors: [scanColor.opacity(trailAlpha), scanColor.opacity(0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(width: width, height: trailHeight)
                        .offset(y: y)
                        .opacity(upOpacity)

                        // Glowing purple beam + crisp core line.
                        scanBeam(width: width, color: scanColor, intensity: beamIntensity)
                            .offset(y: y - 9)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func scanBeam(width: CGFloat, color: Color, intensity: Double) -> some View {
        let edgeFade = LinearGradient(
            stops: [
                .init(color: color.opacity(0), location: 0),
                .init(color: color, location: 0.12),
                .init(color: color, location: 0.88),
                .init(color: color.opacity(0), location: 1),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )

        return ZStack {
            Rectangle()
                .fill(edgeFade)
                .frame(width: width, height: 10)
                .opacity((colorScheme == .dark ? 0.58 : 0.44) * intensity)
                .blur(radius: 6)

            Rectangle()
                .fill(edgeFade)
                .frame(width: width, height: 2)
                .opacity(0.6 + 0.4 * intensity)
                .shadow(color: color.opacity(0.65 * intensity), radius: 3, x: 0, y: 0)
        }
        .frame(width: width, height: 18)
    }

    private var cardChrome: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return ZStack {
            shape
                .strokeBorder(
                    LedgerStyle.accent.opacity(colorScheme == .dark ? 0.50 : 0.32),
                    lineWidth: 1
                )

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let inset: CGFloat = 10
                let arm: CGFloat = 18
                let r: CGFloat = 9

                Path { path in
                    // Top-left
                    path.move(to: CGPoint(x: inset, y: inset + arm))
                    path.addLine(to: CGPoint(x: inset, y: inset + r))
                    path.addQuadCurve(to: CGPoint(x: inset + r, y: inset), control: CGPoint(x: inset, y: inset))
                    path.addLine(to: CGPoint(x: inset + arm, y: inset))

                    // Top-right
                    path.move(to: CGPoint(x: w - inset - arm, y: inset))
                    path.addLine(to: CGPoint(x: w - inset - r, y: inset))
                    path.addQuadCurve(to: CGPoint(x: w - inset, y: inset + r), control: CGPoint(x: w - inset, y: inset))
                    path.addLine(to: CGPoint(x: w - inset, y: inset + arm))

                    // Bottom-right
                    path.move(to: CGPoint(x: w - inset, y: h - inset - arm))
                    path.addLine(to: CGPoint(x: w - inset, y: h - inset - r))
                    path.addQuadCurve(to: CGPoint(x: w - inset - r, y: h - inset), control: CGPoint(x: w - inset, y: h - inset))
                    path.addLine(to: CGPoint(x: w - inset - arm, y: h - inset))

                    // Bottom-left
                    path.move(to: CGPoint(x: inset + arm, y: h - inset))
                    path.addLine(to: CGPoint(x: inset + r, y: h - inset))
                    path.addQuadCurve(to: CGPoint(x: inset, y: h - inset - r), control: CGPoint(x: inset, y: h - inset))
                    path.addLine(to: CGPoint(x: inset, y: h - inset - arm))
                }
                .stroke(
                    LedgerStyle.accent.opacity(colorScheme == .dark ? 0.90 : 0.78),
                    style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// Lists statement files sitting inside the ledger's Fava `import_dirs` (e.g. `docs/`) in iCloud Drive.
struct ImportDirPickerSheet: View {
    let folder: URL
    var rootPath: String = LedgerFiles.defaultRootName
    let importDirs: [String]
    let onSelectFile: (PendingImportFile) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var files: [LedgerFiles.ImportDirItem] = []
    @State private var loading = true
    @State private var copyingPath: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView("Scanning \(importDirs.joined(separator: ", "))…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Couldn’t read import directory").font(.headline)
                        Text(errorMessage).font(.footnote).foregroundStyle(LedgerStyle.muted)
                    }
                    .padding(LedgerStyle.margin)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if files.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No files in \(importDirs.joined(separator: ", "))").font(.headline)
                        Text("Share a PDF or CSV from Files, Safari, or Mail using the Share Sheet, or drop statements into your ledger’s import directory.")
                            .font(.subheadline)
                            .foregroundStyle(LedgerStyle.muted)
                    }
                    .padding(LedgerStyle.margin)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(files) { item in
                                Button {
                                    openItem(item)
                                } label: {
                                    HStack(spacing: 10) {
                                        let itemIcon = ScreenshotImporter.isImageFile(URL(fileURLWithPath: item.name))
                                            ? "photo"
                                            : (item.name.lowercased().hasSuffix(".pdf") ? "doc.richtext" : "tablecells")
                                        Image(systemName: itemIcon)
                                            .font(.subheadline)
                                            .foregroundStyle(LedgerStyle.accent)
                                            .frame(width: 22)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: item.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(LedgerStyle.ink)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Text(verbatim: item.directory)
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(LedgerStyle.faint)
                                        }
                                        Spacer(minLength: 4)
                                        if copyingPath == item.relativePath {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Image(systemName: "chevron.right")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(LedgerStyle.faint)
                                        }
                                    }
                                    .padding(.horizontal, LedgerStyle.margin)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(LedgerPress())
                                .disabled(copyingPath != nil)

                                if item.id != files.last?.id {
                                    LedgerRule(opacity: 0.6).padding(.leading, LedgerStyle.margin)
                                }
                            }
                        }
                    }
                }
            }
            .background(LedgerStyle.background.ignoresSafeArea())
            .foregroundStyle(LedgerStyle.ink)
            .ledgerNavigationTitle("Import Folder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .tint(LedgerStyle.accent)
        .task {
            let dirFolder = folder
            let root = rootPath
            let dirs = importDirs
            do {
                files = try await Task.detached(priority: .userInitiated) {
                    try LedgerFiles.listImportDirFiles(folder: dirFolder, importDirs: dirs, rootPath: root)
                }.value
                loading = false
            } catch {
                errorMessage = error.localizedDescription
                loading = false
            }
        }
    }

    private func openItem(_ item: LedgerFiles.ImportDirItem) {
        copyingPath = item.relativePath
        errorMessage = nil
        let dirFolder = folder
        let rel = item.relativePath
        Task {
            do {
                let stagedURL = try await Task.detached(priority: .userInitiated) {
                    try LedgerFiles.copyCoordinatedImportFile(relativePath: rel, in: dirFolder)
                }.value
                let pending = PendingImportFile(
                    id: UUID(),
                    fileURL: stagedURL,
                    displayName: stagedURL.lastPathComponent,
                    stagingDirectory: stagedURL.deletingLastPathComponent()
                )
                dismiss()
                onSelectFile(pending)
            } catch {
                errorMessage = error.localizedDescription
                copyingPath = nil
            }
        }
    }
}
