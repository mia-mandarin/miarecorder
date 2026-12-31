import Accelerate
import AVFoundation
import CoreAudio
import Foundation

public struct AudioInputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String

    public init(id: AudioDeviceID, uid: String, name: String) {
        self.id = id
        self.uid = uid
        self.name = name
    }
}

public enum AudioRecorderError: LocalizedError {
    case noInputAvailable
    case invalidInputFormat
    case permissionDenied
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noInputAvailable: return "未检测到可用的麦克风设备"
        case .invalidInputFormat: return "麦克风音频格式无效"
        case .permissionDenied: return "未获得麦克风访问权限，请在系统设置 → 隐私与安全性 → 麦克风 中允许 MiaRecorder"
        case .engineStartFailed(let msg): return "无法启动录音引擎：\(msg)"
        }
    }
}

public final class AudioRecorder: ObservableObject {
    @Published public private(set) var isRecording = false
    @Published public private(set) var isPaused = false
    @Published public private(set) var isTemporarilyMuted = false
    @Published public private(set) var elapsedTime: Double = 0
    @Published public private(set) var inputLevelRMS: Float = 0
    @Published public private(set) var peakLevel: Float = 0
    @Published public private(set) var isClipping = false
    @Published public private(set) var availableDevices: [AudioInputDevice] = []
    @Published public var selectedDeviceUID: String?
    @Published public var enableMonitoring: Bool = false {
        didSet { updateMonitoringState() }
    }

    public var onPauseStateChanged: ((Bool, Double) -> Void)?

    private var engine = AVAudioEngine()
    private var monitorEngine: AVAudioEngine?
    private var monitorPlayer: AVAudioPlayerNode?
    private var audioFile: AVAudioFile?
    private var converter: StreamingAudioConverter?
    private var targetFormat: AVAudioFormat?
    private let writeQueue = DispatchQueue(label: "com.miarecorder.audiowrite", qos: .userInitiated)
    private var writtenFrames: Int64 = 0
    private let targetSampleRate: Double = 48000.0
    private var clipResetWorkItem: DispatchWorkItem?

    private var pausedFlag = false
    private var mutedFlag = false
    private var monitoringFlag = false

    public init() {
        let inputs = enumerateInputDevices()
        self.availableDevices = inputs
        if self.selectedDeviceUID == nil, let def = defaultInputDeviceUID(in: inputs) {
            self.selectedDeviceUID = def
        }
    }

    public func refreshInputDevices() {
        let inputs = enumerateInputDevices()
        let defUID = defaultInputDeviceUID(in: inputs)
        DispatchQueue.main.async {
            self.availableDevices = inputs
            if self.selectedDeviceUID == nil || !inputs.contains(where: { $0.uid == self.selectedDeviceUID }) {
                self.selectedDeviceUID = defUID ?? inputs.first?.uid
            }
        }
    }

    private func enumerateInputDevices() -> [AudioInputDevice] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize
        ) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else { return [] }

        let defaultID = defaultInputDeviceID()
        var inputs: [AudioInputDevice] = []
        for id in deviceIDs {
            if hasInputChannels(deviceID: id),
               let uid = stringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID),
               let name = stringProperty(deviceID: id, selector: kAudioObjectPropertyName) {
                inputs.append(AudioInputDevice(id: id, uid: uid, name: name))
            }
        }
        // Sort system default input device first
        if let defaultID {
            inputs.sort { a, b in
                if a.id == defaultID { return true }
                if b.id == defaultID { return false }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
        return inputs
    }

    private func defaultInputDeviceID() -> AudioDeviceID? {
        var defID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &defID
        ) == noErr, defID != 0 else {
            return nil
        }
        return defID
    }

    private func defaultInputDeviceUID(in inputs: [AudioInputDevice]) -> String? {
        guard let defID = defaultInputDeviceID() else { return inputs.first?.uid }
        return inputs.first(where: { $0.id == defID })?.uid ?? inputs.first?.uid
    }

    public static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    public func startRecording(to outputURL: URL) throws {
        stopRecording()

        let dir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let currentInputs = enumerateInputDevices()
        guard !currentInputs.isEmpty else {
            throw AudioRecorderError.noInputAvailable
        }
        let defaultID = defaultInputDeviceID()
        let selectedDevice = selectedDeviceUID.flatMap { uid in
            currentInputs.first(where: { $0.uid == uid })
        }

        // Keep the capture engine STRICTLY input-only (NEVER connect inputNode to mainMixerNode!).
        // Connecting an input-only mic (e.g. MacBook Air Microphone in=1, out=0) to mainMixerNode
        // triggers AVAudioEngine error -10875 (IsFormatSampleRateAndChannelCountValid(outputHWFormat)).
        engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if let device = selectedDevice, device.id != defaultID {
            applyInputDevice(device.id, to: inputNode)
        }

        let rawInFormat = inputNode.inputFormat(forBus: 0)
        let inputFormat = (rawInFormat.sampleRate > 0 && rawInFormat.channelCount > 0)
            ? rawInFormat
            : inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioRecorderError.invalidInputFormat
        }

        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioRecorderError.invalidInputFormat
        }

        let file = try AVAudioFile(
            forWriting: outputURL,
            settings: Self.fileSettings(sampleRate: targetSampleRate),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        guard let conv = StreamingAudioConverter(from: inputFormat, to: outFormat) else {
            throw AudioRecorderError.invalidInputFormat
        }

        writeQueue.sync {
            self.audioFile = file
            self.targetFormat = outFormat
            self.converter = conv
            self.writtenFrames = 0
            self.pausedFlag = false
            self.mutedFlag = false
            self.monitoringFlag = self.enableMonitoring
        }

        if enableMonitoring {
            startMonitorEngine(format: outFormat)
        }

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.processIncomingBuffer(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            stopMonitorEngine()
            writeQueue.sync {
                self.audioFile = nil
                self.converter = nil
                self.targetFormat = nil
            }
            throw AudioRecorderError.engineStartFailed(error.localizedDescription)
        }

        DispatchQueue.main.async {
            self.availableDevices = currentInputs
            self.isRecording = true
            self.isPaused = false
            self.isTemporarilyMuted = false
            self.elapsedTime = 0
            self.inputLevelRMS = 0
            self.peakLevel = 0
            self.isClipping = false
        }
    }

    public func togglePause() {
        guard isRecording else { return }
        let newPaused = !pausedFlag
        writeQueue.sync {
            self.pausedFlag = newPaused
        }
        let ts = currentTimestamp
        DispatchQueue.main.async {
            self.isPaused = newPaused
            if newPaused {
                self.inputLevelRMS = 0
                self.peakLevel = 0
            }
        }
        onPauseStateChanged?(newPaused, ts)
    }

    public func setTemporarilyMuted(_ muted: Bool) {
        writeQueue.sync {
            self.mutedFlag = muted
        }
        DispatchQueue.main.async {
            self.isTemporarilyMuted = muted
            if muted {
                self.inputLevelRMS = 0
                self.peakLevel = 0
            }
        }
    }

    /// Whether audio is being dropped right now. Unlike `isPaused`, which the UI observes, this is never a step behind.
    public var isCapturePaused: Bool { writeQueue.sync { pausedFlag } }

    public var currentTimestamp: Double {
        var frames: Int64 = 0
        writeQueue.sync {
            frames = self.writtenFrames
        }
        return Double(frames) / targetSampleRate
    }

    static func fileSettings(sampleRate: Double) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    /// Reads part of a recording made by this class, including one still being written: its WAV header holds no
    /// length until the file is closed, so AVAudioFile cannot open it yet.
    public static func readRecorded(from url: URL, startTime: Double, endTime: Double, sampleRate: Double = 48000) throws -> AudioBufferData {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset: UInt64 = 12
        while true {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 8), header.count == 8 else {
                throw AudioDSPError.invalidAudioFile("录音文件没有音频数据")
            }
            let bytes = [UInt8](header)
            offset += 8
            if bytes[0..<4].elementsEqual("data".utf8) { break }
            let size = UInt64(bytes[4]) | UInt64(bytes[5]) << 8 | UInt64(bytes[6]) << 16 | UInt64(bytes[7]) << 24
            offset += size + size % 2
        }
        let first = max(0, Int(startTime * sampleRate)), last = max(first, Int(endTime * sampleRate))
        try handle.seek(toOffset: offset + UInt64(first * 3))
        let data = last > first ? try handle.read(upToCount: (last - first) * 3) ?? Data() : Data()
        var samples = [Float](repeating: 0, count: data.count / 3)
        data.withUnsafeBytes { raw in
            guard !samples.isEmpty, let base = raw.bindMemory(to: vDSP_int24.self).baseAddress else { return }
            var scale: Float = 1 / 8_388_608
            vDSP_vfltsm24(base, 1, &scale, &samples, 1, vDSP_Length(samples.count))
        }
        return AudioBufferData(samples: samples, sampleRate: sampleRate)
    }

    @discardableResult
    public func stopRecording() -> Double {
        if isRecording {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        stopMonitorEngine()
        var finalDuration: Double = 0
        writeQueue.sync {
            // Write the last few milliseconds still buffered inside the converter
            if let file = self.audioFile, !self.mutedFlag, let tail = self.converter?.finish(),
               (try? file.write(from: tail)) != nil {
                self.writtenFrames += Int64(tail.frameLength)
            }
            finalDuration = Double(self.writtenFrames) / self.targetSampleRate
            self.audioFile = nil
            self.converter = nil
            self.targetFormat = nil
            self.pausedFlag = false
            self.mutedFlag = false
            self.monitoringFlag = false
        }

        DispatchQueue.main.async {
            self.isRecording = false
            self.isPaused = false
            self.isTemporarilyMuted = false
            self.inputLevelRMS = 0
            self.peakLevel = 0
            self.elapsedTime = finalDuration
        }
        return finalDuration
    }

    private func updateMonitoringState() {
        let on = enableMonitoring
        var fmt: AVAudioFormat?
        writeQueue.sync {
            self.monitoringFlag = on
            fmt = self.targetFormat
        }
        if isRecording || fmt != nil {
            if on, let format = fmt {
                startMonitorEngine(format: format)
            } else {
                stopMonitorEngine()
            }
        }
    }

    private func startMonitorEngine(format: AVAudioFormat) {
        stopMonitorEngine()
        let mEngine = AVAudioEngine()
        let mPlayer = AVAudioPlayerNode()
        mEngine.attach(mPlayer)
        mEngine.connect(mPlayer, to: mEngine.mainMixerNode, format: format)
        mEngine.mainMixerNode.outputVolume = 0.85
        do {
            try mEngine.start()
            mPlayer.play()
            self.monitorEngine = mEngine
            self.monitorPlayer = mPlayer
        } catch {
            self.monitorEngine = nil
            self.monitorPlayer = nil
        }
    }

    private func stopMonitorEngine() {
        monitorPlayer?.stop()
        if let mEngine = monitorEngine, mEngine.isRunning {
            mEngine.stop()
        }
        monitorPlayer = nil
        monitorEngine = nil
    }

    private func processIncomingBuffer(_ buffer: AVAudioPCMBuffer) {
        // Compute meter levels quickly
        var rmsVal: Float = 0
        var peakVal: Float = 0
        if let chData = buffer.floatChannelData?[0] {
            let count = Int(buffer.frameLength)
            if count > 0 {
                var sumSq: Float = 0
                for i in 0..<count {
                    let s = chData[i]
                    sumSq += s * s
                    let a = abs(s)
                    if a > peakVal { peakVal = a }
                }
                rmsVal = sqrt(sumSq / Float(count))
            }
        }

        writeQueue.async { [weak self] in
            guard let self,
                  let file = self.audioFile,
                  let conv = self.converter else { return }

            if self.pausedFlag {
                return
            }

            guard let outBuffer = conv.convert(buffer) else { return }

            // Zero out samples during pronunciation lookup so speaker bleed never enters the recording
            if self.mutedFlag, let dst = outBuffer.floatChannelData?[0] {
                dst.initialize(repeating: 0, count: Int(outBuffer.frameLength))
            }

            // Optional separate-engine headphone monitoring (completely isolated from input-only capture device)
            if self.monitoringFlag, !self.mutedFlag, let mPlayer = self.monitorPlayer, let mEngine = self.monitorEngine, mEngine.isRunning {
                mPlayer.scheduleBuffer(outBuffer, completionHandler: nil)
            }

            do {
                try file.write(from: outBuffer)
                self.writtenFrames += Int64(outBuffer.frameLength)
                let newElapsed = Double(self.writtenFrames) / self.targetSampleRate

                DispatchQueue.main.async {
                    self.elapsedTime = newElapsed
                    if !self.mutedFlag {
                        // Scale RMS nicely for visual meter
                        self.inputLevelRMS = min(1.0, rmsVal * 4.5)
                        self.peakLevel = min(1.0, peakVal)
                        if peakVal >= 0.98 {
                            self.isClipping = true
                            self.clipResetWorkItem?.cancel()
                            let item = DispatchWorkItem { [weak self] in
                                self?.isClipping = false
                            }
                            self.clipResetWorkItem = item
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
                        }
                    }
                }
            } catch {
                // Keep engine alive safely
            }
        }
    }

    // MARK: - CoreAudio Helpers

    private func applyInputDevice(_ deviceID: AudioDeviceID, to inputNode: AVAudioInputNode) {
        guard let audioUnit = inputNode.audioUnit else { return }
        var id = deviceID
        AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
    }

    private func hasInputChannels(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let bufferList = raw.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bufferList) == noErr else {
            return false
        }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let cfStr = value?.takeUnretainedValue() else {
            return nil
        }
        return cfStr as String
    }
}
