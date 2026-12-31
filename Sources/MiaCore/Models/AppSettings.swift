import Foundation

public final class AppSettings {
    public static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let treatBracketsAsNotes = "treatBracketsAsNotes"
        static let keepsLinesWhole = "keepsLinesWhole"
        static let preferredInputDeviceUID = "preferredInputDeviceUID"
        static let enableHeadphoneMonitoring = "enableHeadphoneMonitoring"
        static let narratorVoice = "narratorVoice"
        static let repeatsDemo = "repeatsDemo"
        static let demoRepeatCount = "demoRepeatCount"
        static let teleprompterFontSize = "teleprompterFontSize"
        static let defaultExportFormat = "defaultExportFormat"
        static let includeSRTByDefault = "includeSRTByDefault"
    }

    public init() {}

    public var treatBracketsAsNotes: Bool {
        get { defaults.object(forKey: Keys.treatBracketsAsNotes) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.treatBracketsAsNotes) }
    }

    public var keepsLinesWhole: Bool {
        get { defaults.bool(forKey: Keys.keepsLinesWhole) }
        set { defaults.set(newValue, forKey: Keys.keepsLinesWhole) }
    }

    public var preferredInputDeviceUID: String? {
        get { defaults.string(forKey: Keys.preferredInputDeviceUID) }
        set { defaults.set(newValue, forKey: Keys.preferredInputDeviceUID) }
    }

    public var enableHeadphoneMonitoring: Bool {
        get { defaults.bool(forKey: Keys.enableHeadphoneMonitoring) }
        set { defaults.set(newValue, forKey: Keys.enableHeadphoneMonitoring) }
    }

    public var narratorVoice: NarratorVoice {
        get { defaults.string(forKey: Keys.narratorVoice).flatMap(NarratorVoice.init) ?? .female }
        set { defaults.set(newValue.rawValue, forKey: Keys.narratorVoice) }
    }

    public var repeatsDemo: Bool {
        get { defaults.bool(forKey: Keys.repeatsDemo) }
        set { defaults.set(newValue, forKey: Keys.repeatsDemo) }
    }

    public static let demoRepeatCounts = 2...10

    public var demoRepeatCount: Int {
        get { defaults.object(forKey: Keys.demoRepeatCount) as? Int ?? 3 }
        set { defaults.set(newValue, forKey: Keys.demoRepeatCount) }
    }

    public var teleprompterFontSize: Double {
        get {
            let val = defaults.double(forKey: Keys.teleprompterFontSize)
            return val > 10 ? val : 36.0
        }
        set { defaults.set(min(64, max(20, newValue)), forKey: Keys.teleprompterFontSize) }
    }

    public var defaultExportFormat: ExportFormat {
        get {
            guard let raw = defaults.string(forKey: Keys.defaultExportFormat),
                  let fmt = ExportFormat(rawValue: raw) else { return .wav }
            return fmt
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.defaultExportFormat) }
    }

    public var includeSRTByDefault: Bool {
        get { defaults.object(forKey: Keys.includeSRTByDefault) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.includeSRTByDefault) }
    }
}
