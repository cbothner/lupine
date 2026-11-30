import Foundation

enum SampleLedger {
    static func text(today: Date) -> Data {
        let cal = LedgerDates.calendar
        let month = cal.dateInterval(of: .month, for: today)!.start
        let origin = cal.date(byAdding: .month, value: -9, to: month)!
        let initial = LedgerDates.iso(origin)
        let budgetOrigin = cal.date(byAdding: .month, value: -5, to: month)!
        let budgetStart = LedgerDates.iso(budgetOrigin)
        let budgetStartMonth = LedgerYearMonth(budgetOrigin).iso
        var lines = [
            "option \"operating_currency\" \"CAD\"",
            "\(initial) custom \"acb-account\" \"Assets:Investments\"",
            "\(initial) custom \"fava-option\" \"collapse-pattern\" \"^Equity$\"",
            "\(initial) custom \"fava-extension\" \"fava_envelope\" \"{}\"",
            """
            \(budgetStart) custom "envelope" "start date" "\(budgetStartMonth)"
            \(budgetStart) custom "envelope" "months ahead" "1"
            \(budgetStart) custom "envelope" "allow negative rollover" TRUE
            \(budgetStart) custom "envelope" "budget account" "^Assets:Chequing$"
            \(budgetStart) custom "envelope" "budget account" "^Liabilities:CreditCard$"
            \(budgetStart) custom "envelope" "allocate" Expenses:Housing:Rent 2150.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate" Expenses:Housing:Utilities 100.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate" Expenses:Food:Groceries 650.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate" Expenses:Food:Dining 225.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate" Expenses:Transport 140.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate" Expenses:Health 75.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate" Expenses:Subscriptions 25.00 CAD
              repeat-until: "forever"
            \(budgetStart) custom "envelope" "allocate fill" "^Expenses:Shopping$"
              repeat-until: "forever"
            """,
            "\(initial) open Assets:Chequing CAD", "\(initial) open Assets:Savings CAD",
            "\(initial) open Assets:Investments:Brokerage VEQT", "\(initial) open Liabilities:CreditCard CAD",
            "\(initial) open Equity:OpeningBalances CAD", "\(initial) open Income:Employment CAD",
            "\(initial) open Income:Freelance CAD", "\(initial) open Income:Interest CAD",
            "\(initial) open Expenses:Housing:Rent CAD", "\(initial) open Expenses:Housing:Utilities CAD",
            "\(initial) open Expenses:Food:Groceries CAD", "\(initial) open Expenses:Food:Dining CAD",
            "\(initial) open Expenses:Transport CAD", "\(initial) open Expenses:Shopping CAD",
            "\(initial) open Expenses:Health CAD", "\(initial) open Expenses:Subscriptions CAD",
            """
            \(initial) * "Opening balances"
              Assets:Chequing  4200 CAD
              Assets:Savings  12800 CAD
              Assets:Investments:Brokerage  415 VEQT {32.40 CAD}
              Equity:OpeningBalances
            """
        ]
        func entry(_ date: Date, _ payee: String, _ description: String, _ to: String, _ from: String, _ amount: String) {
            lines.append("""
                \(LedgerDates.iso(date)) * \(Beancount.quote(payee)) \(Beancount.quote(description))
                  \(to)  \(amount) CAD
                  \(from)
                """)
        }
        for offset in 0...9 {
            let start = cal.date(byAdding: .month, value: offset, to: origin)!
            func day(_ day: Int) -> Date { LedgerDates.adding(day - 1, to: start) }
            let checking = "Assets:Chequing", card = "Liabilities:CreditCard"
            lines.append("\(LedgerDates.iso(start)) price USD \(Decimal(132 + offset % 5) / 100) CAD")
            lines.append("\(LedgerDates.iso(start)) price VEQT \(Decimal(3390 + offset * 71 + offset % 3 * 97) / 100) CAD")
            lines.append("\(LedgerDates.iso(day(16))) price VEQT \(Decimal(3420 + offset * 80 - offset % 3 * 56) / 100) CAD")
            entry(day(1), "Parkside Properties", "Monthly rent", "Expenses:Housing:Rent", checking, "2150.00")
            entry(day(3), "Compass", "Transit pass", "Expenses:Transport", card, "112.50")
            entry(day(5), "Studio North", "Payroll", checking, "Income:Employment", "3625.00")
            entry(day(6), "Hearth Market", "Groceries", "Expenses:Food:Groceries", card, "164.27")
            entry(day(8), "Small Hours", "Dinner", "Expenses:Food:Dining", card, "86.30")
            entry(day(9), "City Utilities", "Electricity", "Expenses:Housing:Utilities", checking, "94.26")
            entry(day(11), "Evergreen Co-op", "Groceries", "Expenses:Food:Groceries", card, "138.42")
            entry(day(12), "Carbon Studio", "Design invoice", checking, "Income:Freelance", "\(640 + offset * 27).00")
            entry(day(14), "Daybreak Coffee", "Coffee", "Expenses:Food:Dining", card, "17.25")
            entry(day(15), "Elm & Thread", "Jacket", "Expenses:Shopping", card, "248.00")
            entry(day(16), "West Point Pharmacy", "Prescription", "Expenses:Health", card, "54.30")
            entry(day(18), "Hearth Market", "Groceries", "Expenses:Food:Groceries", card, "177.76")
            entry(day(20), "Studio North", "Payroll", checking, "Income:Employment", "3625.00")
            entry(day(21), "Cedar Table", "Dinner", "Expenses:Food:Dining", card, "102.51")
            entry(day(22), "Credit card payment", "Transfer", card, checking, "850.00")
            entry(day(24), "Evergreen Co-op", "Groceries", "Expenses:Food:Groceries", card, "147.63")
            entry(day(24), "Openbook", "Subscription", "Expenses:Subscriptions", card, "18.99")
            entry(day(25), "Transit", "Fare", "Expenses:Transport", card, "22.80")
            entry(day(27), "Meridian", "Savings interest", "Assets:Savings", "Income:Interest", "\(38 + offset).60")
            entry(day(28), "Little Fern", "Lunch", "Expenses:Food:Dining", card, "42.53")
            if offset == 8 {
                lines.append("\(LedgerDates.iso(day(2))) balance Assets:Investments:Brokerage 415 VEQT")
            } else if offset == 9 {
                lines.append("""
                    \(LedgerDates.iso(day(1))) balance Assets:Chequing 48333.66 CAD
                    \(LedgerDates.iso(day(1))) balance Assets:Savings 13183.40 CAD
                    \(LedgerDates.iso(day(1))) balance Liabilities:CreditCard -4349.34 CAD
                    """)
            }
        }
        return Data((lines.joined(separator: "\n\n") + "\n").utf8)
    }

    static func load(_ data: Data) -> LedgerDocument {
        let parsed = Beancount.parse(data, path: "ledger.beancount")
        var document = parsed.document
        document.files = [document.root]
        LedgerBooking.finish(&document, checks: parsed.checks, method: parsed.booking)
        return document
    }
}
