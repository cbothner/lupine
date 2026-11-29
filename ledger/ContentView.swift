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

    private enum Sheet: Identifiable {
        case add, dates, notices, acbAccounts, transaction(LedgerTransaction)
        var id: String {
            switch self {
            case .add: "add"
            case .dates: "dates"
            case .notices: "notices"
            case .acbAccounts: "acb-accounts"
            case .transaction(let tx): tx.id
            }
        }
    }

    private struct Request: Hashable, Sendable {
        var sourceID: Int
        var revision: Int
        var period: LedgerPeriod
        var mode: LedgerValueMode
        var account: String?
        var basis: LedgerGainBasis
        var acbRoots: Set<String>
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var store = LedgerStore()
    @State private var tab: Tab
    @State private var range = LedgerRange.month
    @State private var mode = LedgerValueMode.cost
    @State private var account: String?
    @State private var today = LedgerDates.calendar.startOfDay(for: .now)
    @State private var custom = LedgerPeriod(start: nil, end: LedgerDates.calendar.startOfDay(for: .now))
    @State private var chartCurrency: String?
    @State private var disclosure: [String: Bool] = [:]
    @State private var gainBasis = LedgerGainBasis.lots
    @State private var acbOverride: Set<String>?
    @State private var sheet: Sheet?
    @State private var pickingFolder = false
    @State private var snapshot: (request: Request, report: LedgerReport)?
    @State private var reportJob: Task<LedgerReport?, Never>?
    @State private var initializedSource: Int?
    @State private var journalAnchor: Date?

    private let previewSample: Bool

    init(tab: Tab = .income, previewSample: Bool = false) {
        _tab = State(initialValue: tab)
        self.previewSample = previewSample
    }

    private var period: LedgerPeriod {
        range.period(today: range == .all ? max(today, store.document?.transactions.last?.date ?? today) : today, custom: custom)
    }

    private var acbRoots: Set<String> { acbOverride ?? store.document?.acb.accountRoots ?? [] }
    private var acbKey: String? { store.folder.map { "ledger.acb-accounts:" + $0.standardizedFileURL.path } }

    private var request: Request {
        .init(sourceID: store.sourceID, revision: store.revision, period: period, mode: mode, account: account, basis: gainBasis, acbRoots: acbRoots)
    }

    private var presented: (request: Request, report: LedgerReport)? {
        guard snapshot?.request.sourceID == store.sourceID else { return nil }
        // A different account is a new Journal query, not a refresh of the visible one.
        if tab == .journal && snapshot?.request.account != account { return nil }
        return snapshot
    }

    var body: some View {
        let request = request
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header.padding(.bottom, 12)
                if let presented { page(presented.report, request: presented.request) }
                else { openingPanel }
            }
            .scrollTargetLayout()
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .refreshable { await store.refresh() }
        .scrollPosition(id: $journalAnchor, anchor: .top)
        .id("\(store.sourceID):" + tab.rawValue + (tab == .journal ? account ?? "" : ""))
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            tabs.overlay(alignment: .top) {
                if presented != nil {
                    reportStatus
                        .padding(.horizontal, LedgerStyle.margin)
                        .padding(.bottom, 8)
                        .alignmentGuide(.top) { $0[.bottom] }
                }
            }
        }
        .background(LedgerStyle.background.ignoresSafeArea())
        .foregroundStyle(LedgerStyle.ink)
        .tint(LedgerStyle.accent)
        .environment(\.ledgerFormat, presented?.report.format ?? .standard)
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder): Task { await store.connect(folder) }
            case .failure(let error): store.errorMessage = error.localizedDescription
            }
        }
        .sheet(item: $sheet, content: sheetView)
        .alert("Ledger", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .task {
            if previewSample { await store.exploreSample() }
            else { await store.restore() }
        }
        .task(id: request) {
            let previous = reportJob
            previous?.cancel()
            guard let document = store.document else { return }
            // Await the canceled predecessor before CPU work, even if it is still unwinding.
            let job = Task.detached(priority: .userInitiated) { () -> LedgerReport? in
                _ = await previous?.value
                guard !Task.isCancelled else { return nil }
                return LedgerReports.make(document: document, period: request.period, mode: request.mode, filter: request.account,
                                          gainBasis: request.basis, acbRoots: request.acbRoots)
            }
            reportJob = job
            let report = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, self.request == request, let report else { return }
            if tab == .journal {
                if let fallback = LedgerJournalAnchor.fallback(for: journalAnchor, surviving: report.journal.map(\.date)) {
                    journalAnchor = fallback
                } else if report.journal.isEmpty { journalAnchor = nil }
            }
            snapshot = (request, report)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                today = LedgerDates.calendar.startOfDay(for: .now)
                Task { await store.refresh() }
            }
        }
        .onChange(of: store.sourceID) { _, _ in
            account = nil
            disclosure.removeAll()
            chartCurrency = nil
            journalAnchor = nil
            gainBasis = .lots
            acbOverride = nil
            sheet = nil
            initializeSource()
        }
        .onChange(of: store.revision) { _, _ in initializeSource() }
        .onChange(of: tab) { _, _ in journalAnchor = nil }
        .onChange(of: account) { _, _ in journalAnchor = nil }
    }

    private func initializeSource() {
        guard let document = store.document, initializedSource != store.sourceID else { return }
        initializedSource = store.sourceID
        acbOverride = acbKey.flatMap { UserDefaults.standard.stringArray(forKey: $0).map(Set.init) }
        if store.folder != nil && range == .month && !document.transactions.isEmpty && !document.transactions.contains(where: { period.includes($0.date) }) {
            range = .all
        }
    }

    private var sourceLabel: String {
        if store.isSample { return "Sample ledger" }
        if let document = store.document { return document.root }
        return "No ledger open"
    }

    @ViewBuilder private var openingPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch store.state {
            case .starting, .opening:
                loadingLabel("Opening ledger…")
            case .ready, .stale:
                loadingLabel("Preparing report…")
            case .empty:
                Text("No ledger open").font(.headline)
                Text("Choose your ledger folder in Files.")
                    .font(.subheadline).foregroundStyle(LedgerStyle.muted)
                Button { pickingFolder = true } label: {
                    Text("Open ledger folder").font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                }
                Button { Task { await store.exploreSample() } } label: {
                    Text("Explore sample").font(.subheadline).frame(minHeight: 44)
                }
            case .failed(let message):
                Text("Couldn’t open ledger").font(.headline)
                Text(message).font(.subheadline).foregroundStyle(LedgerStyle.muted)
                HStack(spacing: 20) {
                    Button { Task { await store.retry() } } label: {
                        Text("Retry").frame(minWidth: 44, minHeight: 44)
                    }
                    Button { pickingFolder = true } label: {
                        Text("Choose Folder").frame(minHeight: 44)
                    }
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .ledgerPanel()
    }

    private func loadingLabel(_ title: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().tint(LedgerStyle.accent).accessibilityHidden(true)
            Text(title).font(.subheadline).foregroundStyle(LedgerStyle.muted)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var reportStatus: some View {
        if case .stale(let message) = store.state {
            statusPanel("Couldn’t reload ledger. Showing the last loaded report. Changes are unavailable.\n" + message,
                        busy: store.isBusy, retry: true)
        } else if store.isBusy {
            statusPanel("Updating ledger… Showing the last loaded report.", busy: true)
        } else if presented?.request != request {
            statusPanel("Preparing report…", busy: true)
        }
    }

    private func statusPanel(_ message: String, busy: Bool, retry: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if busy { ProgressView().tint(LedgerStyle.accent).accessibilityHidden(true) }
            Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if retry {
                Button { Task { await store.retry() } } label: {
                    Text("Retry").font(.footnote.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
                }
                .disabled(store.isBusy)
            }
        }
        .padding(12)
        .frame(maxWidth: 604)
        .ledgerPanel(radius: 12)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                sourceMenu
                Spacer(minLength: 5)
                if let document = store.document, !document.notices.isEmpty {
                    Button { sheet = .notices } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(LedgerStyle.clay)
                            .frame(width: 35, height: 38)
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityLabel("Ledger notices: \(document.notices.count)")
                }
                if store.isSample && store.document != nil {
                    Button { pickingFolder = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "folder").font(.system(size: 13, weight: .medium))
                            Text("Open").font(.footnote.weight(.semibold))
                        }
                        .padding(.horizontal, 10).frame(height: 36)
                        .foregroundStyle(LedgerStyle.accent)
                        .background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: 11))
                        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(LedgerStyle.line))
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(LedgerPress())
                    .disabled(store.isBusy)
                    .accessibilityLabel("Open ledger folder")
                }
            }
            Text(tab.title)
                .font(.system(.largeTitle, design: .serif).weight(.medium))
                .tracking(-0.95)
                .lineLimit(1).minimumScaleFactor(0.64)
                .accessibilityAddTraits(.isHeader)
            if store.document != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { periodMenu; valuation }
                    VStack(alignment: .leading, spacing: 6) { periodMenu; valuation }
                }
                if tab == .journal, let account { accountChip(account) }
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceMenu: some View {
        Menu {
            Button { pickingFolder = true } label: { Label("Open Folder…", systemImage: "folder") }
            if store.folder != nil {
                Button { Task { await store.refresh() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                Button { store.disconnect() } label: { Label("Close Ledger", systemImage: "xmark") }
            }
            if let document = store.document, !document.notices.isEmpty {
                Button { sheet = .notices } label: { Label("Ledger Notices", systemImage: "exclamationmark.triangle") }
            }
        } label: {
            HStack(spacing: 8) {
                LedgerMark()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Ledger").font(.subheadline.weight(.semibold)).foregroundStyle(LedgerStyle.ink)
                        Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(LedgerStyle.faint)
                    }
                    Text(sourceLabel)
                        .font(.caption2).foregroundStyle(LedgerStyle.muted).lineLimit(1)
                }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(sourceLabel)
        .accessibilityHint("Ledger files and settings")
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
            filterChip(range == .custom ? "Custom dates" : range.rawValue, symbol: "calendar")
        }
        .fixedSize(horizontal: true, vertical: false)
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
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Display: \(mode.label)")
    }

    private func filterChip(_ title: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(LedgerStyle.accent)
            Text(title).font(.footnote.weight(.medium)).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).foregroundStyle(LedgerStyle.faint)
        }
        .foregroundStyle(LedgerStyle.ink)
        .padding(.horizontal, 10).frame(height: 36)
        .ledgerPanel(radius: 9)
        .frame(minHeight: 43).contentShape(Rectangle())
    }

    private func accountChip(_ path: String) -> some View {
        Button { account = nil } label: {
            HStack(spacing: 6) {
                Text(LedgerAccountNames.breadcrumb(path)).font(.caption.weight(.medium)).lineLimit(1)
                Image(systemName: "xmark.circle.fill").font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .foregroundStyle(LedgerStyle.accent)
            .background(LedgerStyle.mint, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(LedgerPress())
        .accessibilityLabel("Clear account filter: \(LedgerAccountNames.breadcrumb(path))")
    }

    @ViewBuilder private func page(_ report: LedgerReport, request: Request) -> some View {
        if tab == .journal {
            if report.journal.isEmpty {
                ContentUnavailableView("No transactions", systemImage: "text.alignleft")
                    .foregroundStyle(LedgerStyle.muted).padding(.top, 34)
            }
            ForEach(report.journal) { day in
                JournalDayView(day: day, showYear: !LedgerDates.calendar.isDate(day.date, equalTo: today, toGranularity: .year), filter: request.account) {
                    sheet = .transaction($0)
                }
                .padding(.bottom, 12)
            }
        } else {
            ReportCard(report: report, balance: tab == .balance, period: request.period, mode: request.mode, selectedCurrency: $chartCurrency)
                .padding(.bottom, 10)
            ForEach(tab.categories, id: \.self) { category in
                if let root = report.sections[category] {
                    AccountTable(category: category, root: root, preferred: report.preferredCurrency,
                                 defaults: report.defaultCollapsed, overrides: $disclosure) { path in
                        account = path
                        tab = .journal
                    }
                }
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 5) {
            ForEach(Tab.allCases) { item in
                Button { tab = item } label: {
                    HStack(spacing: 5) {
                        Image(systemName: item.icon).font(.system(size: 13, weight: .semibold))
                        Text(item.rawValue).font(.caption.weight(tab == item ? .semibold : .medium)).lineLimit(1)
                    }
                    .foregroundStyle(tab == item ? LedgerStyle.accent : LedgerStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 35)
                    .background {
                        if tab == item { RoundedRectangle(cornerRadius: 9).fill(LedgerStyle.mint) }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(LedgerPress())
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
            Button { sheet = .add } label: {
                Image(systemName: "plus").font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(LedgerStyle.chartInk)
                    .frame(width: 37, height: 37)
                    .background(LedgerStyle.pine, in: RoundedRectangle(cornerRadius: 11))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(LedgerPress())
            .disabled(!store.canWrite || store.isBusy)
            .accessibilityLabel("Add transaction")
        }
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 4)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .background(LedgerStyle.surface.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(LedgerStyle.line).frame(height: 1).allowsHitTesting(false) }
    }

    @ViewBuilder private func sheetView(_ sheet: Sheet) -> some View {
        switch sheet {
        case .add:
            if let document = store.document {
                let sourceID = store.sourceID
                TransactionForm(document: document, sample: store.isSample, account: tab == .journal ? account : nil) {
                    try await save($0, sourceID: sourceID)
                }
                .safeAreaInset(edge: .bottom) { writeStatus }
            }
        case .transaction(let tx):
            let sourceID = store.sourceID
            TransactionSheet(transaction: tx, canWrite: store.canWrite && !store.isBusy) {
                try await save($0, sourceID: sourceID)
            }
            .safeAreaInset(edge: .bottom) { writeStatus }
        case .dates:
            DateRangeSheet(initial: custom) { value in custom = value; range = .custom }
        case .notices:
            LedgerNoticesView(notices: store.document?.notices ?? [])
        case .acbAccounts:
            if let document = store.document {
                ACBAccountsSheet(document: document, initial: acbRoots.isEmpty ? LedgerACB.suggestedAccounts(in: document) : acbRoots) { selected in
                    acbOverride = selected
                    gainBasis = .acb
                    if let acbKey { UserDefaults.standard.set(selected.sorted(), forKey: acbKey) }
                }
            }
        }
    }

    @ViewBuilder private var writeStatus: some View {
        if case .stale = store.state {
            HStack(alignment: .top, spacing: 10) {
                Text("Changes are unavailable until the ledger reloads successfully. Your draft is kept open.")
                    .font(.footnote).foregroundStyle(LedgerStyle.clay)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { Task { await store.retry() } } label: {
                    Text("Retry").font(.footnote.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
                }
                .disabled(store.isBusy)
            }
            .padding(LedgerStyle.margin).background(LedgerStyle.surface)
        }
    }

    private func save(_ change: LedgerFiles.Change, sourceID: Int) async throws {
        guard sourceID == store.sourceID, store.canWrite, !store.isBusy else {
            throw LedgerFileError("The ledger is unavailable for changes. Retry loading it, then save your draft again.")
        }
        try await store.save(change)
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
