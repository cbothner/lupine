import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import OSLog
#if os(iOS)
import UIKit
#endif

struct ContentView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case income = "Income", balance = "Balance", budget = "Budget", journal = "Journal"
        var id: Self { self }
        var title: String {
            switch self {
            case .income: "Income Statement"
            case .balance: "Balance Sheet"
            case .budget: "Budget"
            case .journal: "Journal"
            }
        }
        var icon: String {
            switch self {
            case .income: "chart.bar.xaxis"
            case .balance: "chart.line.uptrend.xyaxis"
            case .budget: "chart.pie"
            case .journal: "text.alignleft"
            }
        }
        var categories: [LedgerCategory] { self == .income ? [.income, .expenses] : [.assets, .liabilities, .equity] }
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var store: LedgerStore
    @State private var reports = ReportBuilder(label: "report", diagnostics: .shared) { $0.account == nil }
    @State private var journalBuilder = JournalBuilder(label: "journal", diagnostics: .shared)
    @State private var budgets = BudgetBuilder(label: "budget", diagnostics: .shared)
    @State private var tab: Tab
    @State private var today = LedgerDates.calendar.startOfDay(for: .now)
    @State private var pickingFile = false
    @State private var pickingFolder = false
    @State private var pickingImportFile = false
    @State private var pickingScreenshot = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showingImportDirSheet = false
    @State private var pendingImport: PendingImportFile?
    @State private var activeImportStagingDir: URL?
    @State private var acbSelection: (source: Int, roots: Set<String>?)?
    @State private var statementRange = LedgerRange.year
    @State private var statementCustom = LedgerPeriod(start: nil, end: LedgerDates.calendar.startOfDay(for: .now))
    @State private var statementMode = LedgerValueMode.cad
    @State private var statementGainBasis = LedgerGainBasis.lots
    @State private var statementChartCurrency: String?
    @State private var statementBalanceCurrencies: Set<String>?
    @State private var budgetMonth: LedgerYearMonth?
    @State private var budgetCurrency: String?
    @State private var pendingJournalJump: JournalJumpTarget?
    @State private var pushedTabs: (source: Int, tabs: Set<Tab>) = (0, [])
    @State private var priceUpdateTask: Task<Void, Never>?
    @State private var priceUpdateSourceID: Int?
    private let previewSample: Bool

    init(tab: Tab = .income, previewSample: Bool = false) {
        let store = LedgerStore()
        store.onDiagnosticEvent = { LedgerDiagnostics.shared.record($0) }
        _store = State(initialValue: store)
        _tab = State(initialValue: tab)
        self.previewSample = previewSample
    }

    private var acbKey: String? { store.storageKey.map { "lupine.acb-accounts:" + $0 } }
    private var legacyACBKey: String? {
        guard store.rootPath == LedgerFiles.defaultRootName else { return nil }
        return store.folder.map { "lupine.acb-accounts:" + $0.standardizedFileURL.path }
    }
    private static var ledgerContentTypes: [UTType] {
        var types: [UTType] = []
        if let beancount = UTType(filenameExtension: "beancount") { types.append(beancount) }
        if let bean = UTType(filenameExtension: "bean") { types.append(bean) }
        types.append(contentsOf: [.plainText, .data])
        return types
    }
    private var acbRoots: Set<String> {
        let selected = acbSelection?.source == store.sourceID ? acbSelection?.roots : nil
        return selected ?? store.document?.acb.accountRoots ?? []
    }

    private var showsOnboarding: Bool {
        guard store.document == nil else { return false }
        switch store.state {
        case .empty, .needsFolderAccess, .failed: return true
        case .starting, .opening, .ready, .stale: return false
        }
    }

    private var showBudgetTab: Bool {
        store.document?.budget.hasEnvelopeDirectives == true
    }

    private var visibleTabs: [Tab] {
        showBudgetTab ? Tab.allCases : Tab.allCases.filter { $0 != .budget }
    }

    private func isAtRoot(_ item: Tab) -> Bool {
        guard pushedTabs.source == store.sourceID else { return true }
        return !pushedTabs.tabs.contains(item)
    }

    private func setTabPushed(_ pushed: Bool, tab item: Tab, sourceID: Int) {
        guard sourceID == store.sourceID else { return }
        var tabs = pushedTabs.source == sourceID ? pushedTabs.tabs : []
        if pushed { tabs.insert(item) } else { tabs.remove(item) }
        pushedTabs = (sourceID, tabs)
    }

    private var statementPeriod: LedgerPeriod {
        resolvedPeriod(range: statementRange, custom: statementCustom, today: today, document: store.document)
    }

    private var statementRequest: ReportRequest? {
        guard store.document != nil, (tab == .income || tab == .balance), isAtRoot(tab) else { return nil }
        let basis: LedgerGainBasis = statementMode == .market ? statementGainBasis : .lots
        let period = statementPeriod
        return .init(
            scope: .init(
                source: store.sourceID,
                period: period,
                chartCadence: statementRange.chartCadence(for: period),
                mode: statementMode,
                basis: basis,
                acbRoots: basis == .acb ? acbRoots : []
            ),
            revision: store.revision
        )
    }

    private var journalRequest: JournalRequest? {
        guard store.document != nil, tab == .journal, isAtRoot(.journal) else { return nil }
        return .init(source: store.sourceID, revision: store.revision)
    }

    private var budgetRequest: BudgetRequest? {
        guard store.document != nil, tab == .budget, isAtRoot(.budget) else { return nil }
        return .init(source: store.sourceID, revision: store.revision, today: today, currency: budgetCurrency)
    }

    var body: some View {
        Group {
            if showsOnboarding {
                LedgerOnboardingView(
                    store: store,
                    openFile: { pickingFile = true },
                    openFolder: { pickingFolder = true },
                    exploreSample: { Task { await store.exploreSample() } },
                    cancel: { store.disconnect() }
                )
            } else {
                let boundSourceID = store.sourceID
                TabView(selection: $tab) {
                    ForEach(visibleTabs) { item in
                        LedgerTab(
                            tab: item,
                            isActive: tab == item,
                            store: store,
                            reports: reports,
                            journalBuilder: journalBuilder,
                            budgets: budgets,
                            today: today,
                            acbRoots: acbRoots,
                            range: $statementRange,
                            custom: $statementCustom,
                            mode: $statementMode,
                            gainBasis: $statementGainBasis,
                            chartCurrency: $statementChartCurrency,
                            balanceCurrencies: $statementBalanceCurrencies,
                            budgetMonth: $budgetMonth,
                            budgetCurrency: $budgetCurrency,
                            pendingJournalJump: $pendingJournalJump,
                            openFile: { pickingFile = true },
                            openFolder: { pickingFolder = true },
                            openImportFile: { pickingImportFile = true },
                            openImportScreenshot: { pickingScreenshot = true },
                            openImportDir: { showingImportDirSheet = true },
                            saveACBRoots: saveACBRoots,
                            onStatementPeriodChange: { nextRange, nextCustom in
                                let nextPeriod = resolvedPeriod(range: nextRange, custom: nextCustom, today: today, document: store.document)
                                pendingJournalJump = JournalJumpTarget(
                                    id: UUID(),
                                    date: nextPeriod.end,
                                    source: boundSourceID,
                                    match: .onOrBefore
                                )
                            },
                            onJumpToJournalDate: { date in
                                pendingJournalJump = JournalJumpTarget(
                                    id: UUID(),
                                    date: date,
                                    source: boundSourceID,
                                    match: .onOrBefore,
                                    popsToRoot: true
                                )
                                tab = .journal
                            },
                            onPathEmptyChange: { empty in
                                setTabPushed(!empty, tab: item, sourceID: boundSourceID)
                            }
                        )
                        .tabItem { Label(item.rawValue, systemImage: item.icon) }
                        .tag(item)
                    }
                }
                // A new source must never inherit a navigation route, modal, or scroll position.
                // A revision on the same source deliberately does not change this identity.
                .id(store.sourceID)
            }
        }
        .onChange(of: store.sourceID) { oldSource, nextSource in
            LedgerDiagnostics.shared.record("CV.onChange(sourceID) \(oldSource)->\(nextSource) rev=\(store.revision) doc=\(store.document != nil) state=\(store.state.diagnosticTag) snap=\(Self.reqTag(reports.snapshot?.request))")
            statementChartCurrency = nil
            statementBalanceCurrencies = nil
            budgetMonth = nil
            budgetCurrency = nil
            pendingJournalJump = nil
            if pushedTabs.source != nextSource { pushedTabs = (nextSource, []) }
            reports.prune { $0.scope.source == nextSource }
            journalBuilder.prune { $0.source == nextSource }
            budgets.prune { $0.source == nextSource }
            priceUpdateTask?.cancel()
            priceUpdateTask = nil
            priceUpdateSourceID = nil
        }
        .onChange(of: statementRequest, initial: true) { oldReq, next in
            let valid = next != nil && store.document != nil && next?.scope.source == store.sourceID && next?.revision == store.revision
            LedgerDiagnostics.shared.record("CV.onChange(stmtReq) old=\(Self.reqTag(oldReq)) next=\(Self.reqTag(next)) store=\(store.sourceID):\(store.revision) doc=\(store.document != nil) state=\(store.state.diagnosticTag) tab=\(tab.rawValue) pushed=\(pushedTabs.source):\(pushedTabs.tabs.map(\.rawValue)) valid=\(valid) snap=\(Self.reqTag(reports.snapshot?.request))")
            guard let next, let document = store.document,
                  next.scope.source == store.sourceID, next.revision == store.revision else {
                reports.setTarget(nil, build: nil)
                return
            }
            let scope = next.scope
            reports.setTarget(next) {
                LedgerReports.make(
                    document: document,
                    period: scope.period,
                    mode: scope.mode,
                    filter: next.account,
                    gainBasis: scope.basis,
                    acbRoots: scope.acbRoots,
                    chartCadence: scope.chartCadence,
                    includeChart: true,
                    includeJournal: false
                )
            }
        }
        .onChange(of: journalRequest, initial: true) { _, next in
            guard let next, let document = store.document,
                  next.source == store.sourceID, next.revision == store.revision else {
                journalBuilder.setTarget(nil, build: nil)
                return
            }
            journalBuilder.setTarget(next) {
                LedgerReports.journal(document: document)
            }
        }
        .onChange(of: budgetRequest, initial: true) { _, next in
            guard let next, let document = store.document,
                  next.source == store.sourceID, next.revision == store.revision else {
                budgets.setTarget(nil, build: nil)
                return
            }
            budgets.setTarget(next) {
                LedgerBudget.build(document: document, today: next.today, currencyOverride: next.currency)
            }
        }
        .onChange(of: budgets.snapshot?.request, initial: true) { _, _ in
            guard let snap = budgets.snapshot, snap.request.source == store.sourceID else { return }
            let report = snap.value
            if budgetMonth == nil || report.monthsByKey[budgetMonth!] == nil {
                budgetMonth = report.defaultMonth
            }
        }
        .background(LedgerStyle.background.ignoresSafeArea())
        .foregroundStyle(LedgerStyle.ink)
        .tint(LedgerStyle.accent)
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: Self.ledgerContentTypes) { result in
            switch result {
            case .success(let file):
                LedgerDiagnostics.shared.record("CV.fileImporter success busy=\(store.isBusy) src=\(store.sourceID)")
                Task { await store.connectFile(file) }
            case .failure(let error):
                LedgerDiagnostics.shared.record("CV.fileImporter failure")
                store.errorMessage = error.localizedDescription
            }
        }
        #if os(iOS)
        .background {
            FolderAccessPicker(
                isPresented: $pickingFolder,
                initialDirectory: store.pendingFolderHint
            ) { folder in
                LedgerDiagnostics.shared.record("CV.folderPicker picked busy=\(store.isBusy) src=\(store.sourceID)")
                Task { await store.grantFolder(folder) }
            }
            .frame(width: 0, height: 0)
        }
        #else
        .background {
            Color.clear
                .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                    switch result {
                    case .success(let folder): Task { await store.grantFolder(folder) }
                    case .failure(let error): store.errorMessage = error.localizedDescription
                    }
                }
        }
        #endif
        .background {
            Color.clear
                .fileImporter(
                    isPresented: $pickingImportFile,
                    allowedContentTypes: [.pdf, .commaSeparatedText, .tabSeparatedText, .plainText, .image, .data]
                ) { result in
                    switch result {
                    case .success(let url): handleIncomingFileURL(url)
                    case .failure(let error): store.errorMessage = error.localizedDescription
                    }
                }
        }
        .photosPicker(
            isPresented: $pickingScreenshot,
            selection: $selectedPhotoItem,
            matching: .images
        )
        .onChange(of: selectedPhotoItem) { _, item in
            guard let item else { return }
            selectedPhotoItem = nil
            handleIncomingPhotoItem(item)
        }
        .sheet(item: $pendingImport, onDismiss: {
            if let dir = activeImportStagingDir, pendingImport == nil {
                try? FileManager.default.removeItem(at: dir)
                activeImportStagingDir = nil
            }
        }) { item in
            ImportReviewView(
                file: item,
                store: store,
                openFile: { pickingFile = true },
                openFolder: { pickingFolder = true },
                onClose: {
                    let closing = pendingImport
                    pendingImport = nil
                    closing?.cleanup()
                    activeImportStagingDir = nil
                }
            )
            .environment(\.ledgerFormat, store.document?.presentation.format ?? .standard)
        }
        .sheet(isPresented: $showingImportDirSheet) {
            if let folder = store.folder, let dirs = store.document?.importSettings.importDirs, !dirs.isEmpty {
                ImportDirPickerSheet(folder: folder, rootPath: store.rootPath ?? LedgerFiles.defaultRootName, importDirs: dirs) { picked in
                    presentImport(picked)
                }
            }
        }
        .onOpenURL { url in
            handleIncomingURL(url)
        }
        .alert("Lupine", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .task {
            if previewSample { await store.exploreSample() }
            else { await store.restore() }
            consumeSharedInboxIfNeeded()
        }
        .onChange(of: tab) { oldTab, nextTab in
            LedgerDiagnostics.shared.record("CV.onChange(tab) \(oldTab.rawValue)->\(nextTab.rawValue) src=\(store.sourceID):\(store.revision) snap=\(Self.reqTag(reports.snapshot?.request)) stmtReq=\(Self.reqTag(statementRequest))")
        }
        .onChange(of: showBudgetTab) { _, shown in
            if !shown && tab == .budget { tab = .income }
        }
        .onChange(of: store.revision) { oldRev, newRev in
            LedgerDiagnostics.shared.record("CV.onChange(rev) \(oldRev)->\(newRev) src=\(store.sourceID) doc=\(store.document != nil) state=\(store.state.diagnosticTag) budget=\(showBudgetTab)")
            if store.document != nil && !showBudgetTab && tab == .budget { tab = .income }
            if store.document != nil, acbSelection?.source != store.sourceID {
                let saved = acbKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) }
                    ?? legacyACBKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) }
                acbSelection = (store.sourceID, saved.map(Set.init))
            }
            schedulePriceUpdateIfNeeded()
        }
        .onChange(of: store.storageKey) { _, _ in
            schedulePriceUpdateIfNeeded()
        }
        .onChange(of: store.state) { _, state in
            if state == .ready { schedulePriceUpdateIfNeeded() }
        }
        .onChange(of: scenePhase) { oldPhase, phase in
            LedgerDiagnostics.shared.record("CV.onChange(scenePhase) \(oldPhase)->\(phase) src=\(store.sourceID):\(store.revision)")
            if phase == .active {
                today = LedgerDates.calendar.startOfDay(for: .now)
                consumeSharedInboxIfNeeded()
                Task {
                    await store.refresh()
                    schedulePriceUpdateIfNeeded()
                }
            }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        if let inboxID = LedgerImportInbox.inboxID(from: url) {
            if let item = LedgerImportInbox.consumePendingInboxItem(id: inboxID) {
                presentImport(item)
            } else {
                consumeSharedInboxIfNeeded()
            }
            return
        }
        if url.isFileURL {
            handleIncomingFileURL(url)
        }
    }

    private func handleIncomingFileURL(_ url: URL) {
        Task {
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try LedgerImportInbox.stageExternalFile(at: url)
                }.value
                presentImport(staged)
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func handleIncomingPhotoItem(_ item: PhotosPickerItem) {
        Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    store.errorMessage = "Could not load the selected screenshot."
                    return
                }
                let ext = item.supportedContentTypes.first(where: { $0.conforms(to: .image) })?.preferredFilenameExtension ?? "png"
                let staged = try LedgerImportInbox.stageBytes(data, filename: "screenshot.\(ext)")
                presentImport(staged)
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func consumeSharedInboxIfNeeded() {
        guard pendingImport == nil else { return }
        if let item = LedgerImportInbox.consumePendingInboxItem() {
            presentImport(item)
        }
    }

    private func presentImport(_ item: PendingImportFile) {
        if let previous = pendingImport {
            previous.cleanup()
        }
        if let dir = activeImportStagingDir, dir != item.stagingDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
        activeImportStagingDir = item.stagingDirectory
        pendingImport = item
    }

    private func schedulePriceUpdateIfNeeded() {
        guard !previewSample, !store.isSample,
              let storageKey = store.storageKey,
              let document = store.document,
              store.state == .ready else { return }
        if priceUpdateTask != nil, priceUpdateSourceID == store.sourceID { return }
        let updateDay = today
        guard LedgerPriceUpdater.shouldRun(for: storageKey, today: updateDay) else { return }
        let sourceID = store.sourceID
        priceUpdateTask?.cancel()
        priceUpdateSourceID = sourceID
        priceUpdateTask = Task {
            defer {
                if priceUpdateSourceID == sourceID {
                    priceUpdateTask = nil
                    priceUpdateSourceID = nil
                }
            }
            let result = await Task.detached(priority: .utility) {
                await LedgerPriceUpdater.fetchUpdates(document: document, today: updateDay)
            }.value
            guard !Task.isCancelled, store.sourceID == sourceID else { return }
            var wrote = true
            if !result.lines.isEmpty {
                wrote = await store.applySilentPriceUpdate(path: result.targetFile, lines: result.lines, expectedSourceID: sourceID)
            }
            if wrote && !result.hadTransientFailure {
                LedgerPriceUpdater.markRan(for: storageKey, today: updateDay)
                LedgerPriceUpdater.logger.notice("Marked daily price update complete for \(LedgerDates.iso(updateDay), privacy: .public)")
            } else {
                LedgerPriceUpdater.logger.warning("Not marking daily price update complete (wrote=\(wrote), transientFailure=\(result.hadTransientFailure)); will retry on next open")
            }
        }
    }

    private func saveACBRoots(_ roots: Set<String>) {
        acbSelection = (store.sourceID, roots)
        if let acbKey { UserDefaults.standard.set(roots.sorted(), forKey: acbKey) }
    }

    private static func reqTag(_ req: ReportRequest?) -> String {
        guard let req else { return "nil" }
        return "\(req.scope.source):\(req.revision):\(req.scope.mode.rawValue):\(req.scope.basis.rawValue)"
    }
}

private struct ReportScope: Hashable, Sendable {
    var source: Int
    var period: LedgerPeriod
    var chartCadence: LedgerChartCadence
    var mode: LedgerValueMode
    var basis: LedgerGainBasis
    var acbRoots: Set<String>

    var modeLabel: String { mode == .market ? "Market · \(basis.rawValue)" : mode.label }
}

private struct ReportRequest: Hashable, Sendable {
    var scope: ReportScope
    var revision: Int
    var account: String? = nil
}

private struct AccountRoute: Hashable {
    var path: String
    var scope: ReportScope
    var range: LedgerRange
    var custom: LedgerPeriod
    var balance: Bool
    var focusTransactionID: String? = nil
    var focusDate: Date? = nil
}

private typealias ReportBuilder = LedgerAsyncBuilder<ReportRequest, LedgerReport>
private typealias ReportSnapshot = ReportBuilder.Snapshot

private struct JournalRequest: Hashable, Sendable {
    var source: Int
    var revision: Int
}

private typealias JournalBuilder = LedgerAsyncBuilder<JournalRequest, [LedgerJournalDay]>
private typealias JournalSnapshot = JournalBuilder.Snapshot

private struct BudgetRequest: Hashable, Sendable {
    var source: Int
    var revision: Int
    var today: Date
    var currency: String?
}

private typealias BudgetBuilder = LedgerAsyncBuilder<BudgetRequest, LedgerBudgetReport>
private typealias BudgetSnapshot = BudgetBuilder.Snapshot

private struct JournalJumpTarget: Equatable {
    enum Match: Equatable {
        case nearest
        case onOrBefore
    }

    var id: UUID
    var date: Date
    var source: Int
    var match: Match
    var popsToRoot = false
}

private struct JournalJumpTaskKey: Equatable {
    var jump: JournalJumpTarget?
    var ready: Bool
}

private func resolvedPeriod(range: LedgerRange, custom: LedgerPeriod, today: Date, document: LedgerDocument?) -> LedgerPeriod {
    let end = range == .all
        ? max(today, max(document?.transactions.last?.date ?? today, document?.balanceAssertions.last?.date ?? today))
        : today
    return range.period(today: end, custom: custom)
}

private struct LedgerTab: View {
    let tab: ContentView.Tab
    let isActive: Bool
    let store: LedgerStore
    let reports: ReportBuilder
    let journalBuilder: JournalBuilder
    let budgets: BudgetBuilder
    let today: Date
    let acbRoots: Set<String>
    @Binding var range: LedgerRange
    @Binding var custom: LedgerPeriod
    @Binding var mode: LedgerValueMode
    @Binding var gainBasis: LedgerGainBasis
    @Binding var chartCurrency: String?
    @Binding var balanceCurrencies: Set<String>?
    @Binding var budgetMonth: LedgerYearMonth?
    @Binding var budgetCurrency: String?
    @Binding var pendingJournalJump: JournalJumpTarget?
    let openFile: () -> Void
    let openFolder: () -> Void
    let openImportFile: () -> Void
    let openImportScreenshot: () -> Void
    let openImportDir: () -> Void
    let saveACBRoots: (Set<String>) -> Void
    let onStatementPeriodChange: (LedgerRange, LedgerPeriod) -> Void
    let onJumpToJournalDate: (Date) -> Void
    let onPathEmptyChange: (Bool) -> Void

    private enum Sheet: Identifiable {
        case add(account: String?, source: Int), addBalance(account: String?, source: Int), dates, notices, acbAccounts
        case jumpToDate(source: Int)
        case duplicate(LedgerTransaction, source: Int)
        case transaction(LedgerTransaction, format: LedgerFormat, source: Int)
        case budgetEdit(LedgerBudgetEnvelope, LedgerBudgetMonth, LedgerBudgetReport, source: Int)

        var id: String {
            switch self {
            case .add: "add"
            case .addBalance: "add-balance"
            case .duplicate(let tx, _): "duplicate:\(tx.id)"
            case .dates: "dates"
            case .jumpToDate: "jump-to-date"
            case .notices: "notices"
            case .acbAccounts: "acb-accounts"
            case .transaction(let tx, _, _): tx.id
            case .budgetEdit(let env, let month, _, _): "budget:\(month.month.iso):\(env.account)"
            }
        }
    }

    @State private var path: [AccountRoute] = []
    @State private var disclosure: [String: Bool] = [:]
    @State private var sheet: Sheet?
    @State private var journalAnchor: Date?
    @State private var queuedJournalJump: JournalJumpTarget?
    @State private var highlightedJournalDate: Date?

    private var period: LedgerPeriod {
        resolvedPeriod(range: range, custom: custom, today: today, document: store.document)
    }

    private var request: ReportRequest {
        let basis: LedgerGainBasis = mode == .market ? gainBasis : .lots
        let period = period
        return .init(scope: .init(source: store.sourceID, period: period, chartCadence: range.chartCadence(for: period),
                                  mode: mode, basis: basis, acbRoots: basis == .acb ? acbRoots : []), revision: store.revision)
    }

    private var journalRequest: JournalRequest {
        .init(source: store.sourceID, revision: store.revision)
    }

    private var budgetRequest: BudgetRequest {
        .init(source: store.sourceID, revision: store.revision, today: today, currency: budgetCurrency)
    }

    private var presented: ReportSnapshot? {
        guard let snapshot = reports.snapshot, snapshot.request.scope.source == store.sourceID else { return nil }
        return snapshot
    }

    private var presentedJournal: JournalSnapshot? {
        guard let snapshot = journalBuilder.snapshot, snapshot.request.source == store.sourceID else { return nil }
        return snapshot
    }

    private var presentedBudget: BudgetSnapshot? {
        guard let snapshot = budgets.snapshot, snapshot.request.source == store.sourceID else { return nil }
        return snapshot
    }

    var body: some View {
        NavigationStack(path: $path) {
            surface
                .ledgerNavigationTitle(tab.title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { sourceMenu }
                    if tab == .budget, let budgetReport = presentedBudget?.value, budgetReport.isConfigured, !budgetReport.months.isEmpty {
                        ToolbarItem(placement: .principal) {
                            BudgetMonthNavControl(
                                months: budgetReport.months,
                                currentMonth: budgetReport.currentMonth,
                                selected: $budgetMonth
                            )
                        }
                    }
                    if let document = store.document, !document.notices.isEmpty {
                        ToolbarItem {
                            Button { sheet = .notices } label: {
                                Label("Ledger notices: \(document.notices.count)", systemImage: "exclamationmark.triangle")
                                    .labelStyle(.iconOnly)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                        }
                    }
                    if tab == .journal, let days = presentedJournal?.value, !days.isEmpty {
                        ToolbarItem {
                            Button { sheet = .jumpToDate(source: store.sourceID) } label: {
                                Label("Jump to date", systemImage: "calendar")
                                    .labelStyle(.iconOnly)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityHint("Opens a calendar to scroll to a date in the journal.")
                        }
                    }
                    ToolbarItem(placement: .primaryAction) { addButton(nil, source: store.sourceID) }
                }
                .navigationDestination(for: AccountRoute.self) { route in
                    if route.scope.source == store.sourceID {
                        AccountPage(
                            route: route,
                            store: store,
                            reports: reports,
                            today: today,
                            isActive: isActive,
                            acbRoots: acbRoots,
                            saveACBRoots: saveACBRoots,
                            open: { tx, format in
                                openTransaction(tx, format: format, source: route.scope.source)
                            },
                            jumpToAccount: { targetAccount, tx, currentScope, currentRange, currentCustom in
                                jump(to: targetAccount, transaction: tx, fromScope: currentScope,
                                     range: currentRange, custom: currentCustom)
                            },
                            duplicate: { tx in
                                duplicateTransaction(tx, source: route.scope.source)
                            },
                            openFolder: openFolder
                        )
                        .toolbar { ToolbarItem(placement: .primaryAction) { addButton(route.path, source: route.scope.source) } }
                    }
                }
        }
        .sheet(item: $sheet, onDismiss: {
            if let jump = queuedJournalJump {
                queuedJournalJump = nil
                guard jump.source == store.sourceID else { return }
                pendingJournalJump = jump
            }
        }, content: sheetView)
        .onChange(of: path.isEmpty) { _, isEmpty in
            LedgerDiagnostics.shared.record("TAB[\(tab.rawValue)] onChange(path.isEmpty)=\(isEmpty) src=\(store.sourceID)")
            onPathEmptyChange(isEmpty)
        }
        .onChange(of: presentedJournal?.request, initial: true) { _, _ in
            if tab == .journal, let days = presentedJournal?.value {
                restoreAnchor(&journalAnchor, days: days)
            }
        }
        .onChange(of: pendingJournalJump, initial: true) { _, next in
            if tab == .journal, let next, next.source == store.sourceID, next.popsToRoot, !path.isEmpty {
                path = []
            }
        }
    }

    private var surface: some View {
        let presented = presented
        let presentedJournal = presentedJournal
        let presentedBudget = presentedBudget
        let hasReport = tab == .budget ? presentedBudget != nil : tab == .journal ? presentedJournal != nil : presented != nil
        let preparing = tab == .budget ? presentedBudget?.request != budgetRequest : tab == .journal ? presentedJournal?.request != journalRequest : presented?.request != request
        let format = tab == .budget
            ? (presentedBudget?.value.format ?? store.document?.presentation.format ?? .standard)
            : tab == .journal
            ? (store.document?.presentation.format ?? .standard)
            : (presented?.value.format ?? .standard)

        let preparingLabel: String = switch tab {
        case .income, .balance: "Preparing report…"
        case .budget: "Preparing budget…"
        case .journal: "Preparing journal…"
        }

        return LedgerPage(store: store, hasReport: hasReport, preparing: preparing, preparingLabel: preparingLabel,
                          refreshable: tab != .budget, opaqueNavBar: tab != .budget, openFolder: openFolder,
                          isActiveTab: isActive,
                          onSlowLoad: { elapsedMs in
                              let liveSnap = reports.snapshot.map { "\($0.request.scope.source):\($0.request.revision)" } ?? "nil"
                              let livePres = self.presented.map { "\($0.request.scope.source):\($0.request.revision)" } ?? "nil"
                              let snapMatchesReq = reports.snapshot?.request == self.request
                              let detail = "tab=\(tab.rawValue) isActive=\(isActive) src=\(store.sourceID):\(store.revision) state=\(store.state.diagnosticTag) doc=\(store.document != nil) busy=\(store.isBusy) hasReport=\(hasReport) preparing=\(preparing) livePres=\(livePres) liveSnap=\(liveSnap) snapMatchesReq=\(snapMatchesReq) pathEmpty=\(path.isEmpty) mode=\(mode.rawValue) range=\(range.rawValue) rc=(\(reports.diagnosticSummary))"
                              LedgerDiagnostics.shared.persistSnapshot(reason: "STALL_\(elapsedMs)MS[\(tab.rawValue)]", detail: detail)
                          }) {
            if tab == .budget {
                if let presentedBudget, let document = store.document {
                    BudgetSurface(
                        report: presentedBudget.value,
                        document: document,
                        selectedMonth: $budgetMonth,
                        selectedCurrency: $budgetCurrency,
                        refresh: { await store.refresh() },
                        onEdit: { env, month in
                            guard presentedBudget.request.source == store.sourceID else { return }
                            sheet = .budgetEdit(env, month, presentedBudget.value, source: presentedBudget.request.source)
                        }
                    )
                } else {
                    ScrollView {
                        openingPanel
                            .ledgerReadableColumn()
                    }
                    .refreshable { await store.refresh() }
                }
            } else if tab == .journal {
                let jumpReady = isActive && path.isEmpty && presentedJournal?.request == journalRequest
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if let presentedJournal, let document = store.document {
                                LedgerRegister(
                                    days: presentedJournal.value,
                                    today: today,
                                    preferredCurrency: document.operatingCurrencies.first ?? "CAD",
                                    bounded: false,
                                    canWrite: store.canWrite,
                                    highlightedDate: highlightedJournalDate,
                                    open: {
                                        openTransaction($0, format: document.presentation.format, source: presentedJournal.request.source)
                                    },
                                    jumpToAccount: { targetAccount, tx in
                                        jumpFromJournal(to: targetAccount, transaction: tx, source: presentedJournal.request.source)
                                    },
                                    duplicate: { tx in
                                        duplicateTransaction(tx, source: presentedJournal.request.source)
                                    }
                                )
                            } else { openingPanel }
                        }
                        .scrollTargetLayout()
                        .ledgerReadableColumn()
                    }
                    .scrollPosition(id: $journalAnchor, anchor: .top)
                    .task(id: JournalJumpTaskKey(jump: jumpReady ? pendingJournalJump : nil, ready: jumpReady)) {
                        guard jumpReady, let jump = pendingJournalJump else { return }
                        if jump.source == store.sourceID, let days = presentedJournal?.value {
                            let dates = days.map(\.date)
                            let target: Date? = switch jump.match {
                            case .nearest: LedgerJournalAnchor.target(for: jump.date, in: dates)
                            case .onOrBefore: LedgerJournalAnchor.targetOnOrBefore(for: jump.date, in: dates)
                            }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            if let target {
                                proxy.scrollTo(target, anchor: .top)
                                await Task.yield()
                                guard !Task.isCancelled else { return }
                                proxy.scrollTo(target, anchor: .top)
                                highlightedJournalDate = target
                            }
                        }
                        if pendingJournalJump?.id == jump.id {
                            pendingJournalJump = nil
                        }
                    }
                    .task(id: highlightedJournalDate) {
                        guard let current = highlightedJournalDate else { return }
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.5)) {
                            if highlightedJournalDate == current {
                                highlightedJournalDate = nil
                            }
                        }
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        controlBar
                        if let presented { statement(presented.value, scope: presented.request.scope) }
                        else { openingPanel }
                    }
                    .ledgerReadableColumn()
                }
            }
        }
        .environment(\.ledgerFormat, format)
    }

    @ViewBuilder private var controlBar: some View {
        if let document = store.document {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    LedgerPeriodMenu(
                        range: $range,
                        custom: $custom,
                        currentPeriod: period,
                        firstTransactionDate: document.transactions.first?.date,
                        today: today,
                        openCustom: { sheet = .dates },
                        onSelect: onStatementPeriodChange
                    )
                    valuation
                    Spacer(minLength: 4)
                    Text(verbatim: store.isSample ? "sample" : document.root)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(LedgerStyle.faint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 6)
                LedgerRule()
            }
        }
    }

    private var loadingLayout: LedgerLoadingLayout {
        switch tab {
        case .income: .income(includeControlBar: store.document == nil)
        case .balance: .balance(includeControlBar: store.document == nil)
        case .budget: .budget
        case .journal: .journal
        }
    }

    @ViewBuilder private var openingPanel: some View {
        switch store.state {
        case .starting, .opening, .ready, .stale, .empty, .needsFolderAccess, .failed:
            LedgerDelayedSkeleton(layout: loadingLayout)
        }
    }

    private var sourceMenu: some View {
        Menu {
            Button(action: openFile) { Label("Open Ledger…", systemImage: "doc.text") }
            if store.hasSource {
                Divider()
                Button(action: openImportFile) { Label("Import Statement…", systemImage: "square.and.arrow.down") }
                Button(action: openImportScreenshot) { Label("Import Screenshot…", systemImage: "photo.on.rectangle") }
                if let dirs = store.document?.importSettings.importDirs, !dirs.isEmpty {
                    let label = dirs.count == 1 ? "Import from \(dirs[0])…" : "Import from Folder…"
                    Button {
                        if store.folder == nil { openFolder() } else { openImportDir() }
                    } label: { Label(label, systemImage: "doc.text.magnifyingglass") }
                }
                Divider()
                Button { Task { await store.refresh() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                Button { store.disconnect() } label: { Label("Close Ledger", systemImage: "xmark") }
            }
            if let document = store.document, !document.notices.isEmpty {
                Button { sheet = .notices } label: { Label("Ledger Notices", systemImage: "exclamationmark.triangle") }
            }
        } label: {
            Label("Ledger Files", systemImage: "doc.text")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Ledger files and settings")
        .disabled(store.isBusy)
    }

    private var valuation: some View {
        LedgerModeMenu(
            mode: $mode,
            gainBasis: $gainBasis,
            bookingMethod: store.document?.booking.method,
            acbRoots: acbRoots,
            openACBAccounts: { sheet = .acbAccounts },
            onSelectMode: { chartCurrency = nil; balanceCurrencies = nil }
        )
    }

    @ViewBuilder private func statement(_ report: LedgerReport, scope: ReportScope) -> some View {
        StatementSummary(report: report, balance: tab == .balance, period: scope.period, mode: scope.mode,
                         today: today,
                         selectedCurrency: $chartCurrency, selectedBalanceCurrencies: $balanceCurrencies,
                         onSelectMonth: { date in
                             guard scope.source == store.sourceID else { return }
                             selectStatementMonth(date)
                         },
                         onJumpToDate: { date in
                             guard scope.source == store.sourceID else { return }
                             onJumpToJournalDate(date)
                         })
        ForEach(tab.categories, id: \.self) { category in
            if let root = report.sections[category] {
                AccountTable(root: root, sign: category.displaySign, preferred: report.preferredCurrency,
                             defaults: report.defaultCollapsed, overrides: $disclosure) { account in
                    path.append(.init(path: account, scope: scope, range: range, custom: custom, balance: tab == .balance))
                }
            }
        }
    }

    private func selectStatementMonth(_ date: Date) {
        guard let monthPeriod = LedgerPeriod.calendarMonth(containing: date) else { return }
        let cal = LedgerDates.calendar
        let nextRange: LedgerRange
        let nextCustom: LedgerPeriod
        if cal.isDate(date, equalTo: today, toGranularity: .month) {
            nextRange = .month
            nextCustom = custom
        } else if let previousMonth = cal.date(byAdding: .month, value: -1, to: today),
                  cal.isDate(date, equalTo: previousMonth, toGranularity: .month) {
            nextRange = .lastMonth
            nextCustom = custom
        } else {
            nextRange = .custom
            nextCustom = monthPeriod
        }
        let changed = range != nextRange || custom != nextCustom
        range = nextRange
        custom = nextCustom
        if changed {
            onStatementPeriodChange(nextRange, nextCustom)
        }
    }

    private func openTransaction(_ transaction: LedgerTransaction, format: LedgerFormat, source: Int) {
        guard source == store.sourceID else { return }
        sheet = .transaction(transaction, format: format, source: source)
    }

    private func duplicateTransaction(_ transaction: LedgerTransaction, source: Int) {
        guard source == store.sourceID, store.canWrite else { return }
        sheet = .duplicate(transaction, source: source)
    }

    private func isBalanceAccount(_ account: String) -> Bool {
        switch store.document?.category(of: account) {
        case .assets, .liabilities, .equity: true
        case .income, .expenses: false
        case nil: tab == .balance
        }
    }

    private func jumpFromJournal(to account: String, transaction: LedgerTransaction, source: Int) {
        guard source == store.sourceID else { return }
        let allPeriod = resolvedPeriod(range: .all, custom: custom, today: today, document: store.document)
        let basis: LedgerGainBasis = mode == .market ? gainBasis : .lots
        let scope = ReportScope(
            source: source,
            period: allPeriod,
            chartCadence: LedgerRange.all.chartCadence(for: allPeriod),
            mode: mode,
            basis: basis,
            acbRoots: basis == .acb ? acbRoots : []
        )
        path.append(.init(
            path: account,
            scope: scope,
            range: .all,
            custom: custom,
            balance: isBalanceAccount(account),
            focusTransactionID: transaction.id,
            focusDate: transaction.date
        ))
    }

    private func jump(to account: String, transaction: LedgerTransaction, fromScope scope: ReportScope,
                      range currentRange: LedgerRange, custom currentCustom: LedgerPeriod) {
        guard scope.source == store.sourceID else { return }
        let targetBalance = isBalanceAccount(account)
        let nextRange: LedgerRange
        var nextScope = scope
        if targetBalance {
            nextRange = currentRange
            if transaction.date > nextScope.period.end {
                let end = max(today, max(store.document?.transactions.last?.date ?? today, transaction.date))
                nextScope.period = LedgerPeriod(start: nextScope.period.start, end: end)
            }
        } else {
            let candidatePeriod = resolvedPeriod(range: currentRange, custom: currentCustom, today: today, document: store.document)
            if candidatePeriod.includes(transaction.date) {
                nextRange = currentRange
            } else {
                nextRange = .all
                let allPeriod = resolvedPeriod(range: .all, custom: currentCustom, today: today, document: store.document)
                nextScope.period = allPeriod
                nextScope.chartCadence = LedgerRange.all.chartCadence(for: allPeriod)
            }
        }
        path.append(.init(
            path: account,
            scope: nextScope,
            range: nextRange,
            custom: currentCustom,
            balance: targetBalance,
            focusTransactionID: transaction.id,
            focusDate: transaction.date
        ))
    }

    private func addButton(_ account: String?, source: Int) -> some View {
        Menu {
            Button {
                guard source == store.sourceID else { return }
                sheet = .add(account: account, source: source)
            } label: {
                Label("New Transaction", systemImage: "arrow.left.arrow.right")
            }
            Button {
                guard source == store.sourceID else { return }
                sheet = .addBalance(account: account, source: source)
            } label: {
                Label("Balance Assertion", systemImage: "checkmark.seal")
            }
        } label: {
            Label("Add", systemImage: "plus")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } primaryAction: {
            guard source == store.sourceID else { return }
            sheet = .add(account: account, source: source)
        }
        .accessibilityLabel("Add transaction")
        .accessibilityHint("Tap to add a transaction, or press and hold for more options.")
        .disabled(!store.canWrite)
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .add(let account, let source):
            if source == store.sourceID, let document = store.document {
                TransactionForm(document: document, sample: store.isSample, account: account) {
                    try await save($0, sourceID: source)
                }
                .environment(\.ledgerFormat, document.presentation.format)
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        case .addBalance(let account, let source):
            if source == store.sourceID, let document = store.document {
                BalanceAssertionForm(document: document, sample: store.isSample, account: account, today: today) {
                    try await save($0, sourceID: source)
                }
                .environment(\.ledgerFormat, document.presentation.format)
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        case .duplicate(let tx, let source):
            if source == store.sourceID, let document = store.document {
                TransactionForm(document: document, sample: store.isSample, duplicating: tx, today: today) {
                    try await save($0, sourceID: source)
                }
                .environment(\.ledgerFormat, document.presentation.format)
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        case .transaction(let tx, let format, let source):
            if source == store.sourceID, let document = store.document {
                TransactionSheet(transaction: tx, document: document, sample: store.isSample, canWrite: store.canWrite) {
                    try await save($0, sourceID: source)
                }
                .environment(\.ledgerFormat, format)
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        case .dates:
            DateRangeSheet(initial: custom) { value in
                let changed = range != .custom || custom != value
                custom = value
                range = .custom
                if changed {
                    onStatementPeriodChange(.custom, value)
                }
            }
        case .jumpToDate(let source):
            if source == store.sourceID, let days = presentedJournal?.value, !days.isEmpty {
                JournalJumpDateSheet(days: days, initialDate: journalAnchor, today: today) { picked in
                    queuedJournalJump = JournalJumpTarget(id: UUID(), date: picked, source: source, match: .nearest)
                }
            }
        case .notices:
            LedgerNoticesView(notices: store.document?.notices ?? [])
        case .acbAccounts:
            if let document = store.document {
                ACBAccountsSheet(document: document, initial: acbRoots.isEmpty ? LedgerACB.suggestedAccounts(in: document) : acbRoots) { selected in
                    saveACBRoots(selected)
                    gainBasis = .acb
                }
            }
        case .budgetEdit(let env, let month, let report, let source):
            if source == store.sourceID, let document = store.document {
                BudgetAllocationSheet(
                    envelope: env,
                    month: month,
                    report: report,
                    document: document,
                    today: today,
                    isSample: store.isSample,
                    canWrite: store.canWrite
                ) {
                    try await save($0, sourceID: source)
                }
                .environment(\.ledgerFormat, report.format)
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        }
    }

    @ViewBuilder private var writeStatus: some View {
        switch store.state {
        case .stale:
            LedgerStatusPanel(
                title: "Changes are unavailable",
                detail: "Reload the ledger successfully to save. Your draft is kept open.",
                store: store,
                retry: true
            )
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 6)
        case .needsFolderAccess(let request):
            LedgerStatusPanel(
                title: "Allow access to “\(request.folderName)”",
                detail: "Select “\(request.folderName)” so Lupine can read included files and save changes.",
                store: store,
                actionTitle: "Select Folder…",
                action: openFolder
            )
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 6)
        default:
            EmptyView()
        }
    }

    private func save(_ change: LedgerFiles.Change, sourceID: Int) async throws {
        guard sourceID == store.sourceID, store.canWrite else {
            throw LedgerFileError("The ledger is unavailable for changes. Retry loading it, then save your draft again.")
        }
        try await store.save(change)
    }
}

private struct LedgerPeriodMenu: View {
    @Binding var range: LedgerRange
    @Binding var custom: LedgerPeriod
    var currentPeriod: LedgerPeriod
    var firstTransactionDate: Date?
    var today: Date
    var openCustom: () -> Void
    var onSelect: ((LedgerRange, LedgerPeriod) -> Void)? = nil

    var body: some View {
        let years = LedgerPeriod.previousYears(firstDate: firstTransactionDate, today: today)
        let selectedYear = range == .custom
            ? custom.exactCalendarYear.flatMap { years.contains($0) ? $0 : nil }
            : nil
        let selectedMonth = range == .custom && selectedYear == nil ? custom.exactCalendarMonth : nil
        let chipTitle = selectedYear.map(String.init)
            ?? selectedMonth.map { $0.formatted(.dateTime.month(.abbreviated).year()) }
            ?? range.rawValue

        Menu {
            ForEach(LedgerRange.allCases) { value in
                if value == .all, !years.isEmpty {
                    Menu("Previous years") {
                        ForEach(years, id: \.self) { year in
                            Button {
                                if let yearPeriod = LedgerPeriod.calendarYear(year) {
                                    let changed = range != .custom || custom != yearPeriod
                                    custom = yearPeriod
                                    range = .custom
                                    if changed { onSelect?(.custom, yearPeriod) }
                                }
                            } label: {
                                if selectedYear == year {
                                    Label { Text(verbatim: "\(year)") } icon: { Image(systemName: "checkmark") }
                                } else {
                                    Text(verbatim: "\(year)")
                                }
                            }
                        }
                    }
                }
                Button {
                    if value == .custom {
                        if range != .custom {
                            custom = .init(start: currentPeriod.start ?? firstTransactionDate, end: currentPeriod.end)
                        }
                        openCustom()
                    } else {
                        let changed = range != value
                        range = value
                        if changed { onSelect?(value, custom) }
                    }
                } label: {
                    if range == value && (value != .custom || (selectedYear == nil && selectedMonth == nil)) {
                        Label(value.rawValue, systemImage: "checkmark")
                    } else {
                        Text(value.rawValue)
                    }
                }
            }
        } label: {
            LedgerFilterChip(title: chipTitle, symbol: "calendar")
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Period: \(chipTitle)")
    }
}

private struct LedgerModeMenu: View {
    @Binding var mode: LedgerValueMode
    @Binding var gainBasis: LedgerGainBasis
    var bookingMethod: String?
    var acbRoots: Set<String>
    var openACBAccounts: () -> Void
    var onSelectMode: (() -> Void)? = nil

    var body: some View {
        let label = mode == .market ? "Market · \(gainBasis.rawValue)" : mode.label
        Menu {
            ForEach(LedgerValueMode.allCases) { option in
                Button {
                    mode = option
                    onSelectMode?()
                } label: {
                    if mode == option { Label(option.rawValue, systemImage: "checkmark") } else { Text(option.rawValue) }
                }
            }
            if mode == .market {
                Section("Gain basis") {
                    let lots = bookingMethod.map { "Lots (\($0))" } ?? "Lots"
                    Button { gainBasis = .lots } label: {
                        if gainBasis == .lots { Label(lots, systemImage: "checkmark") } else { Text(lots) }
                    }
                    Button {
                        if acbRoots.isEmpty { openACBAccounts() } else { gainBasis = .acb }
                    } label: {
                        if gainBasis == .acb { Label("Canadian ACB", systemImage: "checkmark") } else { Text("Canadian ACB") }
                    }
                    Button(action: openACBAccounts) { Label("ACB Accounts…", systemImage: "list.bullet") }
                }
            }
        } label: {
            LedgerFilterChip(title: mode == .market && gainBasis == .acb ? "Market · ACB" : mode.rawValue, symbol: "scale.3d")
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Display: \(label)")
    }
}

private struct LedgerFilterChip: View {
    var title: String
    var symbol: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.caption2).foregroundStyle(LedgerStyle.muted)
            Text(title).font(.caption.weight(.medium)).foregroundStyle(LedgerStyle.ink)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(LedgerStyle.faint)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(LedgerStyle.line, lineWidth: 0.5))
        .contentShape(Rectangle().inset(by: -4))
    }
}

private struct AccountPage: View {
    let route: AccountRoute
    let store: LedgerStore
    let reports: ReportBuilder
    let today: Date
    let isActive: Bool
    let acbRoots: Set<String>
    let saveACBRoots: (Set<String>) -> Void
    let open: (LedgerTransaction, LedgerFormat) -> Void
    let jumpToAccount: (String, LedgerTransaction, ReportScope, LedgerRange, LedgerPeriod) -> Void
    let duplicate: (LedgerTransaction) -> Void
    let openFolder: () -> Void
    @State private var range: LedgerRange
    @State private var custom: LedgerPeriod
    @State private var mode: LedgerValueMode
    @State private var gainBasis: LedgerGainBasis
    @State private var pickingDates = false
    @State private var pickingACB = false
    @State private var snapshot: ReportSnapshot?
    @State private var anchor: Date?
    @State private var didApplyFocus = false
    @State private var highlightedTransactionID: String?

    init(route: AccountRoute, store: LedgerStore, reports: ReportBuilder,
         today: Date, isActive: Bool,
         acbRoots: Set<String>,
         saveACBRoots: @escaping (Set<String>) -> Void,
         open: @escaping (LedgerTransaction, LedgerFormat) -> Void,
         jumpToAccount: @escaping (String, LedgerTransaction, ReportScope, LedgerRange, LedgerPeriod) -> Void,
         duplicate: @escaping (LedgerTransaction) -> Void,
         openFolder: @escaping () -> Void) {
        self.route = route
        self.store = store
        self.reports = reports
        self.today = today
        self.isActive = isActive
        self.acbRoots = acbRoots
        self.saveACBRoots = saveACBRoots
        self.open = open
        self.jumpToAccount = jumpToAccount
        self.duplicate = duplicate
        self.openFolder = openFolder
        _range = State(initialValue: route.range)
        _custom = State(initialValue: route.custom)
        _mode = State(initialValue: route.scope.mode)
        _gainBasis = State(initialValue: route.scope.basis)
    }

    private var balance: Bool { route.balance }

    private var period: LedgerPeriod {
        if balance {
            return LedgerPeriod(start: nil, end: route.scope.period.end)
        }
        return resolvedPeriod(range: range, custom: custom, today: today, document: store.document)
    }

    private var request: ReportRequest {
        let basis: LedgerGainBasis = mode == .market ? gainBasis : .lots
        var scope = route.scope
        scope.mode = mode
        scope.basis = basis
        scope.acbRoots = basis == .acb ? acbRoots : []
        scope.period = period
        scope.chartCadence = balance ? .monthly : range.chartCadence(for: period)
        return .init(scope: scope, revision: store.revision, account: route.path)
    }

    var body: some View {
        let report = snapshot?.value
        let activeScope = snapshot?.request.scope ?? request.scope
        let activePeriod = activeScope.period
        let name = LedgerAccountNames.short(route.path)
        LedgerPage(store: store, hasReport: report != nil, preparing: snapshot?.request != request, preparingLabel: "Preparing account…", openFolder: openFolder) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                if !balance { periodMenu.fixedSize() }
                                modeMenu.fixedSize()
                                Spacer(minLength: 4)
                                LedgerAccountPath(path: route.path)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(LedgerStyle.muted)
                                    .fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    if !balance { periodMenu }
                                    modeMenu
                                    Spacer(minLength: 0)
                                }
                                LedgerAccountPath(path: route.path)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(LedgerStyle.muted)
                            }
                        }
                        .padding(.horizontal, LedgerStyle.margin)
                        .padding(.vertical, 6)
                        LedgerRule()
                        if let report {
                            let sign = store.document?.category(of: route.path)?.displaySign ?? 1
                            AccountSummary(row: report.account(at: route.path), balance: balance, sign: sign,
                                           period: activePeriod, preferred: report.preferredCurrency,
                                           modeLabel: activeScope.modeLabel)
                            LedgerRegister(
                                days: report.journal,
                                today: today,
                                account: route.path,
                                preferredCurrency: report.preferredCurrency,
                                useRowSummary: true,
                                bounded: !balance,
                                canWrite: store.canWrite,
                                highlightedTransactionID: highlightedTransactionID,
                                open: { tx in open(tx, report.format) },
                                jumpToAccount: { targetAccount, tx in
                                    jumpToAccount(targetAccount, tx, activeScope, range, custom)
                                },
                                duplicate: duplicate
                            )
                        } else {
                            LedgerDelayedSkeleton(layout: .account)
                        }
                    }
                    .scrollTargetLayout()
                    .ledgerReadableColumn()
                }
                .scrollPosition(id: $anchor, anchor: .top)
                .task(id: snapshot != nil && !didApplyFocus ? route.focusTransactionID : nil) {
                    guard snapshot != nil, !didApplyFocus,
                          let targetID = route.focusTransactionID,
                          let targetDate = route.focusDate else { return }
                    await Task.yield()
                    proxy.scrollTo(targetDate, anchor: .center)
                    await Task.yield()
                    proxy.scrollTo(targetID, anchor: .center)
                    highlightedTransactionID = targetID
                    didApplyFocus = true
                }
                .task(id: highlightedTransactionID) {
                    guard let current = highlightedTransactionID else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.5)) {
                        if highlightedTransactionID == current {
                            highlightedTransactionID = nil
                        }
                    }
                }
            }
        }
        .environment(\.ledgerFormat, report?.format ?? .standard)
        .ledgerNavigationTitle(name)
        .sheet(isPresented: $pickingDates) {
            DateRangeSheet(initial: custom) { value in custom = value; range = .custom }
        }
        .sheet(isPresented: $pickingACB) {
            if let document = store.document {
                ACBAccountsSheet(document: document, initial: acbRoots.isEmpty ? LedgerACB.suggestedAccounts(in: document) : acbRoots) { selected in
                    saveACBRoots(selected)
                    gainBasis = .acb
                }
            }
        }
        .onChange(of: range) { _, _ in anchor = nil; highlightedTransactionID = nil }
        .onChange(of: custom) { _, _ in anchor = nil; highlightedTransactionID = nil }
        .task(id: isActive && route.scope.source == store.sourceID && store.document != nil ? request : nil) {
            guard isActive, route.scope.source == store.sourceID, let document = store.document else { return }
            let request = request
            guard snapshot?.request != request else { return }
            let scope = request.scope
            guard let report = await reports.fetch(for: request, build: {
                LedgerReports.make(
                    document: document,
                    period: scope.period,
                    mode: scope.mode,
                    filter: request.account,
                    gainBasis: scope.basis,
                    acbRoots: scope.acbRoots,
                    chartCadence: scope.chartCadence,
                    includeChart: false,
                    includeJournal: true
                )
            }), !Task.isCancelled, self.request == request else { return }
            restoreAnchor(&anchor, days: report.journal)
            snapshot = .init(request: request, value: report)
        }
    }

    private var modeMenu: some View {
        LedgerModeMenu(
            mode: $mode,
            gainBasis: $gainBasis,
            bookingMethod: store.document?.booking.method,
            acbRoots: acbRoots,
            openACBAccounts: { pickingACB = true }
        )
    }

    private var periodMenu: some View {
        LedgerPeriodMenu(
            range: $range,
            custom: $custom,
            currentPeriod: period,
            firstTransactionDate: store.document?.transactions.first?.date,
            today: today
        ) { pickingDates = true }
    }
}

private func restoreAnchor(_ anchor: inout Date?, days: [LedgerJournalDay]) {
    if days.isEmpty { anchor = nil }
    else if let next = LedgerJournalAnchor.fallback(for: anchor, surviving: days.map(\.date)) { anchor = next }
}

private struct LedgerNavBarStyle: ViewModifier {
    var opaque: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if opaque {
            content.toolbarBackground(LedgerStyle.background, for: .navigationBar)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct LedgerPage<Content: View>: View {
    private enum OverlayMode: Equatable {
        case none
        case coldStart
        case refresh(String)
        case stale(String, busy: Bool)
        case needsFolderAccess(LedgerFolderRequest, busy: Bool)

        var isLoading: Bool {
            switch self {
            case .coldStart, .refresh: true
            case .none, .stale, .needsFolderAccess: false
            }
        }
    }

    let store: LedgerStore
    let hasReport: Bool
    let preparing: Bool
    var preparingLabel = "Preparing report…"
    var refreshable = true
    var opaqueNavBar = true
    var openFolder: (() -> Void)? = nil
    var isActiveTab = true
    var onSlowLoad: ((Int) -> Void)? = nil
    @ViewBuilder var content: Content
    @State private var showLoading = false

    private var overlayMode: OverlayMode {
        if !hasReport {
            switch store.state {
            case .starting, .opening:
                return .coldStart
            case .ready, .stale:
                return .refresh(preparingLabel)
            case .empty, .failed, .needsFolderAccess:
                return .none
            }
        }
        if case .needsFolderAccess(let request) = store.state {
            return .needsFolderAccess(request, busy: store.isBusy)
        }
        if case .stale(let message) = store.state {
            return .stale(message, busy: store.isBusy)
        }
        if store.isBusy {
            return .refresh("Updating ledger…")
        }
        if preparing {
            return .refresh(preparingLabel)
        }
        return .none
    }

    var body: some View {
        let mode = overlayMode
        let isLoading = mode.isLoading
        let visibleMode: OverlayMode = isLoading && !showLoading ? .none : mode
        Group {
            if refreshable {
                content
                    .scrollIndicators(.hidden)
                    .refreshable { await store.refresh() }
            } else {
                content
            }
        }
        .environment(\.ledgerShowLoading, isLoading && showLoading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LedgerStyle.background.ignoresSafeArea())
        .overlay {
            ZStack {
                if case .coldStart = visibleMode {
                    VStack {
                        Spacer()
                        LedgerColdStartCard()
                        Spacer()
                        Spacer().frame(height: 44)
                    }
                    .padding(.horizontal, LedgerStyle.margin)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.snappy(duration: 0.24), value: visibleMode)
        }
        .overlay(alignment: .bottom) {
            ZStack {
                switch visibleMode {
                case .refresh(let title):
                    LedgerRefreshPill(title: title)
                        .transition(
                            .move(edge: .bottom)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.94))
                        )
                case .stale(let message, let busy):
                    LedgerStatusPanel(
                        title: "Couldn’t reload ledger",
                        detail: "Showing the last loaded report. Changes are unavailable. \(message)",
                        store: store,
                        busy: busy,
                        retry: true
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                case .needsFolderAccess(let request, let busy):
                    LedgerStatusPanel(
                        title: "Allow access to “\(request.folderName)”",
                        detail: "Showing the last loaded report. Select “\(request.folderName)” to read its includes.",
                        store: store,
                        busy: busy,
                        retry: openFolder == nil,
                        actionTitle: openFolder != nil ? "Select Folder…" : nil,
                        action: openFolder
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                case .none, .coldStart:
                    EmptyView()
                }
            }
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 10)
            .animation(.snappy(duration: 0.24), value: visibleMode)
        }
        .onChange(of: isLoading) { _, waiting in
            if !waiting { showLoading = false }
        }
        .task(id: isLoading) {
            guard isLoading else { return }
            showLoading = false
            guard (try? await Task.sleep(for: LedgerLoadingDelay.threshold)) != nil, !Task.isCancelled else { return }
            showLoading = true
            guard isActiveTab, let onSlowLoad else { return }
            onSlowLoad(500)
            guard (try? await Task.sleep(for: .milliseconds(1500))) != nil, !Task.isCancelled else { return }
            onSlowLoad(2000)
        }
        #if os(iOS)
        .modifier(LedgerNavBarStyle(opaque: opaqueNavBar))
        #endif
    }
}

private extension View {
    func ledgerReadableColumn() -> some View {
        padding(.bottom, 24)
            .frame(maxWidth: LedgerStyle.readableWidth)
            .frame(maxWidth: .infinity)
    }
}

private struct DateRangeSheet: View {
    var commit: (LedgerPeriod) -> Void
    @State private var start: Date
    @State private var end: Date
    @Environment(\.dismiss) private var dismiss

    init(initial: LedgerPeriod, commit: @escaping (LedgerPeriod) -> Void) {
        self.commit = commit
        _start = State(initialValue: initial.start ?? initial.end)
        _end = State(initialValue: initial.end)
    }

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Start", selection: $start, displayedComponents: .date)
                DatePicker("End", selection: $end, displayedComponents: .date)
            }
            .scrollContentBackground(.hidden)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("Date Range")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        commit(.init(start: LedgerDates.calendar.startOfDay(for: start), end: LedgerDates.calendar.startOfDay(for: end)))
                        dismiss()
                    }
                    .fontWeight(.semibold).disabled(start > end)
                }
            }
        }
        .tint(LedgerStyle.accent)
        .presentationDetents([.medium, .large])
    }
}

private struct LedgerNoticesView: View {
    let notices: [LedgerNotice]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(notices) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.location).font(.system(.caption, design: .monospaced)).foregroundStyle(LedgerStyle.muted)
                    Text(item.message).font(.subheadline).foregroundStyle(LedgerStyle.ink)
                }
                .padding(.vertical, 3)
                .listRowBackground(LedgerStyle.surface)
            }
            .scrollContentBackground(.hidden)
            .background(LedgerStyle.background.ignoresSafeArea())
            .ledgerNavigationTitle("Ledger Notices")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .tint(LedgerStyle.accent)
    }
}

#if os(iOS)
private struct FolderAccessPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var initialDirectory: URL?
    var onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIViewController {
        UIViewController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        context.coordinator.parent = self
        guard isPresented, !context.coordinator.presenting, uiViewController.view.window != nil else { return }
        guard let presenter = Self.topViewController(from: uiViewController) else { return }
        context.coordinator.presenting = true
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.directoryURL = initialDirectory
        picker.delegate = context.coordinator
        picker.presentationController?.delegate = context.coordinator
        presenter.present(picker, animated: true)
    }

    private static func topViewController(from controller: UIViewController) -> UIViewController? {
        var current: UIViewController? = controller
        while let next = current?.presentedViewController {
            current = next
        }
        return current
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: FolderAccessPicker
        var presenting = false

        init(parent: FolderAccessPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            presenting = false
            parent.isPresented = false
            if let url = urls.first {
                parent.onPick(url)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            presenting = false
            parent.isPresented = false
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            presenting = false
            parent.isPresented = false
        }
    }
}
#endif

#Preview("16 Pro · Income", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .income)
}

#Preview("16 Pro · Balance", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .balance)
}

#Preview("16 Pro · Budget", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .budget)
}

#Preview("16 Pro · Journal", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .journal)
}
