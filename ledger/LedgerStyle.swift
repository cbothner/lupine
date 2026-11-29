import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum LedgerStyle {
    static let background = adaptive(0xF8F7F1, 0x171C18)
    static let surface = adaptive(0xFEFDF8, 0x202821)
    static let inset = adaptive(0xEEEFE6, 0x282F27)
    static let line = adaptive(0xDDDCD1, 0x384439)
    static let ink = adaptive(0x192A22, 0xF2F2E7)
    static let muted = adaptive(0x526055, 0xB4C1B4)
    static let faint = adaptive(0x687468, 0x9FAEA0)
    static let accent = adaptive(0x235C43, 0xA4DDB4)
    static let mint = adaptive(0xDFEDE0, 0x254534)
    static let clay = adaptive(0x914832, 0xF1B292)
    static let peach = adaptive(0xF9E9DF, 0x402D24)

    static let plotIncome = adaptive(0x4D7B62, 0x8EC7A4)
    static let plotExpenses = adaptive(0xA65C45, 0xE3A488)
    static let margin: CGFloat = 20
    static let readableWidth: CGFloat = 640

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
        configuration.label.opacity(configuration.isPressed ? 0.62 : 1)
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
    var body: some View { Rectangle().fill(LedgerStyle.line).frame(height: 1) }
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
    @ScaledMetric(relativeTo: .caption2) private var codeWidth = 28.0

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if showCode {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    number.fixedSize()
                    code.fixedSize()
                }
            } else {
                number.fixedSize()
            }
            VStack(alignment: .trailing, spacing: 2) {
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
            .monospacedDigit().foregroundStyle(tint)
            .multilineTextAlignment(.trailing)
    }

    private var code: some View {
        Text(verbatim: amount.currency)
            .font(.system(.caption2, design: .monospaced).weight(.medium))
            .foregroundStyle(LedgerStyle.muted)
            .frame(minWidth: column ? codeWidth : nil, alignment: .leading)
    }
}

struct LedgerAmounts: View {
    var totals: LedgerTotals
    var preferred: String?
    var showCode = false
    var prominent = false
    var signed = false
    var dividers = false

    var body: some View {
        let amounts = totals.amounts(preferred: preferred)
        VStack(alignment: .trailing, spacing: 3) {
            if amounts.isEmpty {
                if let preferred { amount(.init(number: 0, currency: preferred), code: showCode) }
                else { Text("—").font(.footnote).foregroundStyle(LedgerStyle.muted) }
            } else {
                ForEach(amounts, id: \.currency) { value in
                    if dividers && value.currency != amounts.first?.currency { LedgerRule() }
                    amount(value, code: showCode || amounts.count > 1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func amount(_ value: LedgerAmount, code: Bool) -> some View {
        LedgerAmountText(amount: value, showCode: code, signed: signed, prominent: prominent, column: dividers)
    }
}

struct LedgerPageTitle: View {
    var title: String

    var body: some View {
        Text(verbatim: title)
            .font(.system(.largeTitle, design: .serif).weight(.medium))
            .tracking(-0.7)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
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

    func ledgerPanel(radius: CGFloat = 17) -> some View {
        background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(LedgerStyle.line, lineWidth: 1).allowsHitTesting(false))
    }
}
