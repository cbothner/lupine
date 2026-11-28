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

    private struct Request: Hashable {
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
    @State private var snapshot: (Request, LedgerReport)?

    private let restoreFolder: Bool

    init(tab: Tab = .income, restoreFolder: Bool = true) {
        _tab = State(initialValue: tab)
        self.restoreFolder = restoreFolder
    }

    private var period: LedgerPeriod {
        range.period(today: range == .all ? max(today, store.document.transactions.last?.date ?? today) : today, custom: custom)
    }

    private var acbRoots: Set<String> { acbOverride ?? store.document.acb.accountRoots }
    private var acbKey: String? { store.folder.map { "ledger.acb-accounts:" + $0.standardizedFileURL.path } }

    private var request: Request {
        .init(revision: store.revision, period: period, mode: mode, account: account, basis: gainBasis, acbRoots: acbRoots)
    }

    var body: some View {
        let request = request
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header.padding(.bottom, 12)
                if snapshot?.0 == request, let report = snapshot?.1 { page(report) }
                else {
                    ProgressView().tint(LedgerStyle.accent)
                        .frame(maxWidth: .infinity, minHeight: 190)
                        .accessibilityLabel("Calculating ledger")
                }
            }
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .refreshable { await store.refresh() }
        .id(tab.rawValue + (tab == .journal ? account ?? "" : ""))
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) { tabs }
        .background(LedgerStyle.background.ignoresSafeArea())
        .foregroundStyle(LedgerStyle.ink)
        .tint(LedgerStyle.accent)
        .environment(\.ledgerFormat, store.document.presentation.format)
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
        .task { if restoreFolder { await store.restore() } }
        .task(id: request) {
            let document = store.document
            let job = Task.detached(priority: .userInitiated) {
                LedgerReports.make(document: document, period: request.period, mode: request.mode, filter: request.account,
                                   gainBasis: request.basis, acbRoots: request.acbRoots)
            }
            let report = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            if !Task.isCancelled { snapshot = (request, report) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                today = LedgerDates.calendar.startOfDay(for: .now)
                Task { await store.refresh() }
            }
        }
        .onChange(of: store.folder) { _, folder in
            account = nil
            disclosure.removeAll()
            chartCurrency = nil
            gainBasis = .lots
            acbOverride = acbKey.flatMap { UserDefaults.standard.stringArray(forKey: $0).map(Set.init) }
            if folder != nil && range == .month && !store.document.transactions.isEmpty && !store.document.transactions.contains(where: { period.includes($0.date) }) {
                range = .all
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                sourceMenu
                Spacer(minLength: 5)
                if !store.document.notices.isEmpty {
                    Button { sheet = .notices } label: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(LedgerStyle.clay)
                            .frame(width: 35, height: 38)
                    }
                    .buttonStyle(LedgerPress())
                    .accessibilityLabel("Ledger notices: \(store.document.notices.count)")
                }
                if store.isSample {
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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { periodMenu; valuation }
                VStack(alignment: .leading, spacing: 6) { periodMenu; valuation }
            }
            if tab == .journal, let account { accountChip(account) }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceMenu: some View {
        Menu {
            Button { pickingFolder = true } label: { Label("Open Folder…", systemImage: "folder") }
            if !store.isSample {
                Button { Task { await store.refresh() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                Button { store.disconnect() } label: { Label("Close Ledger", systemImage: "xmark") }
            }
            if !store.document.notices.isEmpty {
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
                    Text(store.isSample ? "Sample ledger" : store.document.root)
                        .font(.caption2).foregroundStyle(LedgerStyle.muted).lineLimit(1)
                }
                if store.isBusy { ProgressView().controlSize(.mini) }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(store.isSample ? "Sample ledger" : store.document.root)
        .accessibilityHint("Ledger files and settings")
        .disabled(store.isBusy)
    }

    private var periodMenu: some View {
        Menu {
            ForEach(LedgerRange.allCases) { value in
                Button {
                    if value == .custom {
                        if range != .custom { custom = .init(start: period.start ?? store.document.transactions.first?.date, end: period.end) }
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
                    let lots = "Lots (\(store.document.booking.method))"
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

    @ViewBuilder private func page(_ report: LedgerReport) -> some View {
        if tab == .journal {
            if report.journal.isEmpty {
                ContentUnavailableView("No transactions", systemImage: "text.alignleft")
                    .foregroundStyle(LedgerStyle.muted).padding(.top, 34)
            }
            ForEach(report.journal) { day in
                JournalDayView(day: day, showYear: !LedgerDates.calendar.isDate(day.date, equalTo: today, toGranularity: .year), filter: account) {
                    sheet = .transaction($0)
                }
                .padding(.bottom, 12)
            }
        } else {
            ReportCard(report: report, balance: tab == .balance, period: period, mode: mode, selectedCurrency: $chartCurrency)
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
            .disabled(store.isBusy)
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
            TransactionForm(document: store.document, sample: store.isSample, account: tab == .journal ? account : nil, save: store.save)
        case .transaction(let tx): TransactionSheet(transaction: tx, save: store.save)
        case .dates:
            DateRangeSheet(initial: custom) { value in custom = value; range = .custom }
        case .notices:
            LedgerNoticesView(notices: store.document.notices)
        case .acbAccounts:
            ACBAccountsSheet(document: store.document, initial: acbRoots.isEmpty ? LedgerACB.suggestedAccounts(in: store.document) : acbRoots) { selected in
                acbOverride = selected
                gainBasis = .acb
                if let acbKey { UserDefaults.standard.set(selected.sorted(), forKey: acbKey) }
            }
        }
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
