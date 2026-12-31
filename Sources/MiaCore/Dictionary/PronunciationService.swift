import AVFoundation
import CoreServices
import Foundation

public struct PronunciationEntry: Equatable, Sendable {
    public let word: String
    public let language: String
    public let ipa: String?
    public let shortDefinition: String?

    public init(word: String, language: String, ipa: String?, shortDefinition: String?) {
        self.word = word
        self.language = language
        self.ipa = ipa
        self.shortDefinition = shortDefinition
    }
}

public final class PronunciationService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published public private(set) var isSpeaking = false

    private let synthesizer = AVSpeechSynthesizer()
    private var muteCallback: ((Bool) -> Void)?
    private var lastUtterance: AVSpeechUtterance?

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public static func detectLanguage(for word: String) -> String {
        BilingualText.containsCJK(word) ? "zh-CN" : "en-US"
    }

    public func lookup(word: String) -> PronunciationEntry {
        let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = Self.detectLanguage(for: cleaned)
        guard !cleaned.isEmpty else {
            return PronunciationEntry(word: cleaned, language: lang, ipa: nil, shortDefinition: nil)
        }

        let range = CFRangeMake(0, cleaned.utf16.count)
        let raw = DCSCopyTextDefinition(nil, cleaned as CFString, range)?.takeRetainedValue() as String?

        guard let raw, !raw.isEmpty else {
            return PronunciationEntry(word: cleaned, language: lang, ipa: nil, shortDefinition: nil)
        }

        let ipa = Self.extractIPA(from: raw)
        let def = Self.extractShortDefinition(from: raw, headword: cleaned)
        return PronunciationEntry(word: cleaned, language: lang, ipa: ipa, shortDefinition: def)
    }

    public func speak(word: String, language: String? = nil, rate: Float = 0.48, onMuteChanged: ((Bool) -> Void)? = nil) {
        let cleaned = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        speak([(cleaned, language ?? Self.detectLanguage(for: cleaned))], rate: rate, onMuteChanged: onMuteChanged)
    }

    /// Reads a sentence with the system voices, each part in its own language.
    public func speak(sentence: String) {
        speak(Self.languageRuns(in: sentence), rate: 0.48, onMuteChanged: nil)
    }

    private func speak(_ parts: [(text: String, language: String)], rate: Float, onMuteChanged: ((Bool) -> Void)?) {
        guard !parts.isEmpty else { return }
        lastUtterance = nil // the end of what is being cut off is no longer of interest
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        releaseMute()
        muteCallback = onMuteChanged
        onMuteChanged?(true)
        isSpeaking = true

        for part in parts {
            let utterance = AVSpeechUtterance(string: part.text)
            utterance.voice = Self.bestVoice(for: part.language)
            utterance.rate = rate
            lastUtterance = utterance
            synthesizer.speak(utterance)
        }
    }

    /// Splits mixed text so Chinese and English each get a voice that can read them.
    static func languageRuns(in text: String) -> [(text: String, language: String)] {
        var runs: [(text: String, language: String)] = []
        for ch in text {
            let isCJK = BilingualText.containsCJK(String(ch))
            let language: String? = isCJK ? "zh-CN" : ch.isLetter ? "en-US" : nil
            if let language, let last = runs.last, last.language != language {
                if last.text.contains(where: \.isLetter) {
                    runs.append((String(ch), language))
                } else {
                    runs[runs.count - 1] = (last.text + String(ch), language) // leading digits or punctuation
                }
            } else if runs.isEmpty {
                runs.append((String(ch), language ?? "en-US"))
            } else {
                runs[runs.count - 1].text.append(ch)
            }
        }
        return runs.filter { $0.text.contains { $0.isLetter || $0.isNumber } }
    }

    public func stop() {
        guard isSpeaking else { return }
        lastUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        finishSpeaking()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { if utterance === self.lastUtterance { self.finishSpeaking() } }
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { if utterance === self.lastUtterance { self.finishSpeaking() } }
    }

    private func finishSpeaking() {
        lastUtterance = nil
        isSpeaking = false
        // Small grace period so speaker tail echo dies down before unmuting mic
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if !self.isSpeaking { self.releaseMute() }
        }
    }

    private func releaseMute() {
        let callback = muteCallback
        muteCallback = nil
        callback?(false)
    }

    private static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let prefix = String(language.prefix(2))
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(prefix.lowercased())
        }
        let sorted = candidates.sorted { a, b in
            let qa = a.quality.rawValue
            let qb = b.quality.rawValue
            if qa != qb { return qa > qb }
            if a.language == language && b.language != language { return true }
            return false
        }
        return sorted.first ?? AVSpeechSynthesisVoice(language: language)
    }

    private static func extractIPA(from text: String) -> String? {
        let patterns = [
            #"\|([^|]{1,40})\|"#,
            #"/([^/\n]{1,40})/"#
        ]
        for pat in patterns {
            if let regex = try? NSRegularExpression(pattern: pat),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(match.range(at: 1), in: text) {
                let value = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    return "/\(value)/"
                }
            }
        }
        return nil
    }

    private static func extractShortDefinition(from text: String, headword: String) -> String? {
        var cleaned = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix(headword.lowercased()) {
            cleaned = String(cleaned.dropFirst(headword.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Trim overly long dictionary entries for the minimalist lookup card
        if cleaned.count > 120 {
            let idx = cleaned.index(cleaned.startIndex, offsetBy: 120)
            cleaned = String(cleaned[..<idx]) + "…"
        }
        return cleaned.isEmpty ? nil : cleaned
    }
}
