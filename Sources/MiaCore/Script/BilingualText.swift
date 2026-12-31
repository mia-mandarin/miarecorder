import Foundation

public enum BilingualText {
    public static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x20000...0x2A6DF).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJK)
    }

    /// Tokenizes bilingual Chinese + English text into normalized comparison tokens.
    /// Each CJK ideograph is its own token; contiguous ASCII/Latin alphanumerics form a lowercased word token.
    /// Pure ASCII integer tokens (0...999_999) expand to canonical spoken cardinal words so scripts like "200" / "30"
    /// align seamlessly with unformatted ASR outputs like "two hundred" / "thirty" (and "3只猫" -> ["三", "只", "猫"]).
    /// "3.5" but neither "3.", "1.2.3" nor "v3.5".
    private static let decimalRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9A-Za-z.])([0-9]{1,6})\.([0-9]{1,6})(?![0-9A-Za-z]|\.[0-9])"#
    )

    /// Writes decimals the way they are read aloud, so the "point" is recognised as part of the script.
    private static func spellOutDecimals(_ text: String, preferCJK: Bool) -> String {
        guard text.contains(".") else { return text }
        var result = text
        let range = NSRange(text.startIndex..., in: text)
        for match in decimalRegex.matches(in: text, range: range).reversed() {
            guard let whole = Range(match.range, in: text), let fraction = Range(match.range(at: 2), in: text),
                  let integer = Range(match.range(at: 1), in: text) else { continue }
            let digits = text[fraction].map(String.init).joined(separator: " ")
            result.replaceSubrange(whole, with: " \(text[integer]) \(preferCJK ? "点" : "point") \(digits) ")
        }
        return result
    }

    public static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var latinBuffer = ""
        let textHasCJK = containsCJK(text)
        let textHasLatinLetter = text.unicodeScalars.contains { sc in
            sc.isASCII && CharacterSet.letters.contains(sc)
        }
        let preferCJKNumbers = textHasCJK && !textHasLatinLetter

        func flushLatin() {
            if !latinBuffer.isEmpty {
                let cleaned = latinBuffer.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !cleaned.isEmpty {
                    if cleaned.count <= 6 && cleaned.allSatisfy({ $0.isASCII && $0.isNumber }) {
                        tokens.append(contentsOf: expandCardinalNumber(cleaned, preferCJK: preferCJKNumbers))
                    } else {
                        tokens.append(cleaned.lowercased())
                    }
                }
                latinBuffer = ""
            }
        }

        for scalar in spellOutDecimals(text, preferCJK: preferCJKNumbers).unicodeScalars {
            if isCJK(scalar) {
                flushLatin()
                tokens.append(String(scalar))
            } else if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "’" {
                let normalized = scalar == "’" ? "'" : String(scalar)
                latinBuffer.append(normalized)
            } else {
                flushLatin()
            }
        }
        flushLatin()

        return tokens
    }

    private static func expandCardinalNumber(_ digits: String, preferCJK: Bool) -> [String] {
        guard let n = Int(digits), n >= 0, n <= 999_999 else {
            return [digits.lowercased()]
        }
        if preferCJK && n <= 99 {
            let cjkDigits = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
            if n < 10 { return [cjkDigits[n]] }
            let tens = n / 10
            let ones = n % 10
            var res: [String] = []
            if tens == 1 {
                res.append("十")
            } else {
                res.append(cjkDigits[tens])
                res.append("十")
            }
            if ones > 0 { res.append(cjkDigits[ones]) }
            return res
        }
        if n == 0 { return ["zero"] }
        let onesWords = ["", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
                         "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
                         "seventeen", "eighteen", "nineteen"]
        let tensWords = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

        func expandUnder1000(_ v: Int) -> [String] {
            var out: [String] = []
            if v >= 100 {
                out.append(onesWords[v / 100])
                out.append("hundred")
            }
            let rem = v % 100
            if rem >= 20 {
                out.append(tensWords[rem / 10])
                if rem % 10 > 0 { out.append(onesWords[rem % 10]) }
            } else if rem > 0 {
                out.append(onesWords[rem])
            }
            return out
        }

        if n >= 1000 {
            var out = expandUnder1000(n / 1000)
            out.append("thousand")
            let rem = n % 1000
            if rem > 0 { out.append(contentsOf: expandUnder1000(rem)) }
            return out
        }
        return expandUnder1000(n)
    }

    /// Joins display tokens naturally (no space between adjacent CJK characters, space around Latin words).
    public static func joinTokensForDisplay(_ tokens: [String]) -> String {
        var result = ""
        for token in tokens {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }
            let prevLast = result.unicodeScalars.last
            let nextFirst = trimmed.unicodeScalars.first
            let prevIsCJK = prevLast.map(isCJK) ?? false
            let nextIsCJK = nextFirst.map(isCJK) ?? false
            let isLeadingPunct = trimmed.count == 1 && "，。！？；：、,.!?;:)]}）】」』".contains(trimmed)
            let isTrailingOpenPunct = result.count >= 1 && "([{（【「『".contains(result.last!)

            if isLeadingPunct || isTrailingOpenPunct || (prevIsCJK && nextIsCJK) {
                result += trimmed
            } else if prevIsCJK != nextIsCJK {
                result += " " + trimmed
            } else {
                result += " " + trimmed
            }
        }
        return result
    }

    /// Splits a line into clickable chunks for pronunciation lookup in the teleprompter.
    public struct DisplaySegment: Identifiable, Equatable, Sendable {
        public let id: Int
        public let text: String
        public let isLookupable: Bool
        public let isNote: Bool
        public let lookupTerm: String
    }

    public static func splitForTeleprompter(text: String, noteSpans: [TextSpan]) -> [DisplaySegment] {
        guard !text.isEmpty else { return [] }
        let chars = Array(text)
        var noteMask = Array(repeating: false, count: chars.count)
        for span in noteSpans {
            let lo = max(0, min(chars.count, span.lowerBound))
            let hi = max(lo, min(chars.count, span.upperBound))
            for i in lo..<hi {
                noteMask[i] = true
            }
        }

        var segments: [DisplaySegment] = []
        var nextId = 0
        var i = 0

        while i < chars.count {
            let isNote = noteMask[i]
            if isNote {
                var j = i
                while j < chars.count && noteMask[j] { j += 1 }
                let str = String(chars[i..<j])
                segments.append(DisplaySegment(id: nextId, text: str, isLookupable: false, isNote: true, lookupTerm: ""))
                nextId += 1
                i = j
                continue
            }

            let ch = chars[i]
            if let scalar = ch.unicodeScalars.first, isCJK(scalar) {
                // Group up to 2-character runs? Single CJK characters let learners tap exact character;
                // Wait: grouping contiguous CJK characters up to phrase boundaries is nice,
                // or keeping 1-2 chars. Using 1 CJK char per tap or full word? Better: keep punctuation separate,
                // group contiguous CJK runs up to 4 chars OR single char. Let's group contiguous CJK runs
                // unless separated by punctuation/space so UI feels clean, and allow clicking any word/phrase.
                var j = i
                while j < chars.count && !noteMask[j] && (chars[j].unicodeScalars.first.map(isCJK) ?? false) {
                    j += 1
                }
                let str = String(chars[i..<j])
                segments.append(DisplaySegment(id: nextId, text: str, isLookupable: true, isNote: false, lookupTerm: str))
                nextId += 1
                i = j
            } else if ch.isLetter || ch.isNumber {
                var j = i
                while j < chars.count && !noteMask[j] && (chars[j].isLetter || chars[j].isNumber || chars[j] == "'" || chars[j] == "’" || chars[j] == "-") {
                    if let sc = chars[j].unicodeScalars.first, isCJK(sc) { break }
                    j += 1
                }
                let str = String(chars[i..<j])
                let clean = str.trimmingCharacters(in: CharacterSet(charactersIn: "'-’"))
                segments.append(DisplaySegment(id: nextId, text: str, isLookupable: !clean.isEmpty, isNote: false, lookupTerm: clean))
                nextId += 1
                i = j
            } else {
                var j = i
                while j < chars.count && !noteMask[j] {
                    let c = chars[j]
                    if (c.unicodeScalars.first.map(isCJK) ?? false) || c.isLetter || c.isNumber {
                        break
                    }
                    j += 1
                }
                let str = String(chars[i..<j])
                segments.append(DisplaySegment(id: nextId, text: str, isLookupable: false, isNote: false, lookupTerm: ""))
                nextId += 1
                i = j
            }
        }
        return segments
    }
}
