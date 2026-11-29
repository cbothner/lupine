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
                LedgerTab(tab: item, isActive: tab == item, store: store, reports: reports, today: today, acbRoots: acbRoots,
                          openFolder: { pickingFolder = true }, saveACBRoots: saveACBRoots)
                    .tabItem { Label(item.rawValue, systemImage: item.icon) }
                    .tag(item)
            }
        }
        // A new source must never inherit a navigation route, modal, or scroll position.
        // A revision on the same source deliberately does not change this identity.
        .id(store.sourceID)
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
                                      gainBasis: scope.basis, acbRoots: scope.acbRoots)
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
    @State private var range = LedgerRange.month
    @State private var custom = LedgerPeriod(start: nil, end: LedgerDates.calendar.startOfDay(for: .now))
    @State private var mode = LedgerValueMode.cost
    @State private var gainBasis = LedgerGainBasis.lots
    @State private var chartCurrency: String?
    @State private var disclosure: [String: Bool] = [:]
    @State private var sheet: Sheet?
    @State private var initialized = false
    @State private var journalAnchor: Date?

    private var period: LedgerPeriod {
        let end = range == .all ? max(today, store.document?.transactions.last?.date ?? today) : today
        return range.period(today: end, custom: custom)
    }

    private var request: ReportRequest {
        let basis: LedgerGainBasis = mode == .market ? gainBasis : .lots
        return .init(scope: .init(source: store.sourceID, period: period, mode: mode, basis: basis,
                                  acbRoots: basis == .acb ? acbRoots : []), revision: store.revision)
    }

    private var presented: ReportSnapshot? {
        guard snapshot?.request.scope.source == store.sourceID else { return nil }
        return snapshot
    }

    var body: some View {
        NavigationStack(path: $path) {
            surface
                .ledgerNavigationTitle(tab.rawValue)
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
        .onChange(of: store.revision, initial: true) { _, _ in
            guard let document = store.document, !initialized else { return }
            if store.folder != nil, !document.transactions.isEmpty, !document.transactions.contains(where: { period.includes($0.date) }) {
                range = .all
            }
            initialized = true
        }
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
                        masthead
                        if let presented {
                            Text(presented.request.scope.period.activityLabel)
                                .font(.caption).foregroundStyle(LedgerStyle.muted).padding(.bottom, 5)
                            LedgerRegister(days: presented.report.journal, today: today, canWrite: store.canWrite) {
                                openTransaction($0, format: presented.report.format, source: presented.request.scope.source)
                            }
                        } else { openingPanel }
                    }
                    .scrollTargetLayout()
                    .ledgerPageMargins()
                }
                .scrollPosition(id: $journalAnchor, anchor: .top)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        masthead
                        if let presented { statement(presented.report, scope: presented.request.scope) }
                        else { openingPanel }
                    }
                    .ledgerPageMargins()
                }
            }
        }
        .environment(\.ledgerFormat, presented?.report.format ?? .standard)
    }

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let document = store.document {
                Text(verbatim: store.isSample ? "Sample ledger" : document.root)
                    .font(.caption.weight(.medium)).foregroundStyle(LedgerStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LedgerPageTitle(title: tab.title)
            if store.document != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) {
                        periodMenu.fixedSize()
                        if tab != .journal { valuation.fixedSize() }
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        periodMenu
                        if tab != .journal { valuation }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    @ViewBuilder private var openingPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            LedgerRule().padding(.bottom, 6)
            switch store.state {
            case .starting, .opening:
                LedgerLoadingLabel(title: "Opening ledger…")
            case .ready, .stale:
                LedgerLoadingLabel(title: "Preparing report…")
            case .empty:
                Text("No ledger open").font(.headline)
                Text("Choose your ledger folder in Files.").font(.subheadline).foregroundStyle(LedgerStyle.muted)
                Button(action: openFolder) { Text("Open Ledger Folder").frame(minHeight: 44) }
                Button { Task { await store.exploreSample() } } label: { Text("Explore Sample").frame(minHeight: 44) }
            case .failed(let message):
                Text("Couldn’t open ledger").font(.headline)
                Text(message).font(.subheadline).foregroundStyle(LedgerStyle.muted)
                Button { Task { await store.retry() } } label: { Text("Retry").frame(minWidth: 44, minHeight: 44) }
                Button(action: openFolder) { Text("Choose Folder").frame(minHeight: 44) }
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.top, 12)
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
            filterLabel(range == .custom ? "Custom dates" : range.rawValue, symbol: "calendar")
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
            filterLabel(mode == .market && gainBasis == .acb ? "Market · ACB" : mode.rawValue, symbol: "scale.3d")
        }
        .ledgerInlineMenu()
        .accessibilityLabel("Display: \(request.scope.modeLabel)")
    }

    private func filterLabel(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.subheadline)
            Text(title).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(LedgerStyle.faint)
        }
        .foregroundStyle(LedgerStyle.accent)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func statement(_ report: LedgerReport, scope: ReportScope) -> some View {
        LedgerRule()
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
                    VStack(alignment: .leading, spacing: 5) {
                        LedgerPageTitle(title: name)
                        LedgerAccountPath(path: route.path)
                            .font(.subheadline.monospaced()).foregroundStyle(LedgerStyle.muted)
                        Text("Includes subaccounts · \(route.scope.modeLabel)")
                            .font(.caption).foregroundStyle(LedgerStyle.muted)
                    }
                    .padding(.top, 8).padding(.bottom, 16)
                    if let report {
                        AccountSummary(row: report.account(at: route.path), balance: balance, period: route.scope.period, preferred: report.preferredCurrency)
                        VStack(alignment: .leading, spacing: 5) {
                            LedgerRule().padding(.bottom, 4)
                            Text("Activity").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                            if balance {
                                Text(route.scope.period.activityLabel).font(.subheadline).foregroundStyle(LedgerStyle.muted)
                            }
                        }
                        .padding(.top, 18).padding(.bottom, 6)
                        LedgerRegister(days: report.journal, today: today, account: route.path, canWrite: store.canWrite) { tx in
                            open(tx, report.format)
                        }
                    } else { LedgerLoadingLabel(title: "Preparing account…") }
                }
                .scrollTargetLayout()
                .ledgerPageMargins()
            }
            .scrollPosition(id: $anchor, anchor: .top)
        }
        .environment(\.ledgerFormat, report?.format ?? .standard)
        .ledgerNavigationTitle("Account")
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
            Text(title).font(.subheadline).foregroundStyle(LedgerStyle.muted)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    func ledgerPageMargins() -> some View {
        padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 18)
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
                    Text(item.location).font(.caption.monospaced()).foregroundStyle(LedgerStyle.muted)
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
