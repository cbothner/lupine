import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
#if canImport(FoundationModels)
import FoundationModels
#endif

struct ScreenshotSourceMeta: Hashable, Sendable {
    var commonPostingID: UUID
    var counterpartPostingID: UUID
    var baseAmountNegative: Bool
    var currencyExplicit: Bool
    var rawDateText: String
    var rawAmountText: String
    var rawNote: String
    var usedOCRSign: Bool
}

struct ScreenshotImportInfo: Hashable, Sendable {
    var engineLabel: String
    var usedAI: Bool
    var accountHint: String?
    var suggestedAccount: String?
    var allAmountsUnsigned: Bool
    var hasImplicitCurrency: Bool
    var defaultCurrency: String
    var statusNote: String?
}

struct ScreenshotOCRRow: Hashable, Sendable {
    var text: String
    var tokens: [String]
    var minY: CGFloat
    var maxY: CGFloat
    var midY: CGFloat
}

struct ScreenshotOCRDocument: Hashable, Sendable {
    var rows: [ScreenshotOCRRow]
    var groupedText: String
    var recognitionMode: String
}

struct ScreenshotRawCandidate: Hashable, Sendable {
    var dateText: String
    var payee: String
    var note: String
    var amountText: String
}

struct ScreenshotRawExtraction: Hashable, Sendable {
    var accountHint: String
    var transactions: [ScreenshotRawCandidate]
    var engineLabel: String
    var usedAI: Bool
    var statusNote: String?
}

struct ScreenshotParsedAmount: Hashable, Sendable {
    var unsignedNumber: Decimal
    var unsignedText: String
    var isNegative: Bool
    var currency: String
    var currencyExplicit: Bool
}

#if canImport(FoundationModels)
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
@Generable
private struct AIScreenshotTransaction {
    @Guide(description: "Exact date string copied verbatim from OCR for this transaction, e.g. 'DECEMBER 15, 2026' or '20 DEC'. If a date heading appears above a block of transactions, copy that heading's exact text.")
    var dateText: String
    @Guide(description: "Exact merchant or transaction title copied verbatim from OCR, without trailing chevrons like '>'.")
    var payee: String
    @Guide(description: "Optional subtitle line such as 'Purchase', 'Refund', or 'From: Chequing'. Empty string if none.")
    var note: String
    @Guide(description: "Exact amount text copied verbatim from OCR including any minus sign present, currency symbol, number, and currency code, e.g. '- $97.76 CAD' or '$49.44'. Do NOT add a minus sign that is not in the OCR text.")
    var amountText: String
}

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
@Generable
private struct AIScreenshotStatement {
    @Guide(description: "Account or card name shown on screen, if any. Empty string if none.")
    var accountHint: String
    @Guide(description: "Every complete transaction block in top-to-bottom order. Include purchases, refunds, credits, transfers, and credit card payments. Exclude status bars, titles, filters, and incomplete bottom fragments missing a title or full amount.")
    var transactions: [AIScreenshotTransaction]
}
#endif

enum ScreenshotImporter {
    static let importerID = "lupine.screenshot.ondevice"
    static let importerShortName = "Screenshot (On-Device)"

    static func isImageFile(_ url: URL) -> Bool {
        let ext = url.pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .image) {
            return true
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let typeID = CGImageSourceGetType(source),
              let type = UTType(typeID as String) else {
            return false
        }
        return type.conforms(to: .image)
    }

    static func defaultCounterpartAccount(in document: LedgerDocument) -> String {
        if document.accounts["Expenses:FIXME"] != nil {
            return "Expenses:FIXME"
        }
        if let existing = document.accounts.keys.sorted().first(where: { $0.uppercased().hasSuffix(":FIXME") }) {
            return existing
        }
        return "Expenses:FIXME"
    }

    static func referenceDate(for fileURL: URL, fallback: Date = .now) -> Date {
        let name = fileURL.lastPathComponent
        if let range = name.range(of: #"(20[0-9]{2})-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])"#, options: .regularExpression),
           let parsed = LedgerDates.parse(String(name[range])) {
            return parsed
        }
        return LedgerDates.calendar.startOfDay(for: fallback)
    }

    static func extract(
        file: PendingImportFile,
        document: LedgerDocument,
        decimalSeparator: String = ".",
        referenceDate: Date? = nil
    ) async throws -> LedgerImportExtractionResult {
        let refDate = referenceDate ?? Self.referenceDate(for: file.fileURL)
        let ocrDoc = try recognizeText(at: file.fileURL)
        let raw = await runStructuredExtraction(imageURL: file.fileURL, ocr: ocrDoc)
        return buildResult(
            from: raw,
            ocr: ocrDoc,
            document: document,
            decimalSeparator: decimalSeparator,
            referenceDate: refDate
        )
    }

    static func buildResult(
        from raw: ScreenshotRawExtraction,
        ocr: ScreenshotOCRDocument,
        document: LedgerDocument,
        decimalSeparator: String = ".",
        referenceDate: Date = LedgerDates.calendar.startOfDay(for: .now)
    ) -> LedgerImportExtractionResult {
        let defaultCurrency = document.operatingCurrencies.first ?? "CAD"
        let counterpart = defaultCounterpartAccount(in: document)
        let hint = raw.accountHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHint = hint.isEmpty ? inferAccountHint(from: ocr.rows) : hint
        let suggestedAccount = effectiveHint.isEmpty ? nil : suggestAccount(hint: effectiveHint, in: document, on: referenceDate)

        var items: [ImportDraftItem] = []
        var sawMinus = false
        var sawImplicitCurrency = false
        var lastParsedDate = refDateOrFallback(referenceDate)
        var emittedCountsByKey: [String: Int] = [:]
        var ocrAmountCounts: [String: Int] = [:]
        for row in ocr.rows {
            guard let rawAmt = extractAmountSubstring(from: row.text),
                  let ocrParsed = parseAmountText(rawAmt, defaultCurrency: defaultCurrency) else { continue }
            ocrAmountCounts[normalizeAmountNeedle(ocrParsed.unsignedText), default: 0] += 1
        }

        for candidate in raw.transactions {
            let payeeClean = cleanTitle(candidate.payee)
            var noteClean = cleanNote(candidate.note, accountHint: effectiveHint)
            guard !payeeClean.isEmpty || !noteClean.isEmpty else { continue }

            let reconciled = reconcileAmount(
                candidate.amountText,
                payee: payeeClean,
                ocr: ocr,
                defaultCurrency: defaultCurrency
            )
            guard let parsedAmount = reconciled.amount, parsedAmount.unsignedNumber > 0 else { continue }

            let date = parseDateText(candidate.dateText, referenceDate: refDateOrFallback(referenceDate)) ?? lastParsedDate
            lastParsedDate = date

            // Guard against the multimodal model emitting the same transaction once from OCR text
            // and again from the image, while preserving genuine repeated charges present in OCR.
            let amountKey = normalizeAmountNeedle(parsedAmount.unsignedText)
            let payeeKey = payeeClean.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            let dedupKey = "\(LedgerDates.iso(date))|\(payeeKey)|\(amountKey)|\(parsedAmount.isNegative)"
            let maxAllowed = max(1, ocrAmountCounts[amountKey] ?? 0)
            let seenSoFar = emittedCountsByKey[dedupKey, default: 0]
            if seenSoFar >= maxAllowed { continue }
            emittedCountsByKey[dedupKey] = seenSoFar + 1

            if parsedAmount.isNegative { sawMinus = true }
            if !parsedAmount.currencyExplicit { sawImplicitCurrency = true }

            if payeeClean.isEmpty && !noteClean.isEmpty {
                noteClean = noteClean.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let commonID = UUID()
            let counterpartID = UUID()
            let localizedQty = parsedAmount.unsignedText.replacingOccurrences(of: ".", with: decimalSeparator)
            let commonAcct = suggestedAccount ?? ""

            let commonPosting = ImportDraftPosting(
                id: commonID,
                account: commonAcct,
                quantity: localizedQty,
                currency: parsedAmount.currency,
                negative: parsedAmount.isNegative
            )
            let counterpartPosting = ImportDraftPosting(
                id: counterpartID,
                account: counterpart,
                quantity: localizedQty,
                currency: parsedAmount.currency,
                negative: !parsedAmount.isNegative
            )

            let isoDate = LedgerDates.iso(date)
            let signedCommon = (parsedAmount.isNegative ? "-" : "") + parsedAmount.unsignedText
            let signedCounterpart = (parsedAmount.isNegative ? "" : "-") + parsedAmount.unsignedText
            let original = LedgerImportedEntry(
                kind: "transaction",
                date: isoDate,
                flag: "*",
                payee: payeeClean.isEmpty ? nil : payeeClean,
                narration: noteClean,
                tags: [],
                meta: [],
                postings: [
                    LedgerImportedPosting(
                        account: commonAcct,
                        number: signedCommon,
                        currency: parsedAmount.currency,
                        annotation: "",
                        flag: nil,
                        meta: []
                    ),
                    LedgerImportedPosting(
                        account: counterpart,
                        number: signedCounterpart,
                        currency: parsedAmount.currency,
                        annotation: "",
                        flag: nil,
                        meta: []
                    ),
                ],
                account: nil,
                number: nil,
                currency: nil,
                comment: nil,
                isDuplicate: false,
                duplicateOf: nil,
                formatted: ""
            )

            let item = ImportDraftItem(
                id: UUID(),
                original: original,
                kind: .transaction,
                date: date,
                flag: "*",
                payee: payeeClean,
                narration: noteClean,
                tags: [],
                metaLines: [],
                metaDisplay: [],
                postings: [commonPosting, counterpartPosting],
                rawDirective: "",
                isDuplicate: false,
                duplicateOf: nil,
                isAccepted: true,
                isEdited: false,
                isImported: false,
                screenshot: ScreenshotSourceMeta(
                    commonPostingID: commonID,
                    counterpartPostingID: counterpartID,
                    baseAmountNegative: parsedAmount.isNegative,
                    currencyExplicit: parsedAmount.currencyExplicit,
                    rawDateText: candidate.dateText,
                    rawAmountText: candidate.amountText,
                    rawNote: noteClean,
                    usedOCRSign: reconciled.usedOCRSign
                )
            )
            items.append(item)
        }

        let allUnsigned = !items.isEmpty && !sawMinus
        let defaultFlip = allUnsigned && (suggestedAccount?.hasPrefix("Liabilities:") == true)
        if defaultFlip {
            for idx in items.indices {
                applySignFlip(true, to: &items[idx])
            }
        }

        markDuplicates(
            in: &items,
            commonAccount: suggestedAccount,
            document: document,
            decimalSeparator: decimalSeparator,
            respectedManualIDs: []
        )

        let note: String?
        if let rawNote = raw.statusNote, !rawNote.isEmpty {
            note = rawNote
        } else if items.isEmpty {
            note = "No complete transactions could be read from this screenshot."
        } else {
            note = nil
        }

        return LedgerImportExtractionResult(
            configPath: "On-device",
            importers: [
                LedgerImporterInfo(
                    name: importerID,
                    shortName: importerShortName,
                    matched: !items.isEmpty,
                    account: suggestedAccount,
                    date: items.first.map { LedgerDates.iso($0.date) },
                    filename: nil,
                    error: nil
                ),
            ],
            selectedImporter: importerID,
            selectedAccount: suggestedAccount,
            items: items,
            errorMessage: nil,
            errorDetails: nil,
            stderr: "",
            screenshotImport: ScreenshotImportInfo(
                engineLabel: raw.engineLabel,
                usedAI: raw.usedAI,
                accountHint: effectiveHint.isEmpty ? nil : effectiveHint,
                suggestedAccount: suggestedAccount,
                allAmountsUnsigned: allUnsigned,
                hasImplicitCurrency: sawImplicitCurrency,
                defaultCurrency: defaultCurrency,
                statusNote: note
            )
        )
    }

    static func applyCommonAccount(_ account: String, to items: inout [ImportDraftItem]) {
        for i in items.indices where !items[i].isImported {
            guard let meta = items[i].screenshot,
                  let pIndex = items[i].postings.firstIndex(where: { $0.id == meta.commonPostingID }) else { continue }
            items[i].postings[pIndex].account = account
        }
    }

    static func applySignFlip(_ flipped: Bool, to item: inout ImportDraftItem) {
        guard !item.isImported, let meta = item.screenshot else { return }
        let targetNeg = flipped ? !meta.baseAmountNegative : meta.baseAmountNegative
        if let commonIdx = item.postings.firstIndex(where: { $0.id == meta.commonPostingID }) {
            item.postings[commonIdx].negative = targetNeg
        }
        if item.postings.count == 2,
           let otherIdx = item.postings.firstIndex(where: { $0.id == meta.counterpartPostingID }),
           !item.postings[otherIdx].isAutoAmount {
            item.postings[otherIdx].negative = !targetNeg
        }
    }

    static func applyImplicitCurrency(_ currency: String, to items: inout [ImportDraftItem]) {
        guard Beancount.validCurrency(currency) else { return }
        for i in items.indices where !items[i].isImported {
            guard let meta = items[i].screenshot, !meta.currencyExplicit else { continue }
            for p in items[i].postings.indices {
                items[i].postings[p].currency = currency
            }
        }
    }

    static func markDuplicates(
        in items: inout [ImportDraftItem],
        commonAccount: String?,
        document: LedgerDocument,
        decimalSeparator: String = ".",
        respectedManualIDs: Set<UUID>
    ) {
        let acct = commonAccount?.trimmingCharacters(in: .whitespaces) ?? ""
        let filterByAccount = !acct.isEmpty && Beancount.validAccount(acct)

        // Reset duplicate flags cleanly before matching.
        for i in items.indices where !items[i].isImported {
            items[i].isDuplicate = false
            items[i].duplicateOf = nil
        }

        guard filterByAccount else {
            for i in items.indices where !items[i].isImported && !respectedManualIDs.contains(items[i].id) {
                items[i].isAccepted = true
            }
            return
        }

        var minTimestamp = Double.infinity
        var maxTimestamp = -Double.infinity
        var pendingTargets: [(itemIndex: Int, date: Date, currency: String, signedAmount: Decimal)] = []
        let calendar = LedgerDates.calendar
        let windowPad: TimeInterval = 3 * 86_400

        for i in items.indices where !items[i].isImported {
            guard let meta = items[i].screenshot,
                  let commonPosting = items[i].postings.first(where: { $0.id == meta.commonPostingID }),
                  let number = Beancount.decimal(commonPosting.quantity.replacingOccurrences(of: decimalSeparator, with: ".")) else {
                continue
            }
            let signedAmount = commonPosting.negative ? -abs(number) : abs(number)
            let targetDate = calendar.startOfDay(for: items[i].date)
            let ts = targetDate.timeIntervalSinceReferenceDate
            if ts < minTimestamp { minTimestamp = ts }
            if ts > maxTimestamp { maxTimestamp = ts }
            pendingTargets.append((i, targetDate, commonPosting.currency, signedAmount))
        }

        guard !pendingTargets.isEmpty else { return }

        // Single pass over ledger transactions using a fast timestamp window check so large ledgers stay instant.
        struct Candidate {
            let txIndex: Int
            let txDay: Date
            let tx: LedgerTransaction
            let amount: Decimal
        }
        var candidatesByCurrency: [String: [Candidate]] = [:]
        let lo = minTimestamp - windowPad
        let hi = maxTimestamp + windowPad
        for (txIdx, tx) in document.transactions.enumerated() {
            let ts = tx.date.timeIntervalSinceReferenceDate
            guard ts >= lo && ts <= hi else { continue }
            var txDay: Date?
            for p in tx.postings where p.account == acct {
                guard let u = p.units else { continue }
                let day = txDay ?? calendar.startOfDay(for: tx.date)
                txDay = day
                candidatesByCurrency[u.currency, default: []].append(Candidate(txIndex: txIdx, txDay: day, tx: tx, amount: u.number))
            }
        }

        var usedLedgerIndices: Set<Int> = []
        for target in pendingTargets {
            let i = target.itemIndex
            var bestMatch: (index: Int, score: Int, tx: LedgerTransaction)?
            if let bucket = candidatesByCurrency[target.currency] {
                for cand in bucket where !usedLedgerIndices.contains(cand.txIndex) && cand.amount == target.signedAmount {
                    guard let dayDiff = calendar.dateComponents([.day], from: cand.txDay, to: target.date).day else { continue }
                    let absDays = abs(dayDiff)
                    guard absDays <= 2 else { continue }
                    let payeeMatches = !items[i].payee.isEmpty &&
                        !cand.tx.payee.isEmpty &&
                        cand.tx.payee.localizedCaseInsensitiveContains(items[i].payee)
                    let score = absDays * 10 - (payeeMatches ? 5 : 0)
                    if bestMatch == nil || score < bestMatch!.score {
                        bestMatch = (cand.txIndex, score, cand.tx)
                    }
                }
            }

            if let match = bestMatch {
                usedLedgerIndices.insert(match.index)
                items[i].isDuplicate = true
                items[i].duplicateOf = LedgerImportDuplicateInfo(
                    date: LedgerDates.iso(match.tx.date),
                    payee: match.tx.payee,
                    narration: match.tx.narration,
                    title: match.tx.headline,
                    summary: "\(target.signedAmount) \(target.currency) in \(acct)",
                    path: match.tx.source?.path ?? "",
                    line: match.tx.source?.line ?? 0
                )
            }

            if !respectedManualIDs.contains(items[i].id) {
                items[i].isAccepted = !items[i].isDuplicate
            }
        }
    }

    // MARK: - Vision OCR

    static func recognizeText(at url: URL) throws -> ScreenshotOCRDocument {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw LedgerFileError("Could not read the image file.")
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawOrientation = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up

        do {
            let obs = try performOCR(cgImage: cgImage, orientation: rawOrientation, level: .accurate)
            return buildOCRDocument(from: obs, mode: "accurate")
        } catch {
            // Fallback to .fast if ANE / accurate recognition fails (e.g. E5RT error 13).
            let obs = try performOCR(cgImage: cgImage, orientation: rawOrientation, level: .fast)
            return buildOCRDocument(from: obs, mode: "fast")
        }
    }

    private static func performOCR(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        level: VNRequestTextRecognitionLevel
    ) throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])
        try handler.perform([request])
        return request.results ?? []
    }

    private static func buildOCRDocument(from observations: [VNRecognizedTextObservation], mode: String) -> ScreenshotOCRDocument {
        struct Token {
            var text: String
            var box: CGRect
            var midY: CGFloat { box.midY }
        }

        let tokens = observations.compactMap { obs -> Token? in
            guard let top = obs.topCandidates(1).first else { return nil }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return Token(text: trimmed, box: obs.boundingBox)
        }.sorted { a, b in
            if abs(a.midY - b.midY) > 0.005 { return a.midY > b.midY }
            return a.box.minX < b.box.minX
        }

        var rows: [ScreenshotOCRRow] = []
        var current: [Token] = []
        func flush() {
            guard !current.isEmpty else { return }
            let sorted = current.sorted { $0.box.minX < $1.box.minX }
            let texts = sorted.map(\.text)
            let minY = sorted.map(\.box.minY).min() ?? 0
            let maxY = sorted.map(\.box.maxY).max() ?? 0
            let midY = sorted.map(\.midY).reduce(0, +) / CGFloat(sorted.count)
            rows.append(ScreenshotOCRRow(
                text: texts.joined(separator: "  |  "),
                tokens: texts,
                minY: minY,
                maxY: maxY,
                midY: midY
            ))
            current = []
        }

        for token in tokens {
            if !current.isEmpty {
                let avgMidY = current.map(\.midY).reduce(0, +) / CGFloat(current.count)
                let avgH = current.map(\.box.height).reduce(0, +) / CGFloat(current.count)
                if abs(token.midY - avgMidY) <= max(0.008, avgH * 0.55) {
                    current.append(token)
                } else {
                    flush()
                    current.append(token)
                }
            } else {
                current.append(token)
            }
        }
        flush()

        var gaps: [CGFloat] = []
        for i in 1..<rows.count {
            gaps.append(max(0, rows[i - 1].minY - rows[i].maxY))
        }
        let sortedGaps = gaps.sorted()
        let medianGap = sortedGaps.isEmpty ? 0.01 : sortedGaps[sortedGaps.count / 2]
        let blockThreshold = max(0.025, medianGap * 1.8)

        var lines: [String] = []
        for (i, row) in rows.enumerated() {
            if i > 0, (rows[i - 1].minY - row.maxY) > blockThreshold {
                lines.append("")
            }
            lines.append(row.text)
        }

        return ScreenshotOCRDocument(
            rows: rows,
            groupedText: lines.joined(separator: "\n"),
            recognitionMode: mode
        )
    }

    // MARK: - Structured Extraction (FoundationModels Progressive Enhancement + OCR Fallback)

    private static func runStructuredExtraction(imageURL: URL, ocr: ScreenshotOCRDocument) async -> ScreenshotRawExtraction {
        guard !ocr.groupedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ScreenshotRawExtraction(
                accountHint: "",
                transactions: [],
                engineLabel: "On-Device OCR",
                usedAI: false,
                statusNote: "No readable text was found in this image."
            )
        }

        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                if let aiResult = try? await extractWithFoundationModels(imageURL: imageURL, ocr: ocr),
                   !aiResult.transactions.isEmpty {
                    return aiResult
                }
            }
        }
        #endif

        return parseTransactionsHeuristically(rows: ocr.rows, statusNote: aiUnavailableNote())
    }

    private static func aiUnavailableNote() -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, visionOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "On-device AI couldn’t parse this screenshot, so a best-effort OCR scan was used."
            case .unavailable(.deviceNotEligible):
                return "Apple Intelligence isn’t available on this device; using on-device OCR."
            case .unavailable(.appleIntelligenceNotEnabled):
                return "Turn on Apple Intelligence for better screenshot parsing; using on-device OCR."
            case .unavailable(.modelNotReady):
                return "Apple Intelligence model is still downloading; using on-device OCR."
            case .unavailable:
                return "Using on-device OCR (Apple Intelligence unavailable)."
            }
        }
        #endif
        return "Using on-device OCR. iOS 26+ with Apple Intelligence improves screenshot parsing."
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
    private static func extractWithFoundationModels(imageURL: URL, ocr: ScreenshotOCRDocument) async throws -> ScreenshotRawExtraction {
        let model = SystemLanguageModel.default
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *), model.capabilities.contains(.vision) {
            let session = LanguageModelSession(
                model: model,
                instructions: """
                Extract every complete transaction from this banking app screenshot using BOTH the image layout and the exact OCR text provided.
                Output each visible transaction exactly ONCE — do NOT list the same transaction twice (once from OCR text and once from the image).
                Copy dateText, payee, note, and amountText verbatim from the OCR text — do NOT reformat dates, alter spellings, or invent minus signs not present in OCR.
                Include purchases, refunds, credits, transfers, and credit card payments.
                Skip status bar times, navigation titles, filter dropdowns, and rows partially hidden behind the bottom tab bar.
                """
            )
            let response = try await session.respond(
                generating: AIScreenshotStatement.self,
                options: GenerationOptions(samplingMode: .greedy)
            ) {
                "Exact OCR text (use this for spelling, dates, and exact printed signs):\n\(ocr.groupedText)"
                Attachment(imageURL: imageURL)
            }
            return ScreenshotRawExtraction(
                accountHint: response.content.accountHint,
                transactions: response.content.transactions.map {
                    ScreenshotRawCandidate(dateText: $0.dateText, payee: $0.payee, note: $0.note, amountText: $0.amountText)
                },
                engineLabel: "Apple Intelligence (Vision + OCR)",
                usedAI: true,
                statusNote: nil
            )
        } else {
            let session = LanguageModelSession(
                model: model,
                instructions: """
                Extract every complete transaction from banking app OCR text separated into visual blocks by blank lines.
                Copy dateText, payee, note, and amountText verbatim from the text — do NOT reformat dates or strip minus signs.
                If a block is a date header followed by a transaction block, use that date header as dateText.
                Include purchases, refunds, credits, transfers, and credit card payments.
                Skip status bar times, navigation titles, filter dropdowns, and incomplete bottom fragments missing a payee or dollar amount.
                """
            )
            let response = try await session.respond(
                to: ocr.groupedText,
                generating: AIScreenshotStatement.self,
                options: GenerationOptions(samplingMode: .greedy)
            )
            return ScreenshotRawExtraction(
                accountHint: response.content.accountHint,
                transactions: response.content.transactions.map {
                    ScreenshotRawCandidate(dateText: $0.dateText, payee: $0.payee, note: $0.note, amountText: $0.amountText)
                },
                engineLabel: "Apple Intelligence (OCR)",
                usedAI: true,
                statusNote: nil
            )
        }
    }
    #endif

    // MARK: - Deterministic OCR Fallback Parser

    static func parseTransactionsHeuristically(rows: [ScreenshotOCRRow], statusNote: String? = nil) -> ScreenshotRawExtraction {
        let hint = inferAccountHint(from: rows)
        var currentHeaderDate = ""
        var candidates: [ScreenshotRawCandidate] = []

        var i = 0
        while i < rows.count {
            let row = rows[i]
            let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || isChromeNoise(trimmed) {
                i += 1
                continue
            }

            // Standalone date header line (e.g. "DECEMBER 15, 2026").
            if let dateChunk = standaloneDateString(row), extractAmountSubstring(from: trimmed) == nil {
                currentHeaderDate = dateChunk
                i += 1
                continue
            }

            // Transaction row containing an amount and a non-empty payee on the same line.
            if let amountHit = extractAmountSubstring(from: trimmed) {
                let leftSide = trimmed.replacingOccurrences(of: amountHit, with: "")
                let payee = cleanTitle(leftSide.components(separatedBy: "|").first ?? leftSide)
                if payee.isEmpty || isChromeNoise(payee) {
                    i += 1
                    continue
                }

                var txDate = currentHeaderDate
                var noteParts: [String] = []
                var j = i + 1
                while j < rows.count && j <= i + 3 {
                    let nextRow = rows[j]
                    let nextText = nextRow.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if nextText.isEmpty || isChromeNoise(nextText) {
                        j += 1
                        continue
                    }
                    if extractAmountSubstring(from: nextText) != nil {
                        break
                    }
                    if let subDate = standaloneDateString(nextRow) {
                        // Date directly below a row with no section header belongs to this row;
                        // a full-year heading after a gap belongs to the NEXT section.
                        let hasYear = subDate.range(of: #"\b20[0-9]{2}\b"#, options: .regularExpression) != nil
                        if !hasYear || currentHeaderDate.isEmpty {
                            if txDate.isEmpty {
                                txDate = subDate
                                j += 1
                                continue
                            }
                        }
                        break
                    }
                    let cleanedSub = cleanNote(nextText, accountHint: hint)
                    if !cleanedSub.isEmpty && noteParts.count < 1 {
                        noteParts.append(cleanedSub)
                    }
                    j += 1
                }

                candidates.append(ScreenshotRawCandidate(
                    dateText: txDate,
                    payee: payee,
                    note: noteParts.joined(separator: " · "),
                    amountText: amountHit
                ))
                i = j
                continue
            }

            i += 1
        }

        return ScreenshotRawExtraction(
            accountHint: hint,
            transactions: candidates,
            engineLabel: "On-Device OCR",
            usedAI: false,
            statusNote: statusNote
        )
    }

    // MARK: - Reconciliation, Dates, Amounts, and Hints

    private static func reconcileAmount(
        _ llmAmountText: String,
        payee: String,
        ocr: ScreenshotOCRDocument,
        defaultCurrency: String
    ) -> (amount: ScreenshotParsedAmount?, usedOCRSign: Bool) {
        guard var parsed = parseAmountText(llmAmountText, defaultCurrency: defaultCurrency) else {
            return (nil, false)
        }

        let needleDigits = normalizeAmountNeedle(parsed.unsignedText)
        let payeeKey = payee.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let payeeTokens = payeeKey.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count >= 3 }

        // Find the best OCR row matching this amount (and payee when amounts collide).
        var bestRow: (row: ScreenshotOCRRow, rawAmount: String, score: Int)?
        for row in ocr.rows {
            guard let rawAmt = extractAmountSubstring(from: row.text),
                  let ocrParsed = parseAmountText(rawAmt, defaultCurrency: defaultCurrency),
                  normalizeAmountNeedle(ocrParsed.unsignedText) == needleDigits else {
                continue
            }
            let rowFold = row.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            var score = 0
            for tok in payeeTokens where rowFold.contains(tok) { score += 10 }
            if !payeeKey.isEmpty && rowFold.contains(payeeKey) { score += 20 }
            if bestRow == nil || score > bestRow!.score {
                bestRow = (row, rawAmt, score)
            }
        }

        if let match = bestRow,
           let ocrParsed = parseAmountText(match.rawAmount, defaultCurrency: defaultCurrency) {
            var usedOCRSign = false
            if ocr.recognitionMode == "accurate" {
                usedOCRSign = ocrParsed.isNegative != parsed.isNegative
                parsed.isNegative = ocrParsed.isNegative
            } else if ocrParsed.isNegative && !parsed.isNegative {
                // Fast OCR can drop thin minus signs; never let an absent fast-OCR minus erase a detected one.
                parsed.isNegative = true
                usedOCRSign = true
            }
            if !parsed.currencyExplicit && ocrParsed.currencyExplicit {
                parsed.currency = ocrParsed.currency
                parsed.currencyExplicit = true
            }
            return (parsed, usedOCRSign)
        }

        return (parsed, false)
    }

    static func parseAmountText(_ raw: String, defaultCurrency: String) -> ScreenshotParsedAmount? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Normalize unicode minus/dashes and NBSP.
        text = text
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{2014}", with: "-")
            .replacingOccurrences(of: "\u{00A0}", with: " ")

        var isNegative = false
        if text.range(of: #"\(\s*(?:CA\$|US\$|C\$|[$€£])?\s*[0-9][0-9,\.\s]*\s*\)"#, options: .regularExpression) != nil {
            isNegative = true
            text = text
                .replacingOccurrences(of: "(", with: "")
                .replacingOccurrences(of: ")", with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        if text.range(of: #"^\s*[-]"#, options: .regularExpression) != nil ||
            text.range(of: #"[$€£]\s*[-]"#, options: .regularExpression) != nil ||
            text.range(of: #"\bDR\b"#, options: [.regularExpression, .caseInsensitive]) != nil ||
            text.range(of: #"[-]\s*$"#, options: .regularExpression) != nil {
            isNegative = true
        }
        if text.range(of: #"^\s*[+]"#, options: .regularExpression) != nil ||
            text.range(of: #"\bCR\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            isNegative = false
        }

        var currency = defaultCurrency
        var currencyExplicit = false
        let upper = text.uppercased()
        if upper.contains("CA$") || upper.contains("C$") {
            currency = "CAD"; currencyExplicit = true
        } else if upper.contains("US$") {
            currency = "USD"; currencyExplicit = true
        } else if upper.contains("€") {
            currency = "EUR"; currencyExplicit = true
        } else if upper.contains("£") {
            currency = "GBP"; currencyExplicit = true
        }

        if let codeRange = upper.range(of: #"(?<![A-Z])[A-Z]{3}(?![A-Z])"#, options: .regularExpression) {
            let code = String(upper[codeRange])
            let ignored: Set<String> = [
                "CR", "DR", "MIN", "MAX", "AMT", "BAL", "TAX", "FEE",
                "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
                "MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN",
            ]
            if !ignored.contains(code), Beancount.validCurrency(code) {
                currency = code
                currencyExplicit = true
            }
        }

        guard let numRange = text.range(of: #"[0-9][0-9,\.\s]*[0-9]|[0-9]+"#, options: .regularExpression) else {
            return nil
        }
        var numStr = String(text[numRange]).replacingOccurrences(of: " ", with: "")
        if numStr.contains(",") && numStr.contains(".") {
            // Whichever comes last is the decimal separator.
            if numStr.lastIndex(of: ",")! > numStr.lastIndex(of: ".")! {
                numStr = numStr.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
            } else {
                numStr = numStr.replacingOccurrences(of: ",", with: "")
            }
        } else if numStr.contains(",") {
            let parts = numStr.split(separator: ",")
            if parts.count == 2 && parts[1].count <= 2 {
                numStr = parts[0] + "." + parts[1]
            } else {
                numStr = numStr.replacingOccurrences(of: ",", with: "")
            }
        }

        guard let decimal = Decimal(string: numStr, locale: Locale(identifier: "en_US_POSIX")), decimal >= 0 else {
            return nil
        }
        let normalizedText: String
        if let dot = numStr.firstIndex(of: ".") {
            let frac = numStr[numStr.index(after: dot)...]
            normalizedText = frac.isEmpty ? String(numStr[..<dot]) : numStr
        } else {
            normalizedText = numStr
        }

        return ScreenshotParsedAmount(
            unsignedNumber: decimal,
            unsignedText: normalizedText,
            isNegative: isNegative,
            currency: currency,
            currencyExplicit: currencyExplicit
        )
    }

    static func parseDateText(_ raw: String, referenceDate: Date) -> Date? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[,\.]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !trimmed.isEmpty else { return nil }

        let cal = LedgerDates.calendar
        let refDay = cal.startOfDay(for: referenceDate)
        let refYear = cal.component(.year, from: refDay)
        let lower = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)

        if lower == "today" || lower == "aujourd'hui" || lower == "aujourdhui" {
            return refDay
        }
        if lower == "yesterday" || lower == "hier" {
            return cal.date(byAdding: .day, value: -1, to: refDay)
        }

        // ISO: YYYY-MM-DD or YYYY/MM/DD
        if let isoRange = lower.range(of: #"\b(20[0-9]{2})[-/](0?[1-9]|1[0-2])[-/](0?[1-9]|[12][0-9]|3[01])\b"#, options: .regularExpression) {
            let parts = lower[isoRange].split { $0 == "-" || $0 == "/" }.compactMap { Int($0) }
            if parts.count == 3 {
                return validDate(year: parts[0], month: parts[1], day: parts[2])
            }
        }

        let monthMap: [String: Int] = [
            "jan": 1, "january": 1, "janv": 1, "janvier": 1,
            "feb": 2, "february": 2, "fev": 2, "fevr": 2, "fevrier": 2,
            "mar": 3, "march": 3, "mars": 3,
            "apr": 4, "april": 4, "avr": 4, "avril": 4,
            "may": 5, "mai": 5,
            "jun": 6, "june": 6, "juin": 6,
            "jul": 7, "july": 7, "juil": 7, "juillet": 7,
            "aug": 8, "august": 8, "aou": 8, "aout": 8,
            "sep": 9, "sept": 9, "september": 9, "septembre": 9,
            "oct": 10, "october": 10, "octobre": 10,
            "nov": 11, "november": 11, "novembre": 11,
            "dec": 12, "december": 12, "decembre": 12,
        ]

        let words = lower.split(separator: " ").map(String.init)
        var month: Int?
        var day: Int?
        var year: Int?

        for w in words {
            if let m = monthMap[w], month == nil {
                month = m
            } else if let n = Int(w) {
                if n >= 1990 && n <= 2100, year == nil {
                    year = n
                } else if n >= 1 && n <= 31, day == nil {
                    day = n
                }
            }
        }

        if let m = month, let d = day {
            if let y = year {
                return validDate(year: y, month: m, day: d)
            }
            // No year: pick reference year, rolling back 1 year if > 1 day in the future.
            if let candidate = validDate(year: refYear, month: m, day: d) {
                let tomorrow = cal.date(byAdding: .day, value: 1, to: refDay) ?? refDay
                if candidate > tomorrow {
                    return validDate(year: refYear - 1, month: m, day: d)
                }
                return candidate
            }
            return validDate(year: refYear - 1, month: m, day: d)
        }

        // Numeric M/D/Y or D/M/Y
        if let numRange = lower.range(of: #"\b([0-9]{1,2})/([0-9]{1,2})/([0-9]{2,4})\b"#, options: .regularExpression) {
            let parts = lower[numRange].split(separator: "/").compactMap { Int($0) }
            if parts.count == 3 {
                let y = parts[2] < 100 ? 2000 + parts[2] : parts[2]
                if parts[0] > 12 { return validDate(year: y, month: parts[1], day: parts[0]) }
                if parts[1] > 12 { return validDate(year: y, month: parts[0], day: parts[1]) }
                return validDate(year: y, month: parts[0], day: parts[1])
            }
        }

        return nil
    }

    private static func validDate(year: Int, month: Int, day: Int) -> Date? {
        let comps = DateComponents(year: year, month: month, day: day)
        guard let date = LedgerDates.calendar.date(from: comps) else { return nil }
        let check = LedgerDates.calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return LedgerDates.calendar.startOfDay(for: date)
    }

    private static func refDateOrFallback(_ date: Date) -> Date {
        LedgerDates.calendar.startOfDay(for: date)
    }

    static func suggestAccount(hint: String, in document: LedgerDocument, on date: Date) -> String? {
        let hintTokens = tokenizeAccountHint(hint)
        guard !hintTokens.isEmpty else { return nil }
        let day = LedgerDates.calendar.startOfDay(for: date)

        let generic: Set<String> = ["account", "card", "bank", "my", "the", "from", "to"]
        let isCreditHint = hintTokens.contains("credit") || hintTokens.contains("visa") || hintTokens.contains("mastercard") || hintTokens.contains("amex")
        let isBankHint = hintTokens.contains("chequing") || hintTokens.contains("checking") || hintTokens.contains("savings") || hintTokens.contains("cash")

        var best: (name: String, score: Int)?
        for account in document.accounts.values where account.opened != nil && account.isOpen(on: day) {
            guard account.name.hasPrefix("Assets:") || account.name.hasPrefix("Liabilities:") else { continue }
            let acctTokens = Set(tokenizeAccountHint(account.name))
            var score = 0
            var distinctiveMatch = false
            for token in hintTokens where acctTokens.contains(token) {
                if generic.contains(token) {
                    score += 1
                } else {
                    score += 5
                    distinctiveMatch = true
                }
            }
            guard distinctiveMatch else { continue }
            if isCreditHint && account.name.hasPrefix("Liabilities:") { score += 3 }
            if isBankHint && account.name.hasPrefix("Assets:") { score += 3 }
            if best == nil || score > best!.score {
                best = (account.name, score)
            }
        }
        return best?.name
    }

    private static func tokenizeAccountHint(_ text: String) -> [String] {
        let expanded = text.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        return expanded
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 2 && $0 != "assets" && $0 != "liabilities" && $0 != "expenses" && $0 != "income" && $0 != "equity" }
    }

    private static func inferAccountHint(from rows: [ScreenshotOCRRow]) -> String {
        // Look for a filter pill near the top (e.g. "Quick filters v | Wealthsimple credit card v")
        // or a repeated subtitle across >= 2 rows (e.g. "Wealthsimple credit card").
        var counts: [String: Int] = [:]
        for row in rows.prefix(30) {
            let trimmed = cleanTitle(row.text)
            guard !trimmed.isEmpty,
                  extractAmountSubstring(from: trimmed) == nil,
                  standaloneDateString(row) == nil,
                  !isChromeNoise(trimmed) else { continue }
            let lower = trimmed.lowercased()
            if ["purchase", "refund", "payment", "deposit", "transfer", "pending", "posted"].contains(lower) { continue }
            if trimmed.count >= 4 && trimmed.count <= 48 {
                counts[trimmed, default: 0] += 1
            }
        }
        if let repeated = counts.filter({ $0.value >= 2 }).max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key.count < rhs.key.count
        }) {
            return repeated.key
        }
        return ""
    }

    private static func standaloneDateString(_ row: ScreenshotOCRRow) -> String? {
        let cleaned = row.text
            .replacingOccurrences(of: "|", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count <= 28, parseDateText(cleaned, referenceDate: .now) != nil else { return nil }
        return cleaned
    }

    private static func extractAmountSubstring(from text: String) -> String? {
        let normalized = text
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        let pattern = #"(?:[-+]\s*)?(?:CA\$|US\$|C\$|[$€£])\s*(?:[-+]\s*)?[0-9][0-9,\s]*[.,][0-9]{2}(?:\s*[A-Z]{3})?|(?:[-+]\s*)?[0-9][0-9,\s]*[.,][0-9]{2}\s*[A-Z]{3}"#
        guard let range = normalized.range(of: pattern, options: .regularExpression) else { return nil }
        return String(normalized[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeAmountNeedle(_ text: String) -> String {
        text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " ", with: "")
    }

    private static func cleanTitle(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: #"\s*(?:[>›»▾]+|\sv)\s*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanNote(_ raw: String, accountHint: String) -> String {
        let cleaned = cleanTitle(raw)
        if !accountHint.isEmpty && cleaned.caseInsensitiveCompare(accountHint) == .orderedSame {
            return ""
        }
        return cleaned
    }

    private static func isChromeNoise(_ text: String) -> Bool {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return true }
        if cleaned.range(of: #"^[0-9]{1,2}:[0-9]{2}\b"#, options: .regularExpression) != nil { return true }
        let stripped = cleaned.replacingOccurrences(of: #"[<>›»|v▾\s:;•·]+"#, with: "", options: .regularExpression)
        if stripped.isEmpty { return true }
        let lower = stripped.lowercased()
        let chromeWords: Set<String> = ["activity", "transactions", "transaction", "quickfilters", "filters", "pending", "search"]
        if chromeWords.contains(lower) { return true }
        return false
    }
}
