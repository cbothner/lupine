import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum LedgerStyle {
    static let background = adaptive(0xF4F6F1, 0x121914)
    static let surface = adaptive(0xFEFFFC, 0x1B251F)
    static let inset = adaptive(0xEDF0E9, 0x252F28)
    static let line = adaptive(0xE1E7DE, 0x303D34)
    static let ink = adaptive(0x182922, 0xEEF5EB)
    static let muted = adaptive(0x53655A, 0xACBCAD)
    static let faint = adaptive(0x687C70, 0x8B9F92)
    static let accent = adaptive(0x206149, 0x9EE4BC)
    static let mint = adaptive(0xDCEEE0, 0x254534)
    static let clay = adaptive(0x955236, 0xF1B292)
    static let peach = adaptive(0xF9E9DF, 0x402D24)

    static let pine = Color(hex: 0x102C23)
    static let pineLight = Color(hex: 0x1C4132)
    static let chartText = Color(hex: 0xC7DCD0)
    static let chartInk = Color(hex: 0xF4FFF6)
    static let chartMint = Color(hex: 0x9DE5B7)
    static let chartPeach = Color(hex: 0xF3B498)
    static let margin: CGFloat = 18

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

struct LedgerMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11).fill(LedgerStyle.mint)
            Canvas { context, _ in
                var outline = Path()
                outline.move(to: CGPoint(x: 11, y: 9))
                outline.addLine(to: CGPoint(x: 23, y: 9))
                outline.addQuadCurve(to: CGPoint(x: 25, y: 11), control: CGPoint(x: 25, y: 9))
                outline.addLine(to: CGPoint(x: 25, y: 25))
                outline.addQuadCurve(to: CGPoint(x: 23, y: 27), control: CGPoint(x: 25, y: 27))
                outline.addLine(to: CGPoint(x: 11, y: 27))
                outline.addQuadCurve(to: CGPoint(x: 9, y: 25), control: CGPoint(x: 9, y: 27))
                outline.addLine(to: CGPoint(x: 9, y: 11))
                outline.addQuadCurve(to: CGPoint(x: 11, y: 9), control: CGPoint(x: 9, y: 9))
                outline.closeSubpath()
                context.stroke(outline, with: .color(LedgerStyle.accent), style: StrokeStyle(lineWidth: 1.35, lineJoin: .round))
                var grid = Path()
                for y in [14.0, 18, 22] {
                    grid.move(to: CGPoint(x: 13, y: y))
                    grid.addLine(to: CGPoint(x: 15, y: y))
                    grid.move(to: CGPoint(x: 18, y: y))
                    grid.addLine(to: CGPoint(x: 21, y: y))
                }
                context.stroke(grid, with: .color(LedgerStyle.accent), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            }
        }
        .frame(width: 35, height: 35)
        .accessibilityHidden(true)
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
    @Environment(\.ledgerFormat) private var format

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(format.number(amount.number, currency: amount.currency, signed: signed))
                .font(prominent ? .subheadline.weight(.semibold) : quiet ? .caption : .footnote.weight(.medium))
                .monospacedDigit().foregroundStyle(tint).layoutPriority(1)
            if showCode {
                Text(verbatim: amount.currency)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(LedgerStyle.muted)
                    .frame(minWidth: column ? 29 : nil, alignment: .leading)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.72)
        .accessibilityLabel(format.amount(amount, signed: signed))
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

extension View {
    func ledgerPanel(radius: CGFloat = 17) -> some View {
        background(LedgerStyle.surface, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(LedgerStyle.line, lineWidth: 1).allowsHitTesting(false))
    }
}
