import SwiftUI

enum LedgerLoadingDelay {
    static let threshold: Duration = .milliseconds(500)
}

private struct LedgerShowLoadingKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var ledgerShowLoading: Bool {
        get { self[LedgerShowLoadingKey.self] }
        set { self[LedgerShowLoadingKey.self] = newValue }
    }
}

struct LedgerDelayedSkeleton: View {
    var layout: LedgerLoadingLayout
    @Environment(\.ledgerShowLoading) private var showLoading

    var body: some View {
        ZStack(alignment: .topLeading) {
            if showLoading {
                LedgerLoadingSkeleton(layout: layout)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: showLoading)
    }
}

struct LedgerDelayedLoading<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var visible = false

    var body: some View {
        ZStack {
            if visible {
                content
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.2), value: visible)
        .task {
            guard (try? await Task.sleep(for: LedgerLoadingDelay.threshold)) != nil, !Task.isCancelled else { return }
            visible = true
        }
    }
}

private struct LedgerDelayedFlagModifier: ViewModifier {
    let active: Bool
    let delay: Duration
    @Binding var shown: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: active) { _, isActive in
                if !isActive { shown = false }
            }
            .task(id: active) {
                guard active else { return }
                shown = false
                guard (try? await Task.sleep(for: delay)) != nil, !Task.isCancelled else { return }
                shown = true
            }
    }
}

extension View {
    func ledgerDelayedFlag(_ active: Bool, delay: Duration = LedgerLoadingDelay.threshold, into shown: Binding<Bool>) -> some View {
        modifier(LedgerDelayedFlagModifier(active: active, delay: delay, shown: shown))
    }
}

struct LedgerSaveToolbarButton: View {
    let saving: Bool
    let disabled: Bool
    let action: () -> Void
    @State private var showSpinner = false

    var body: some View {
        Group {
            if saving && showSpinner {
                ProgressView()
            } else {
                Button("Save", action: action)
                    .fontWeight(.semibold)
                    .disabled(disabled || saving)
            }
        }
        .ledgerDelayedFlag(saving, into: $showSpinner)
    }
}

enum LedgerLoadingLayout: Equatable {
    case income(includeControlBar: Bool)
    case balance(includeControlBar: Bool)
    case budget
    case journal
    case account
}

struct LedgerActivityRing: View {
    var size: CGFloat = 14
    var lineWidth: CGFloat = 1.75
    var tint: Color = LedgerStyle.accent
    var dualArc = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let period = dualArc ? 1.15 : 0.88
            let progress = reduceMotion
                ? 0.0
                : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
            let angle = progress * 360

            ZStack {
                Circle()
                    .stroke(LedgerStyle.line, lineWidth: lineWidth)

                if dualArc {
                    Circle()
                        .trim(from: 0, to: 0.24)
                        .stroke(
                            AngularGradient(
                                stops: [
                                    .init(color: LedgerStyle.plotIncome.opacity(0.08), location: 0),
                                    .init(color: LedgerStyle.plotIncome.opacity(0.65), location: 0.24)
                                ],
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(angle + 90))
                }

                Circle()
                    .trim(from: 0, to: reduceMotion ? 0.35 : (dualArc ? 0.28 : 0.32))
                    .stroke(
                        AngularGradient(
                            stops: [
                                .init(color: tint.opacity(0.12), location: 0),
                                .init(color: tint, location: reduceMotion ? 0.35 : (dualArc ? 0.28 : 0.32))
                            ],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(angle - 90))
            }
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }
}

struct LedgerColdStartCard: View {
    var title: String = "Opening ledger"
    var subtitle: String = "Reading accounts & entries"
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 12) {
            LedgerActivityRing(size: 20, lineWidth: 2.1, tint: LedgerStyle.accent, dualArc: true)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LedgerStyle.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(LedgerStyle.muted)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background(
            LedgerStyle.surface.opacity(colorScheme == .dark ? 0.72 : 0.80),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(LedgerStyle.line.opacity(colorScheme == .dark ? 0.95 : 0.85), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.08 : 0.75),
                            Color.clear
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
                .padding(0.5)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.09), radius: 18, x: 0, y: 6)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.04), radius: 3, x: 0, y: 1)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title). \(subtitle).")
    }
}

struct LedgerRefreshPill: View {
    var title: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            LedgerActivityRing(size: 13, lineWidth: 1.75, tint: LedgerStyle.accent)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(LedgerStyle.ink)
                .lineLimit(1)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .background(
            LedgerStyle.surface.opacity(colorScheme == .dark ? 0.68 : 0.78),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(LedgerStyle.line.opacity(colorScheme == .dark ? 0.95 : 0.85), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.40 : 0.09), radius: 12, x: 0, y: 4)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.20 : 0.04), radius: 2, x: 0, y: 1)
        .animation(.snappy(duration: 0.22), value: title)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

struct LedgerStatusPanel: View {
    var title: String
    var detail: String? = nil
    let store: LedgerStore
    var busy = false
    var retry = false
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    label
                    if let actionTitle, let action { actionButton(title: actionTitle, action: action) }
                    else if retry { retryButton }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    label
                    Spacer(minLength: 4)
                    if let actionTitle, let action { actionButton(title: actionTitle, action: action) }
                    else if retry { retryButton }
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: LedgerStyle.readableWidth, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(
            LedgerStyle.surface.opacity(colorScheme == .dark ? 0.82 : 0.88),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(LedgerStyle.clay.opacity(colorScheme == .dark ? 0.45 : 0.35), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.38 : 0.09), radius: 14, x: 0, y: 4)
        .accessibilityElement(children: .contain)
    }

    private var label: some View {
        HStack(alignment: .top, spacing: 9) {
            Group {
                if busy {
                    LedgerActivityRing(size: 14, lineWidth: 1.75, tint: LedgerStyle.clay)
                        .padding(.top, 2)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(LedgerStyle.clay)
                        .padding(.top, 1)
                }
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(LedgerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(LedgerStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var retryButton: some View {
        actionButton(title: "Retry") { Task { await store.retry() } }
    }

    private func actionButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(LedgerStyle.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(LedgerStyle.accentTint, in: Capsule())
                .frame(minWidth: 44, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(LedgerPress())
        .disabled(store.isBusy)
    }
}

struct LedgerLoadingSkeleton: View {
    var layout: LedgerLoadingLayout
    @ScaledMetric(relativeTo: .caption2) private var chartHeight = 96.0
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let progress: Double? = reduceMotion ? nil : shimmerProgress(at: context.date)
            skeletonBody
                .environment(\.ledgerShimmerProgress, progress)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    private func shimmerProgress(at date: Date) -> Double {
        let cycle = 1.85
        let activeWindow = 1.35
        let elapsed = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: cycle)
        let raw = min(1, max(0, elapsed / activeWindow))
        return raw * raw * (3 - 2 * raw)
    }

    @ViewBuilder private var skeletonBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch layout {
            case .income(let includeControlBar):
                if includeControlBar { controlBarSkeleton }
                statementSummarySkeleton(balance: false)
                accountSectionSkeleton(rows: [(102, 64, 1), (84, 54, 1), (68, 48, 1)], first: true)
                accountSectionSkeleton(rows: [(92, 68, 1), (76, 52, 2), (88, 58, 2), (108, 60, 1), (72, 46, 1)], first: false)
            case .balance(let includeControlBar):
                if includeControlBar { controlBarSkeleton }
                statementSummarySkeleton(balance: true)
                accountSectionSkeleton(rows: [(96, 76, 1), (82, 64, 2), (112, 70, 2), (90, 62, 1)], first: true)
                accountSectionSkeleton(rows: [(106, 62, 1), (84, 54, 1)], first: false)
            case .budget:
                budgetSummarySkeleton
                budgetSectionSkeleton(rows: [96, 118, 84, 102], first: true)
                budgetSectionSkeleton(rows: [110, 88, 94], first: false)
            case .journal:
                journalGroupSkeleton(entries: [(132, 2), (104, 2)])
                journalGroupSkeleton(entries: [(146, 2), (112, 3), (96, 2)])
                journalGroupSkeleton(entries: [(124, 2)])
            case .account:
                accountHeaderSkeleton
                LedgerRule()
                journalGroupSkeleton(entries: [(138, 2), (108, 2), (126, 2)])
                journalGroupSkeleton(entries: [(116, 2), (98, 2)])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controlBarSkeleton: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SkeletonBar(width: 88, height: 24, radius: 7)
                SkeletonBar(width: 64, height: 24, radius: 7)
                Spacer(minLength: 4)
                SkeletonBar(width: 86, height: 9, radius: 4)
            }
            .ledgerShimmer()
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.vertical, 6)
            LedgerRule()
        }
    }

    private func statementSummarySkeleton(balance: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SkeletonBar(width: balance ? 104 : 118, height: 10, radius: 4)
                    Spacer(minLength: 0)
                    SkeletonBar(width: 28, height: 10, radius: 4)
                }

                if balance {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(LedgerStyle.accent.opacity(0.32))
                                    .frame(width: 6, height: 6)
                                SkeletonBar(width: 52, height: 8, radius: 3)
                            }
                            SkeletonBar(width: 88, height: 14, radius: 4)
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 4) {
                            SkeletonBar(width: 36, height: 8, radius: 3)
                            SkeletonBar(width: 72, height: 13, radius: 4)
                        }
                        VStack(alignment: .trailing, spacing: 4) {
                            SkeletonBar(width: 48, height: 8, radius: 3)
                            SkeletonBar(width: 58, height: 13, radius: 4)
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(LedgerStyle.plotIncome.opacity(0.32))
                                    .frame(width: 6, height: 6)
                                SkeletonBar(width: 38, height: 8, radius: 3)
                            }
                            SkeletonBar(width: 74, height: 13, radius: 4)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(LedgerStyle.plotExpenses.opacity(0.32))
                                    .frame(width: 6, height: 6)
                                SkeletonBar(width: 48, height: 8, radius: 3)
                            }
                            SkeletonBar(width: 70, height: 13, radius: 4)
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 4) {
                            SkeletonBar(width: 24, height: 8, radius: 3)
                            SkeletonBar(width: 76, height: 13, radius: 4)
                        }
                    }
                }
            }
            .ledgerShimmer()

            if balance {
                balancePlotSkeleton
            } else {
                incomePlotSkeleton
            }
        }
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var incomePlotSkeleton: some View {
        let bars: [(CGFloat, CGFloat)] = [
            (0.62, 0.34), (0.48, 0.42), (0.74, 0.28), (0.56, 0.46),
            (0.82, 0.38), (0.52, 0.50), (0.68, 0.32), (0.60, 0.40),
            (0.76, 0.36), (0.54, 0.30)
        ]

        return VStack(spacing: 6) {
            ZStack {
                chartGridlines(includeZero: true)
                GeometryReader { geo in
                    let midY = geo.size.height * 0.54
                    let maxUp = midY - 6
                    let maxDown = geo.size.height - midY - 6
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(bars.indices, id: \.self) { index in
                            let item = bars[index]
                            let upH = max(6, maxUp * item.0)
                            let downH = max(5, maxDown * item.1)
                            ZStack(alignment: .top) {
                                Color.clear
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(LedgerStyle.inset)
                                    .frame(width: 8, height: upH)
                                    .offset(x: -4.5, y: midY - upH)
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(LedgerStyle.inset)
                                    .frame(width: 8, height: downH)
                                    .offset(x: 4.5, y: midY)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(.leading, 26)
                }
                .ledgerShimmer()
            }
            .frame(height: max(76, chartHeight - 14))

            HStack {
                ForEach(0..<4, id: \.self) { _ in
                    SkeletonBar(width: 24, height: 7, radius: 3)
                    Spacer(minLength: 0)
                }
                SkeletonBar(width: 24, height: 7, radius: 3)
            }
            .padding(.leading, 26)
            .ledgerShimmer()
        }
    }

    private var balancePlotSkeleton: some View {
        let normalized: [CGFloat] = [0.68, 0.64, 0.56, 0.59, 0.49, 0.43, 0.46, 0.35, 0.28, 0.22]

        return VStack(spacing: 6) {
            ZStack {
                chartGridlines(includeZero: false)
                GeometryReader { geo in
                    let left: CGFloat = 28
                    let width = max(1, geo.size.width - left - 6)
                    let height = max(1, geo.size.height - 10)
                    let points: [CGPoint] = normalized.enumerated().map { idx, yFrac in
                        let x = left + width * CGFloat(idx) / CGFloat(max(1, normalized.count - 1))
                        let y = 5 + height * yFrac
                        return CGPoint(x: x, y: y)
                    }

                    Path { path in
                        guard let first = points.first, let last = points.last else { return }
                        path.move(to: CGPoint(x: first.x, y: geo.size.height))
                        path.addLine(to: first)
                        for i in 1..<points.count {
                            let prev = points[i - 1]
                            let curr = points[i]
                            let midX = (prev.x + curr.x) / 2
                            path.addCurve(to: curr, control1: CGPoint(x: midX, y: prev.y), control2: CGPoint(x: midX, y: curr.y))
                        }
                        path.addLine(to: CGPoint(x: last.x, y: geo.size.height))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [LedgerStyle.inset.opacity(0.85), LedgerStyle.inset.opacity(0.05)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    Path { path in
                        guard let first = points.first else { return }
                        path.move(to: first)
                        for i in 1..<points.count {
                            let prev = points[i - 1]
                            let curr = points[i]
                            let midX = (prev.x + curr.x) / 2
                            path.addCurve(to: curr, control1: CGPoint(x: midX, y: prev.y), control2: CGPoint(x: midX, y: curr.y))
                        }
                    }
                    .stroke(LedgerStyle.line, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                    if let last = points.last {
                        Circle()
                            .fill(LedgerStyle.accent.opacity(0.35))
                            .frame(width: 6, height: 6)
                            .position(last)
                    }
                }
                .ledgerShimmer()
            }
            .frame(height: max(76, chartHeight - 14))

            HStack {
                ForEach(0..<4, id: \.self) { _ in
                    SkeletonBar(width: 24, height: 7, radius: 3)
                    Spacer(minLength: 0)
                }
                SkeletonBar(width: 24, height: 7, radius: 3)
            }
            .padding(.leading, 26)
            .ledgerShimmer()
        }
    }

    private func chartGridlines(includeZero: Bool) -> some View {
        VStack {
            gridRow(solid: false)
            Spacer()
            gridRow(solid: includeZero)
            Spacer()
            gridRow(solid: false)
        }
    }

    private func gridRow(solid: Bool) -> some View {
        HStack(spacing: 8) {
            SkeletonBar(width: 18, height: 7, radius: 3)
            Rectangle()
                .fill(Color.clear)
                .frame(height: 1)
                .overlay(
                    GeometryReader { geo in
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: 0.5))
                            path.addLine(to: CGPoint(x: geo.size.width, y: 0.5))
                        }
                        .stroke(
                            solid ? LedgerStyle.faint.opacity(0.35) : LedgerStyle.line.opacity(0.85),
                            style: StrokeStyle(lineWidth: solid ? 0.75 : 0.5, dash: solid ? [] : [2, 3])
                        )
                    }
                )
        }
    }

    private func accountSectionSkeleton(rows: [(CGFloat, CGFloat, Int)], first: Bool) -> some View {
        let step: CGFloat = 14
        return VStack(spacing: 0) {
            LedgerRule()
            HStack(spacing: 8) {
                SkeletonBar(width: 84, height: 11, radius: 4)
                Spacer(minLength: 0)
                SkeletonBar(width: 78, height: 11, radius: 4)
            }
            .ledgerShimmer()
            .padding(.horizontal, LedgerStyle.margin)
            .frame(height: 33)
            .background(LedgerStyle.surface)

            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                let indent = CGFloat(max(0, row.2 - 1)) * step
                if row.2 == 1 {
                    LedgerRule(opacity: 0.85)
                } else {
                    LedgerRule(opacity: 0.65)
                        .padding(.leading, LedgerStyle.margin + indent + 18)
                }

                HStack(spacing: 0) {
                    if row.2 > 1 {
                        Color.clear.frame(width: indent, height: 1)
                    }
                    Color.clear.frame(width: 18, height: 32)
                    HStack(spacing: 8) {
                        SkeletonBar(width: row.0, height: 10, radius: 4)
                        Spacer(minLength: 0)
                        SkeletonBar(width: row.1, height: 10, radius: 4)
                    }
                    .ledgerShimmer()
                }
                .padding(.horizontal, LedgerStyle.margin)
                .background(alignment: .leading) {
                    if row.2 > 1 {
                        Rectangle()
                            .fill(LedgerStyle.line.opacity(0.65))
                            .frame(width: 1 / max(1, scale))
                            .padding(.leading, LedgerStyle.margin + 6)
                    }
                }
            }
        }
        .padding(.top, first ? 6 : 10)
    }

    private var budgetSummarySkeleton: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 8) {
                SkeletonBar(width: 96, height: 11, radius: 4)
                Spacer(minLength: 4)
                SkeletonBar(width: 108, height: 20, radius: 5)
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    SkeletonBar(width: 30, height: 8, radius: 3)
                    SkeletonBar(width: 58, height: 12, radius: 4)
                }
                VStack(alignment: .leading, spacing: 4) {
                    SkeletonBar(width: 40, height: 8, radius: 3)
                    SkeletonBar(width: 68, height: 12, radius: 4)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 4) {
                    SkeletonBar(width: 48, height: 8, radius: 3)
                    SkeletonBar(width: 66, height: 12, radius: 4)
                }
            }
        }
        .ledgerShimmer()
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private func budgetSectionSkeleton(rows: [CGFloat], first: Bool) -> some View {
        VStack(spacing: 0) {
            LedgerRule()
            VStack(spacing: 6) {
                HStack {
                    SkeletonBar(width: first ? 88 : 102, height: 11, radius: 4)
                    Spacer(minLength: 4)
                    SkeletonBar(width: 64, height: 11, radius: 4)
                }
                HStack(spacing: 6) {
                    SkeletonBar(width: 46, height: 7, radius: 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    SkeletonBar(width: 46, height: 7, radius: 3)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    SkeletonBar(width: 40, height: 7, radius: 3)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    SkeletonBar(width: 42, height: 7, radius: 3)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .ledgerShimmer()
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.top, 7)
            .padding(.bottom, 6)
            .background(LedgerStyle.surface)
            LedgerRule()

            ForEach(rows.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    SkeletonBar(width: rows[index], height: 11, radius: 4)
                    HStack(spacing: 6) {
                        SkeletonBar(width: 34, height: 9, radius: 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        SkeletonBar(width: 48, height: 9, radius: 3)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        SkeletonBar(width: 44, height: 9, radius: 3)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        SkeletonBar(width: 52, height: 9, radius: 3)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .ledgerShimmer()
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 8)
                .frame(minHeight: 46, alignment: .leading)

                if index + 1 < rows.count {
                    LedgerRule(opacity: 0.7).padding(.leading, LedgerStyle.margin)
                }
            }
        }
        .padding(.top, first ? 0 : 8)
    }

    private func journalGroupSkeleton(entries: [(CGFloat, Int)]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            LedgerRule()
            HStack(spacing: 6) {
                SkeletonBar(width: 44, height: 10, radius: 3)
                SkeletonBar(width: 22, height: 9, radius: 3)
                Spacer(minLength: 0)
            }
            .ledgerShimmer()
            .padding(.horizontal, LedgerStyle.margin)
            .padding(.vertical, 6)
            .background(LedgerStyle.surface)
            LedgerRule()

            ForEach(entries.indices, id: \.self) { index in
                let entry = entries[index]
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        SkeletonBar(width: entry.0, height: 11, radius: 4)
                        Spacer(minLength: 4)
                        SkeletonBar(width: 68, height: 11, radius: 4)
                    }
                    HStack(spacing: 8) {
                        ForEach(0..<entry.1, id: \.self) { leg in
                            SkeletonBar(width: leg == 0 ? 94 : 78, height: 8, radius: 3)
                        }
                    }
                }
                .ledgerShimmer()
                .padding(.horizontal, LedgerStyle.margin)
                .padding(.vertical, 10)

                if index + 1 < entries.count {
                    LedgerRule(opacity: 0.7).padding(.leading, LedgerStyle.margin)
                }
            }
        }
    }

    private var accountHeaderSkeleton: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    SkeletonBar(width: 62, height: 10, radius: 4)
                    SkeletonBar(width: 98, height: 8, radius: 3)
                }
                Spacer(minLength: 4)
                SkeletonBar(width: 106, height: 18, radius: 4)
            }
            SkeletonBar(width: 142, height: 8, radius: 3)
        }
        .ledgerShimmer()
        .padding(.horizontal, LedgerStyle.margin)
        .padding(.vertical, 10)
        .background(LedgerStyle.surface)
    }
}

private struct SkeletonBar: View {
    var width: CGFloat
    var height: CGFloat
    var radius: CGFloat = 4

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(LedgerStyle.inset)
            .frame(width: width, height: height)
    }
}

private struct LedgerShimmerProgressKey: EnvironmentKey {
    static let defaultValue: Double? = nil
}

private extension EnvironmentValues {
    var ledgerShimmerProgress: Double? {
        get { self[LedgerShimmerProgressKey.self] }
        set { self[LedgerShimmerProgressKey.self] = newValue }
    }
}

private struct LedgerShimmerModifier: ViewModifier {
    @Environment(\.ledgerShimmerProgress) private var progress
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .compositingGroup()
            .overlay {
                if let progress {
                    let center = -0.45 + progress * 1.9
                    let highlight = colorScheme == .dark
                        ? Color(red: 0.24, green: 0.28, blue: 0.34).opacity(0.85)
                        : Color.white.opacity(0.78)

                    LinearGradient(
                        colors: [.clear, highlight, .clear],
                        startPoint: UnitPoint(x: center - 0.35, y: 0.0),
                        endPoint: UnitPoint(x: center + 0.35, y: 0.35)
                    )
                    .blendMode(.sourceAtop)
                    .allowsHitTesting(false)
                }
            }
    }
}

private extension View {
    func ledgerShimmer() -> some View {
        modifier(LedgerShimmerModifier())
    }
}

#Preview("Cold Start · Income") {
    ZStack {
        LedgerStyle.background.ignoresSafeArea()
        ScrollView {
            LedgerLoadingSkeleton(layout: .income(includeControlBar: true))
        }
        VStack {
            Spacer()
            LedgerColdStartCard()
            Spacer()
            Spacer().frame(height: 44)
        }
    }
}

#Preview("Cold Start · Balance") {
    ZStack {
        LedgerStyle.background.ignoresSafeArea()
        ScrollView {
            LedgerLoadingSkeleton(layout: .balance(includeControlBar: true))
        }
        VStack {
            Spacer()
            LedgerColdStartCard()
            Spacer()
            Spacer().frame(height: 44)
        }
    }
}

#Preview("Background Refresh Pill") {
    ZStack(alignment: .bottom) {
        LedgerStyle.background.ignoresSafeArea()
        LedgerLoadingSkeleton(layout: .journal)
        LedgerRefreshPill(title: "Updating ledger…")
            .padding(.bottom, 16)
    }
}
