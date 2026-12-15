import Foundation
import CoreGraphics
import PDFKit

/// Native PDFKit layout-preserving text extractor backing both `pdftotext` and `pdfplumber` shims.
enum LedgerPDFExtractor {
    struct Request: Decodable, Sendable {
        var path: String
        var mode: String
        var layout: Bool?
        var raw: Bool?
        var noPageBreaks: Bool?
        var firstPage: Int?
        var lastPage: Int?
        var pageIndex: Int?
        var xTolerance: Double?
        var yTolerance: Double?
    }

    struct PageMeta: Codable, Sendable {
        var pageNumber: Int
        var width: Double
        var height: Double
    }

    struct WordBox: Codable, Sendable {
        var text: String
        var x0: Double
        var top: Double
        var x1: Double
        var bottom: Double
    }

    struct CachedPage: Codable, Sendable {
        var pageNumber: Int
        var width: Double
        var height: Double
        var text: String
        var words: [WordBox]
    }

    struct CachedPDF: Codable, Sendable {
        var layoutPages: [String]
        var plainPages: [String]
        var pages: [CachedPage]
    }

    private struct Glyph {
        var text: String
        var minX: CGFloat
        var maxX: CGFloat
        var minY: CGFloat
        var maxY: CGFloat
        var midY: CGFloat { (minY + maxY) * 0.5 }
        var width: CGFloat { max(0, maxX - minX) }
        var height: CGFloat { max(1, maxY - minY) }
    }

    private struct VisualLine {
        var glyphs: [Glyph]
        var minY: CGFloat
        var maxY: CGFloat
        var midY: CGFloat { (minY + maxY) * 0.5 }
        var height: CGFloat { max(1, maxY - minY) }
    }

    /// Handles a JSON extraction request from the embedded Python bridge and returns a JSON response string.
    static func handleJSONRequest(_ json: String) -> String {
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(json.utf8))
            let url = URL(fileURLWithPath: request.path)
            guard let doc = PDFDocument(url: url) else {
                return encodeError("Could not open PDF document at \(url.lastPathComponent)")
            }

            switch request.mode {
            case "pdftotext":
                let text = extractPDFToText(
                    document: doc,
                    layout: request.layout ?? false,
                    firstPage: request.firstPage,
                    lastPage: request.lastPage,
                    noPageBreaks: request.noPageBreaks ?? false
                )
                return encodeJSON(["ok": true, "text": text])

            case "pdfplumber_open":
                var pages: [[String: Any]] = []
                for idx in 0..<doc.pageCount {
                    let bounds = doc.page(at: idx)?.bounds(for: .cropBox) ?? CGRect(x: 0, y: 0, width: 612, height: 792)
                    pages.append([
                        "pageNumber": idx + 1,
                        "width": Double(bounds.width),
                        "height": Double(bounds.height),
                    ])
                }
                return encodeJSON(["ok": true, "pages": pages])

            case "pdfplumber_page":
                let idx = request.pageIndex ?? 0
                guard idx >= 0, idx < doc.pageCount, let page = doc.page(at: idx) else {
                    return encodeError("PDF page index \(idx) out of range")
                }
                let xTol = CGFloat(request.xTolerance ?? 3.0)
                let yTol = CGFloat(request.yTolerance ?? 3.0)
                let (text, words) = extractPDFPlumberPage(page: page, xTolerance: xTol, yTolerance: yTol, layout: request.layout ?? false)
                let encodedWords = words.map { word -> [String: Any] in
                    [
                        "text": word.text,
                        "x0": word.x0,
                        "top": word.top,
                        "x1": word.x1,
                        "bottom": word.bottom,
                    ]
                }
                return encodeJSON(["ok": true, "text": text, "words": encodedWords])

            default:
                return encodeError("Unsupported PDF extraction mode: \(request.mode)")
            }
        } catch {
            return encodeError(error.localizedDescription)
        }
    }

    /// Pre-extracts a PDF file into a cache JSON payload used by the macOS process bridge.
    static func preextractCache(for url: URL) -> CachedPDF? {
        guard let doc = PDFDocument(url: url) else { return nil }
        var layoutPages: [String] = []
        var plainPages: [String] = []
        var pages: [CachedPage] = []
        for idx in 0..<doc.pageCount {
            guard let page = doc.page(at: idx) else { continue }
            let bounds = page.bounds(for: .cropBox)
            layoutPages.append(extractPageText(page: page, layout: true))
            plainPages.append(extractPageText(page: page, layout: false))
            let (text, words) = extractPDFPlumberPage(page: page, xTolerance: 3.0, yTolerance: 3.0, layout: false)
            pages.append(CachedPage(
                pageNumber: idx + 1,
                width: Double(bounds.width),
                height: Double(bounds.height),
                text: text,
                words: words
            ))
        }
        return CachedPDF(layoutPages: layoutPages, plainPages: plainPages, pages: pages)
    }

    static func extractPDFToText(
        document: PDFDocument,
        layout: Bool,
        firstPage: Int? = nil,
        lastPage: Int? = nil,
        noPageBreaks: Bool = false
    ) -> String {
        let count = document.pageCount
        guard count > 0 else { return "" }
        let start = max(0, (firstPage ?? 1) - 1)
        let end = min(count - 1, (lastPage ?? count) - 1)
        guard start <= end else { return "" }

        var pages: [String] = []
        pages.reserveCapacity(end - start + 1)
        for idx in start...end {
            if let page = document.page(at: idx) {
                pages.append(extractPageText(page: page, layout: layout))
            }
        }
        let separator = noPageBreaks ? "\n" : "\u{0C}"
        return pages.joined(separator: separator)
    }

    private static func extractPageText(page: PDFPage, layout: Bool) -> String {
        let glyphs = extractGlyphs(from: page)
        guard !glyphs.isEmpty else {
            return page.string ?? ""
        }

        let lines = clusterLines(glyphs: glyphs, yTolerance: nil)
        guard !lines.isEmpty else { return "" }

        let charWidth = estimateCharWidth(from: glyphs)
        let lineHeight = estimateLineHeight(from: lines)
        let pageLeft = lines.compactMap { $0.glyphs.first?.minX }.min() ?? 0

        var outputLines: [String] = []
        var previousMidY: CGFloat?

        for line in lines {
            if layout, let prevY = previousMidY {
                let verticalGap = prevY - line.midY
                if verticalGap > lineHeight * 1.75 {
                    let blankCount = min(3, max(1, Int(round(verticalGap / lineHeight)) - 1))
                    for _ in 0..<blankCount {
                        outputLines.append("")
                    }
                }
            }
            previousMidY = line.midY
            outputLines.append(renderLine(line, layout: layout, pageLeft: pageLeft, charWidth: charWidth))
        }

        return outputLines.joined(separator: "\n") + "\n"
    }

    private static func extractPDFPlumberPage(
        page: PDFPage,
        xTolerance: CGFloat,
        yTolerance: CGFloat,
        layout: Bool
    ) -> (String, [WordBox]) {
        let glyphs = extractGlyphs(from: page)
        guard !glyphs.isEmpty else {
            return (page.string ?? "", [])
        }
        let pageBounds = page.bounds(for: .cropBox)
        let pageTop = pageBounds.maxY
        let lines = clusterLines(glyphs: glyphs, yTolerance: yTolerance)

        if layout {
            let charWidth = estimateCharWidth(from: glyphs)
            let pageLeft = lines.compactMap { $0.glyphs.first?.minX }.min() ?? 0
            let text = lines.map { renderLine($0, layout: true, pageLeft: pageLeft, charWidth: charWidth) }.joined(separator: "\n")
            let words = buildWords(from: lines, pageTop: pageTop, xTolerance: xTolerance)
            return (text, words)
        }

        var renderedLines: [String] = []
        var words: [WordBox] = []
        for line in lines {
            let lineWords = buildWords(from: [line], pageTop: pageTop, xTolerance: xTolerance)
            words.append(contentsOf: lineWords)
            renderedLines.append(lineWords.map(\.text).joined(separator: " "))
        }
        return (renderedLines.joined(separator: "\n"), words)
    }

    private static func extractGlyphs(from page: PDFPage) -> [Glyph] {
        guard let raw = page.string, !raw.isEmpty else { return [] }
        let ns = raw as NSString
        let length = ns.length
        var glyphs: [Glyph] = []
        glyphs.reserveCapacity(length)

        var idx = 0
        while idx < length {
            let range = ns.rangeOfComposedCharacterSequence(at: idx)
            let substr = ns.substring(with: range)
            defer { idx = range.location + range.length }

            if substr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            // Strip zero-width characters that can carry zero-size boxes.
            if substr == "\u{200B}" || substr == "\u{200C}" || substr == "\u{200D}" || substr == "\u{FEFF}" {
                continue
            }

            // Use PDFSelection bounds rather than characterBounds(at:), because PDFKit's
            // characterBounds(at:) drifts by one index across synthesized newlines.
            guard let rect = page.selection(for: range)?.bounds(for: page),
                  !rect.isNull, !rect.isEmpty, rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.size.width.isFinite, rect.size.height.isFinite,
                  rect.size.width > 0.05 || rect.size.height > 0.05 else {
                continue
            }

            glyphs.append(Glyph(
                text: substr,
                minX: rect.minX,
                maxX: rect.maxX,
                minY: rect.minY,
                maxY: rect.maxY
            ))
        }
        return glyphs
    }

    private static func clusterLines(glyphs: [Glyph], yTolerance: CGFloat?) -> [VisualLine] {
        let sorted = glyphs.sorted { lhs, rhs in
            if abs(lhs.midY - rhs.midY) > 0.5 { return lhs.midY > rhs.midY }
            return lhs.minX < rhs.minX
        }

        var lines: [VisualLine] = []
        for glyph in sorted {
            var bestIndex: Int?
            var bestDistance = CGFloat.greatestFiniteMagnitude

            for i in lines.indices {
                let line = lines[i]
                let tol = yTolerance ?? max(2.0, min(glyph.height, line.height) * 0.45)
                let midDist = abs(glyph.midY - line.midY)
                let overlap = min(glyph.maxY, line.maxY) - max(glyph.minY, line.minY)
                let minHeight = min(glyph.height, line.height)
                let sameLine: Bool
                if let yTolerance {
                    sameLine = midDist <= max(1.0, yTolerance) || overlap >= minHeight * 0.5
                } else {
                    sameLine = midDist <= tol || overlap >= minHeight * 0.45
                }
                if sameLine && midDist < bestDistance {
                    bestDistance = midDist
                    bestIndex = i
                }
            }

            if let idx = bestIndex {
                lines[idx].glyphs.append(glyph)
                lines[idx].minY = min(lines[idx].minY, glyph.minY)
                lines[idx].maxY = max(lines[idx].maxY, glyph.maxY)
            } else {
                lines.append(VisualLine(glyphs: [glyph], minY: glyph.minY, maxY: glyph.maxY))
            }
        }

        for i in lines.indices {
            lines[i].glyphs.sort { lhs, rhs in
                if abs(lhs.minX - rhs.minX) > 0.01 { return lhs.minX < rhs.minX }
                return lhs.maxX < rhs.maxX
            }
            lines[i].glyphs = deduplicateOverstrikes(lines[i].glyphs)
        }

        lines.sort { $0.midY > $1.midY }
        return lines
    }

    /// Some PDFs simulate bold text by drawing the same glyph twice at nearly identical coordinates.
    private static func deduplicateOverstrikes(_ glyphs: [Glyph]) -> [Glyph] {
        guard glyphs.count > 1 else { return glyphs }
        var result: [Glyph] = []
        result.reserveCapacity(glyphs.count)
        for g in glyphs {
            if let last = result.last,
               last.text == g.text,
               abs(last.minX - g.minX) < 0.35,
               abs(last.midY - g.midY) < 0.35 {
                continue
            }
            result.append(g)
        }
        return result
    }

    private static func estimateCharWidth(from glyphs: [Glyph]) -> CGFloat {
        let widths = glyphs.map(\.width).filter { $0 > 0.5 && $0 < 25 }.sorted()
        guard !widths.isEmpty else { return 5.5 }
        let median = widths[widths.count / 2]
        return min(max(median, 3.0), 12.0)
    }

    private static func estimateLineHeight(from lines: [VisualLine]) -> CGFloat {
        guard lines.count >= 2 else {
            return lines.first?.height ?? 12.0
        }
        var deltas: [CGFloat] = []
        for i in 1..<lines.count {
            let delta = lines[i - 1].midY - lines[i].midY
            if delta > 3.0 && delta < 40.0 {
                deltas.append(delta)
            }
        }
        if !deltas.isEmpty {
            deltas.sort()
            return deltas[deltas.count / 2]
        }
        let heights = lines.map(\.height).sorted()
        return max(8.0, heights[heights.count / 2] * 1.2)
    }

    private static func renderLine(_ line: VisualLine, layout: Bool, pageLeft: CGFloat, charWidth: CGFloat) -> String {
        guard let first = line.glyphs.first else { return "" }
        var result = ""
        if layout {
            let leadingCols = max(0, Int(round((first.minX - pageLeft) / charWidth)))
            if leadingCols > 0 {
                result.append(String(repeating: " ", count: leadingCols))
            }
        }
        result.append(first.text)
        var prev = first

        for glyph in line.glyphs.dropFirst() {
            let gap = glyph.minX - prev.maxX
            let spaceThreshold = max(1.2, min(charWidth * 0.32, prev.height * 0.22))
            if gap > spaceThreshold {
                if layout {
                    let spaces = max(1, Int(round(gap / charWidth)))
                    result.append(String(repeating: " ", count: spaces))
                } else {
                    result.append(" ")
                }
            }
            result.append(glyph.text)
            prev = glyph
        }
        return result
    }

    private static func buildWords(from lines: [VisualLine], pageTop: CGFloat, xTolerance: CGFloat) -> [WordBox] {
        var words: [WordBox] = []
        for line in lines {
            guard let first = line.glyphs.first else { continue }
            var text = first.text
            var x0 = first.minX
            var x1 = first.maxX
            var minY = first.minY
            var maxY = first.maxY
            var prev = first

            for glyph in line.glyphs.dropFirst() {
                let gap = glyph.minX - prev.maxX
                if gap > xTolerance {
                    words.append(WordBox(
                        text: text,
                        x0: Double(x0),
                        top: Double(pageTop - maxY),
                        x1: Double(x1),
                        bottom: Double(pageTop - minY)
                    ))
                    text = glyph.text
                    x0 = glyph.minX
                    x1 = glyph.maxX
                    minY = glyph.minY
                    maxY = glyph.maxY
                } else {
                    text.append(glyph.text)
                    x1 = max(x1, glyph.maxX)
                    minY = min(minY, glyph.minY)
                    maxY = max(maxY, glyph.maxY)
                }
                prev = glyph
            }

            words.append(WordBox(
                text: text,
                x0: Double(x0),
                top: Double(pageTop - maxY),
                x1: Double(x1),
                bottom: Double(pageTop - minY)
            ))
        }
        return words
    }

    private static func encodeError(_ message: String) -> String {
        encodeJSON(["ok": false, "error": message])
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":\"Failed to encode JSON\"}"
        }
        return str
    }
}
