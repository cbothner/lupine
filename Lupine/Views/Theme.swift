import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum LedgerStyle {
    // Neutral, paper-and-graphite Fava-inspired palette with a Lupine purple accent and restrained semantic colors.
    static let background = adaptive(0xFFFFFF, 0x0E1013)
    static let surface = adaptive(0xF5F6F8, 0x16191E)
    static let inset = adaptive(0xECEEF2, 0x1F2329)
    static let line = adaptive(0xE1E4E9, 0x292E36)
    static let ink = adaptive(0x14171B, 0xECEFF3)
    static let muted = adaptive(0x5B6470, 0x8F98A3)
    static let faint = adaptive(0x8D96A2, 0x5E6772)

    static let accent = adaptive(0x673FA8, 0xBA95EE)
    static let accentTint = adaptive(0xF3EEF9, 0x251C36)

    static let positive = adaptive(0x266E4C, 0x67BE8F)
    static let mint = adaptive(0xE7F4ED, 0x172C21)
    static let balanceAccent = adaptive(0x16C653, 0x2EE66D)

    static let clay = adaptive(0xB1463A, 0xE28276)
    static let peach = adaptive(0xFAEAE8, 0x331D1B)

    static let plotIncome = adaptive(0x36805D, 0x67BA8E)
    static let plotExpenses = adaptive(0xC25A4D, 0xDC7E72)

    static let chartSeries: [Color] = [
        accent,
        plotIncome,
        adaptive(0xB87324, 0xE0A254),
        plotExpenses,
        adaptive(0x285B86, 0x7AB0DF),
        adaptive(0x2A7B80, 0x5BB3B8),
        adaptive(0xA64B75, 0xDA83AB),
        adaptive(0x6E7F34, 0xA4B865)
    ]

    static func chartColor(at index: Int) -> Color {
        chartSeries[index % chartSeries.count]
    }

    static let margin: CGFloat = 16
    static let readableWidth: CGFloat = 680

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        #if canImport(UIKit)
        Color(uiColor: UIColor { trait in UIColor(Color(hex: trait.userInterfaceStyle == .dark ? dark : light)) })
        #elseif canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(Color(hex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light))
        })
        #else
        Color(hex: light)
        #endif
    }
}

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

struct LedgerPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.58 : 1)
    }
}

private struct LedgerFormatKey: EnvironmentKey {
    static let defaultValue = LedgerFormat.standard
}

extension EnvironmentValues {
    var ledgerFormat: LedgerFormat {
        get { self[LedgerFormatKey.self] }
        set { self[LedgerFormatKey.self] = newValue }
    }
}

struct LedgerRule: View {
    @Environment(\.displayScale) private var scale
    var opacity: Double = 1

    var body: some View {
        Rectangle()
            .fill(LedgerStyle.line.opacity(opacity))
            .frame(height: 1 / max(1, scale))
    }
}

struct LedgerAmountText: View {
    var amount: LedgerAmount
    var showCode = true
    var signed = false
    var prominent = false
    var tint = LedgerStyle.ink
    var quiet = false
    var column = false
    var font: Font?
    @Environment(\.ledgerFormat) private var format
    @ScaledMetric(relativeTo: .caption2) private var codeWidth = 26.0

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if showCode {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    number.fixedSize()
                    code.fixedSize()
                }
            } else {
                number.fixedSize()
            }
            VStack(alignment: .trailing, spacing: 1) {
                number
                if showCode { code }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(format.amount(amount, signed: signed))
    }

    private var number: some View {
        Text(format.number(amount.number, currency: amount.currency, signed: signed))
            .font(font ?? (prominent ? .subheadline.weight(.semibold) : quiet ? .caption : .footnote.weight(.medium)))
            .monospacedDigit()
            .foregroundStyle(tint)
            .multilineTextAlignment(.trailing)
    }

    private var code: some View {
        Text(verbatim: amount.currency)
            .font(.system(.caption2, design: .monospaced).weight(.medium))
            .foregroundStyle(LedgerStyle.faint)
            .frame(minWidth: column ? codeWidth : nil, alignment: .leading)
    }
}

struct LedgerOverflowBadge: View {
    var count: Int
    var showChevron = false

    var body: some View {
        HStack(spacing: 2) {
            Text("+\(count) more")
                .font(.caption2.weight(.medium))
                .monospacedDigit()
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(LedgerStyle.faint)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(LedgerStyle.muted)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(LedgerStyle.inset, in: Capsule())
        .overlay(Capsule().strokeBorder(LedgerStyle.line.opacity(0.8), lineWidth: 0.5).allowsHitTesting(false))
        .accessibilityLabel("\(count) more currencies")
    }
}

struct LedgerAmounts: View {
    var totals: LedgerTotals
    var preferred: String?
    var showCode = false
    var prominent = false
    var signed = false
    var dividers = false
    var tint: Color = LedgerStyle.ink
    var maxLines: Int? = nil
    var showOverflowChevron = false

    var body: some View {
        let amounts = totals.amounts(preferred: preferred)
        let preview = maxLines.map { LedgerAmountPreview.make(from: amounts, maxLines: $0) }
            ?? LedgerAmountPreview(visible: amounts, hiddenCount: 0)
        VStack(alignment: .trailing, spacing: 2) {
            if amounts.isEmpty {
                if let preferred { amount(.init(number: 0, currency: preferred), code: showCode) }
                else { Text("—").font(.footnote).foregroundStyle(LedgerStyle.faint) }
            } else {
                ForEach(preview.visible, id: \.currency) { value in
                    if dividers && value.currency != preview.visible.first?.currency { LedgerRule() }
                    amount(value, code: showCode || amounts.count > 1)
                }
                if preview.isTruncated {
                    LedgerOverflowBadge(count: preview.hiddenCount, showChevron: showOverflowChevron)
                        .padding(.top, 1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func amount(_ value: LedgerAmount, code: Bool) -> some View {
        LedgerAmountText(amount: value, showCode: code, signed: signed, prominent: prominent, tint: tint, column: dividers)
    }
}

struct LedgerAccountPath: View {
    var path: String

    var body: some View {
        Text(verbatim: path.replacingOccurrences(of: ":", with: ":\u{200B}"))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: path))
    }
}

struct LedgerFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 3

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = makeRows(maxWidth: maxWidth, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * lineSpacing
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = makeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                let targetWidth = min(item.size.width, bounds.width)
                let subProposal = ProposedViewSize(width: targetWidth, height: item.size.height)
                subviews[item.index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: subProposal)
                x += targetWidth + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private func makeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let bounded = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(bounded)
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty && needed > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.items.append((index, size))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

extension LedgerPeriod {
    var activityLabel: String {
        guard let start else { return "Through \(end.ledgerDayLabel)" }
        guard start != end else { return end.ledgerDayLabel }
        let formatter = DateIntervalFormatter()
        formatter.calendar = LedgerDates.calendar
        formatter.dateTemplate = "yMMMd"
        return formatter.string(from: start, to: end)
    }
}

extension Date {
    var ledgerDayLabel: String { formatted(.dateTime.year().month(.abbreviated).day()) }
}

extension View {
    func ledgerInlineMenu() -> some View {
        #if os(macOS)
        menuStyle(.borderlessButton).menuIndicator(.hidden)
        #else
        self
        #endif
    }

    func ledgerPanel(radius: CGFloat = 11) -> some View {
        background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(LedgerStyle.line, lineWidth: 0.5).allowsHitTesting(false))
    }
}
