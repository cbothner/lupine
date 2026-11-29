import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case income = "Income", balance = "Balance", journal = "Journal"
        var id: Self { self }
        var title: String { self == .income ? "Income Statement" : self == .balance ? "Balance Sheet" : "Journal" }
        var icon: String { self == .income ? "chart.bar.xaxis" : self == .balance ? "chart.line.uptrend.xyaxis" : "text.alignleft" }
        var categories: [LedgerCategory] { self == .income ? [.income, .expenses] : [.assets, .liabilities, .equity] }
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var store = LedgerStore()
    @State private var reports = ReportBuilder()
    @State private var tab: Tab
    @State private var today = LedgerDates.calendar.startOfDay(for: .now)
    @State private var pickingFolder = false
    @State private var acbSelection: (source: Int, roots: Set<String>?)?
    @State private var statementRange = LedgerRange.year
    @State private var statementCustom = LedgerPeriod(start: nil, end: LedgerDates.calendar.startOfDay(for: .now))
    @State private var statementMode = LedgerValueMode.cad
    @State private var statementGainBasis = LedgerGainBasis.lots
    @State private var statementChartCurrency: String?
    @State private var journalRange = LedgerRange.year
    @State private var journalCustom = LedgerPeriod(start: nil, end: LedgerDates.calendar.startOfDay(for: .now))
    private let previewSample: Bool

    init(tab: Tab = .income, previewSample: Bool = false) {
        _tab = State(initialValue: tab)
        self.previewSample = previewSample
    }

    private var acbKey: String? { store.folder.map { "ledger.acb-accounts:" + $0.standardizedFileURL.path } }
    private var acbRoots: Set<String> {
        let selected = acbSelection?.source == store.sourceID ? acbSelection?.roots : nil
        return selected ?? store.document?.acb.accountRoots ?? []
    }

    var body: some View {
        TabView(selection: $tab) {
            ForEach(Tab.allCases) { item in
                LedgerTab(
                    tab: item,
                    isActive: tab == item,
                    store: store,
                    reports: reports,
                    today: today,
                    acbRoots: acbRoots,
                    range: item == .journal ? $journalRange : $statementRange,
                    custom: item == .journal ? $journalCustom : $statementCustom,
                    mode: item == .journal ? .constant(.cad) : $statementMode,
                    gainBasis: item == .journal ? .constant(.lots) : $statementGainBasis,
                    chartCurrency: item == .journal ? .constant(nil) : $statementChartCurrency,
                    openFolder: { pickingFolder = true },
                    saveACBRoots: saveACBRoots
                )
                    .tabItem { Label(item.rawValue, systemImage: item.icon) }
                    .tag(item)
            }
        }
        // A new source must never inherit a navigation route, modal, or scroll position.
        // A revision on the same source deliberately does not change this identity.
        .id(store.sourceID)
        .onChange(of: store.sourceID) { _, _ in
            statementChartCurrency = nil
        }
        .background(LedgerStyle.background.ignoresSafeArea())
        .foregroundStyle(LedgerStyle.ink)
        .tint(LedgerStyle.accent)
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder): Task { await store.connect(folder) }
            case .failure(let error): store.errorMessage = error.localizedDescription
            }
        }
        .alert("Ledger", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .task {
            if previewSample { await store.exploreSample() }
            else { await store.restore() }
        }
        .onChange(of: store.revision) { _, _ in
            guard store.document != nil, acbSelection?.source != store.sourceID else { return }
            acbSelection = (store.sourceID, acbKey.flatMap { UserDefaults.standard.stringArray(forKey: $0).map(Set.init) })
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                today = LedgerDates.calendar.startOfDay(for: .now)
                Task { await store.refresh() }
            }
        }
    }

    private func saveACBRoots(_ roots: Set<String>) {
        acbSelection = (store.sourceID, roots)
        if let acbKey { UserDefaults.standard.set(roots.sorted(), forKey: acbKey) }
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
}

private typealias ReportSnapshot = (request: ReportRequest, report: LedgerReport)

@MainActor private final class ReportBuilder {
    private var job: Task<LedgerReport?, Never>?
    private var lastUnfiltered: ReportSnapshot?

    func report(for request: ReportRequest, document: LedgerDocument) async -> LedgerReport? {
        guard !Task.isCancelled else { return nil }
        if let lastUnfiltered, lastUnfiltered.request == request { return lastUnfiltered.report }
        let previous = job
        previous?.cancel()
        let job = Task.detached(priority: .userInitiated) { () -> LedgerReport? in
            // A canceled predecessor may still be unwinding. Serialize builds even when
            // the user switches screens while a report is still being prepared.
            _ = await previous?.value
            guard !Task.isCancelled else { return nil }
            let scope = request.scope
            return LedgerReports.make(document: document, period: scope.period, mode: scope.mode, filter: request.account,
                                      gainBasis: scope.basis, acbRoots: scope.acbRoots, chartCadence: scope.chartCadence)
        }
        self.job = job
        let report = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, !job.isCancelled, let report else { return nil }
        // The unfiltered report backs both statements and Journal when their queries match.
        if request.account == nil { lastUnfiltered = (request, report) }
        return report
    }
}

private struct LedgerTab: View {
    let tab: ContentView.Tab
    let isActive: Bool
    let store: LedgerStore
    let reports: ReportBuilder
    let today: Date
    let acbRoots: Set<String>
    @Binding var range: LedgerRange
    @Binding var custom: LedgerPeriod
    @Binding var mode: LedgerValueMode
    @Binding var gainBasis: LedgerGainBasis
    @Binding var chartCurrency: String?
    let openFolder: () -> Void
    let saveACBRoots: (Set<String>) -> Void

    private enum Sheet: Identifiable {
        case add(account: String?, source: Int), dates, notices, acbAccounts
        case transaction(LedgerTransaction, format: LedgerFormat, source: Int)

        var id: String {
            switch self {
            case .add: "add"
            case .dates: "dates"
            case .notices: "notices"
            case .acbAccounts: "acb-accounts"
            case .transaction(let tx, _, _): tx.id
            }
        }
    }

    @State private var path: [AccountRoute] = []
    @State private var snapshot: ReportSnapshot?
    @State private var disclosure: [String: Bool] = [:]
    @State private var sheet: Sheet?
    @State private var journalAnchor: Date?

    private var period: LedgerPeriod {
        let end = range == .all ? max(today, store.document?.transactions.last?.date ?? today) : today
        return range.period(today: end, custom: custom)
    }

    private var request: ReportRequest {
        let basis: LedgerGainBasis = mode == .market ? gainBasis : .lots
        let period = period
        return .init(scope: .init(source: store.sourceID, period: period, chartCadence: range.chartCadence(for: period),
                                  mode: mode, basis: basis, acbRoots: basis == .acb ? acbRoots : []), revision: store.revision)
    }

    private var presented: ReportSnapshot? {
        guard snapshot?.request.scope.source == store.sourceID else { return nil }
        return snapshot
    }

    var body: some View {
        NavigationStack(path: $path) {
            surface
                .ledgerNavigationTitle(tab.title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { sourceMenu }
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
                    ToolbarItem(placement: .primaryAction) { addButton(nil, source: store.sourceID) }
                }
                .navigationDestination(for: AccountRoute.self) { route in
                    if route.scope.source == store.sourceID {
                        AccountPage(route: route, balance: tab == .balance, store: store, reports: reports, today: today, isActive: isActive) { tx, format in
                            openTransaction(tx, format: format, source: route.scope.source)
                        }
                        .toolbar { ToolbarItem(placement: .primaryAction) { addButton(route.path, source: route.scope.source) } }
                    }
                }
        }
        .sheet(item: $sheet, content: sheetView)
        .task(id: isActive && path.isEmpty ? request : nil) {
            let request = request
            guard isActive, path.isEmpty, snapshot?.request != request, let document = store.document,
                  let report = await reports.report(for: request, document: document), !Task.isCancelled, self.request == request else { return }
            if tab == .journal { restoreAnchor(&journalAnchor, days: report.journal) }
            snapshot = (request, report)
        }
    }

    private var surface: some View {
        let presented = presented
        return LedgerPage(store: store, hasReport: presented != nil, preparing: presented?.request != request) {
            if tab == .journal {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        controlBar(presented: presented)
                        if let presented {
                            LedgerRegister(days: presented.report.journal, today: today,
                                           preferredCurrency: presented.report.preferredCurrency,
                                           canWrite: store.canWrite) {
                                openTransaction($0, format: presented.report.format, source: presented.request.scope.source)
                            }
                        } else { openingPanel }
                    }
                    .scrollTargetLayout()
                    .ledgerReadableColumn()
                }
                .scrollPosition(id: $journalAnchor, anchor: .top)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        controlBar(presented: presented)
                        if let presented { statement(presented.report, scope: presented.request.scope) }
                        else { openingPanel }
                    }
                    .ledgerReadableColumn()
                }
            }
        }
        .environment(\.ledgerFormat, presented?.report.format ?? .standard)
    }

    @ViewBuilder private func controlBar(presented: ReportSnapshot?) -> some View {
        if let document = store.document {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    periodMenu
                    if tab != .journal { valuation }
                    Spacer(minLength: 4)
                    if tab == .journal, let presented {
                        Text(presented.request.scope.period.activityLabel)
                            .font(.caption)
                            .foregroundStyle(LedgerStyle.faint)
                            .lineLimit(1)
                    } else {
                        Text(verbatim: store.isSample ? "sample" : document.root)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(LedgerStyle.faint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 6)
                LedgerRule()
            }
        }
    }

    @ViewBuilder private var openingPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch store.state {
            case .starting, .opening:
                LedgerLoadingLabel(title: "Opening ledger…")
            case .ready, .stale:
                LedgerLoadingLabel(title: "Preparing report…")
            case .empty:
                Text("No ledger open").font(.headline)
                Text("Choose your ledger folder in Files.").font(.subheadline).foregroundStyle(LedgerStyle.muted)
                HStack(spacing: 12) {
                    Button(action: openFolder) {
                        Text("Open Ledger Folder")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(LedgerStyle.accentTint, in: RoundedRectangle(cornerRadius: 8))
                    }
                    Button { Task { await store.exploreSample() } } label: {
                        Text("Explore Sample")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 9)
                    }
                }
                .padding(.top, 4)
            case .failed(let message):
                Text("Couldn’t open ledger").font(.headline)
                Text(message).font(.subheadline).foregroundStyle(LedgerStyle.muted)
                HStack(spacing: 12) {
                    Button { Task { await store.retry() } } label: { Text("Retry").frame(minWidth: 44, minHeight: 44) }
                    Button(action: openFolder) { Text("Choose Folder").frame(minHeight: 44) }
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, 16)
    }

    private var sourceMenu: some View {
        Menu {
            Button(action: openFolder) { Label("Open Folder…", systemImage: "folder") }
            if store.folder != nil {
                Button { Task { await store.refresh() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                Button { store.disconnect() } label: { Label("Close Ledger", systemImage: "xmark") }
            }
            if let document = store.document, !document.notices.isEmpty {
                Button { sheet = .notices } label: { Label("Ledger Notices", systemImage: "exclamationmark.triangle") }
            }
        } label: {
            Label("Ledger Files", systemImage: "folder")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Ledger files and settings")
        .disabled(store.isBusy)
    }

    private var periodMenu: some View {
        Menu {
            ForEach(LedgerRange.allCases) { value in
                Button {
                    if value == .custom {
                        if range != .custom { custom = .init(start: period.start ?? store.document?.transactions.first?.date, end: period.end) }
                        sheet = .dates
                    } else { range = value }
                } label: {
                    if range == value { Label(value.rawValue, systemImage: "checkmark") }
                    else { Text(value.rawValue) }
                }
            }
        } label: {
            filterChip(range == .custom ? "Custom" : range.rawValue, symbol: "calendar")
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Period: \(range.rawValue)")
    }

    private var valuation: some View {
        Menu {
            ForEach(LedgerValueMode.allCases) { option in
                Button { mode = option; chartCurrency = nil } label: {
                    if mode == option { Label(option.rawValue, systemImage: "checkmark") } else { Text(option.rawValue) }
                }
            }
            if mode == .market {
                Section("Gain basis") {
                    let lots = store.document.map { "Lots (\($0.booking.method))" } ?? "Lots"
                    Button { gainBasis = .lots } label: {
                        if gainBasis == .lots { Label(lots, systemImage: "checkmark") } else { Text(lots) }
                    }
                    Button {
                        if acbRoots.isEmpty { sheet = .acbAccounts } else { gainBasis = .acb }
                    } label: {
                        if gainBasis == .acb { Label("Canadian ACB", systemImage: "checkmark") } else { Text("Canadian ACB") }
                    }
                    Button { sheet = .acbAccounts } label: { Label("ACB Accounts…", systemImage: "list.bullet") }
                }
            }
        } label: {
            filterChip(mode == .market && gainBasis == .acb ? "Market · ACB" : mode.rawValue, symbol: "scale.3d")
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Display: \(request.scope.modeLabel)")
    }

    private func filterChip(_ title: String, symbol: String) -> some View {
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

    @ViewBuilder private func statement(_ report: LedgerReport, scope: ReportScope) -> some View {
        StatementSummary(report: report, balance: tab == .balance, period: scope.period, mode: scope.mode, selectedCurrency: $chartCurrency)
        ForEach(tab.categories, id: \.self) { category in
            if let root = report.sections[category] {
                AccountTable(root: root, preferred: report.preferredCurrency, defaults: report.defaultCollapsed, overrides: $disclosure) { account in
                    path.append(.init(path: account, scope: scope))
                }
            }
        }
    }

    private func openTransaction(_ transaction: LedgerTransaction, format: LedgerFormat, source: Int) {
        guard source == store.sourceID else { return }
        sheet = .transaction(transaction, format: format, source: source)
    }

    private func addButton(_ account: String?, source: Int) -> some View {
        Button {
            guard source == store.sourceID else { return }
            sheet = .add(account: account, source: source)
        } label: {
            Label("Add transaction", systemImage: "plus")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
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
        case .transaction(let tx, let format, let source):
            if source == store.sourceID {
                TransactionSheet(transaction: tx, canWrite: store.canWrite) {
                    try await save($0, sourceID: source)
                }
                .environment(\.ledgerFormat, format)
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        case .dates:
            DateRangeSheet(initial: custom) { value in custom = value; range = .custom }
        case .notices:
            LedgerNoticesView(notices: store.document?.notices ?? [])
        case .acbAccounts:
            if let document = store.document {
                ACBAccountsSheet(document: document, initial: acbRoots.isEmpty ? LedgerACB.suggestedAccounts(in: document) : acbRoots) { selected in
                    saveACBRoots(selected)
                    gainBasis = .acb
                }
            }
        }
    }

    @ViewBuilder private var writeStatus: some View {
        if case .stale = store.state {
            LedgerStatusPanel(message: "Changes are unavailable until the ledger reloads successfully. Your draft is kept open.", store: store, retry: true)
                .padding(.horizontal, LedgerStyle.margin)
        }
    }

    private func save(_ change: LedgerFiles.Change, sourceID: Int) async throws {
        guard sourceID == store.sourceID, store.canWrite else {
            throw LedgerFileError("The ledger is unavailable for changes. Retry loading it, then save your draft again.")
        }
        try await store.save(change)
    }
}

private struct AccountPage: View {
    let route: AccountRoute
    let balance: Bool
    let store: LedgerStore
    let reports: ReportBuilder
    let today: Date
    let isActive: Bool
    let open: (LedgerTransaction, LedgerFormat) -> Void
    @State private var snapshot: ReportSnapshot?
    @State private var anchor: Date?

    private var request: ReportRequest { .init(scope: route.scope, revision: store.revision, account: route.path) }

    var body: some View {
        let report = snapshot?.report
        let name = LedgerAccountNames.short(route.path)
        LedgerPage(store: store, hasReport: report != nil, preparing: snapshot?.request != request) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    LedgerAccountPath(path: route.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(LedgerStyle.muted)
                        .padding(.horizontal, LedgerStyle.margin)
                        .padding(.vertical, 6)
                    LedgerRule()
                    if let report {
                        let sign = store.document?.category(of: route.path)?.displaySign ?? 1
                        AccountSummary(row: report.account(at: route.path), balance: balance, sign: sign,
                                       period: route.scope.period, preferred: report.preferredCurrency,
                                       modeLabel: route.scope.modeLabel)
                        if balance {
                            LedgerRule()
                            HStack {
                                Text("Activity · \(route.scope.period.activityLabel)")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(LedgerStyle.muted)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, LedgerStyle.margin)
                            .padding(.vertical, 6)
                        }
                        LedgerRegister(days: report.journal, today: today, account: route.path,
                                       preferredCurrency: report.preferredCurrency, canWrite: store.canWrite) { tx in
                            open(tx, report.format)
                        }
                    } else {
                        LedgerLoadingLabel(title: "Preparing account…")
                            .padding(.horizontal, LedgerStyle.margin)
                    }
                }
                .scrollTargetLayout()
                .ledgerReadableColumn()
            }
            .scrollPosition(id: $anchor, anchor: .top)
        }
        .environment(\.ledgerFormat, report?.format ?? .standard)
        .ledgerNavigationTitle(name)
        .task(id: isActive ? request : nil) {
            let request = request
            guard isActive, route.scope.source == store.sourceID, snapshot?.request != request, let document = store.document,
                  let report = await reports.report(for: request, document: document), !Task.isCancelled, self.request == request else { return }
            restoreAnchor(&anchor, days: report.journal)
            snapshot = (request, report)
        }
    }
}

private func restoreAnchor(_ anchor: inout Date?, days: [LedgerJournalDay]) {
    if days.isEmpty { anchor = nil }
    else if let next = LedgerJournalAnchor.fallback(for: anchor, surviving: days.map(\.date)) { anchor = next }
}

private struct LedgerPage<Content: View>: View {
    let store: LedgerStore
    let hasReport: Bool
    let preparing: Bool
    @ViewBuilder var content: Content

    var body: some View {
        content
            .scrollIndicators(.hidden)
            .refreshable { await store.refresh() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LedgerStyle.background.ignoresSafeArea())
            .overlay(alignment: .bottom) {
                if hasReport {
                    status.padding(.horizontal, LedgerStyle.margin).padding(.bottom, 8)
                }
            }
            #if os(iOS)
            .toolbarBackground(LedgerStyle.background, for: .navigationBar)
            #endif
    }

    @ViewBuilder private var status: some View {
        if case .stale(let message) = store.state {
            LedgerStatusPanel(message: "Couldn’t reload ledger. Showing the last loaded report. Changes are unavailable.\n" + message,
                              store: store, busy: store.isBusy, retry: true)
        } else if store.isBusy {
            LedgerStatusPanel(message: "Updating ledger… Showing the last loaded report.", store: store, busy: true)
        } else if preparing {
            LedgerStatusPanel(message: "Preparing report…", store: store, busy: true)
        }
    }
}

private struct LedgerStatusPanel: View {
    var message: String
    let store: LedgerStore
    var busy = false
    var retry = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                label.fixedSize()
                if retry { retryButton }
            }
            VStack(alignment: .leading, spacing: 6) {
                label
                if retry { retryButton }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: LedgerStyle.readableWidth, alignment: .leading)
        .ledgerPanel(radius: 10)
        .accessibilityElement(children: .contain)
    }

    private var label: some View {
        HStack(alignment: .top, spacing: 8) {
            if busy { ProgressView().accessibilityHidden(true) }
            Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var retryButton: some View {
        Button { Task { await store.retry() } } label: {
            Text("Retry").font(.footnote.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
        }
        .disabled(store.isBusy)
    }
}

private struct LedgerLoadingLabel: View {
    var title: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().accessibilityHidden(true)
            Text(title).font(.footnote).foregroundStyle(LedgerStyle.muted)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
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

#Preview("16 Pro · Income", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .income)
}

#Preview("16 Pro · Balance", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .balance)
}

#Preview("16 Pro · Journal", traits: .fixedLayout(width: 402, height: 874)) {
    LedgerPhonePreview(tab: .journal)
}
