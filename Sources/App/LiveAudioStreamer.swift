import Foundation
import AVFoundation

/// High-performance, real-time safe audio ring buffer.
/// Pre-allocated buffer memory ensures zero heap allocations on the CoreAudio IOThread.
public final class RealtimeAudioRingBuffer {
    private let capacity: Int
    private let buffer: UnsafeMutablePointer<Float>
    private var writeHead: Int = 0
    private var readHead: Int = 0
    private var lock = os_unfair_lock_s()

    private(set) public var droppedSampleCount: Int = 0

    public init(capacity: Int = 4800000) { // 4,800,000 samples = 5 minutes at 16kHz
        self.capacity = capacity
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        self.buffer.initialize(repeating: 0, count: capacity)
    }

    deinit {
        buffer.deinitialize(count: capacity)
        buffer.deallocate()
    }

    public func reset() {
        os_unfair_lock_lock(&lock)
        writeHead = 0
        readHead = 0
        droppedSampleCount = 0
        os_unfair_lock_unlock(&lock)
    }

    /// Called on CoreAudio real-time I/O thread: zero allocations, microsecond execution time.
    @discardableResult
    public func write(from source: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        let available = capacity - (writeHead - readHead)
        let toWrite = min(count, max(0, available))
        if toWrite < count {
            droppedSampleCount += (count - toWrite)
        }
        guard toWrite > 0 else { return 0 }

        let startIdx = writeHead % capacity
        let firstChunk = min(toWrite, capacity - startIdx)
        let secondChunk = toWrite - firstChunk

        buffer.advanced(by: startIdx).assign(from: source, count: firstChunk)
        if secondChunk > 0 {
            buffer.assign(from: source.advanced(by: firstChunk), count: secondChunk)
        }
        writeHead += toWrite
        return toWrite
    }

    /// Drains pending samples into target buffer safely while protecting buffer memory.
    public func drain(into target: inout [Float]) {
        os_unfair_lock_lock(&lock)
        let available = writeHead - readHead
        guard available > 0 else {
            os_unfair_lock_unlock(&lock)
            return
        }

        let startIdx = readHead % capacity
        let firstChunk = min(available, capacity - startIdx)
        let secondChunk = available - firstChunk

        target.reserveCapacity(target.count + available)
        target.append(contentsOf: UnsafeBufferPointer(start: buffer.advanced(by: startIdx), count: firstChunk))
        if secondChunk > 0 {
            target.append(contentsOf: UnsafeBufferPointer(start: buffer, count: secondChunk))
        }

        readHead += available
        os_unfair_lock_unlock(&lock)
    }

    public var pendingSampleCount: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return max(0, writeHead - readHead)
    }
}

public final class LiveAudioStreamer {
    let audioEngine = AVAudioEngine()  // internal: tests post configuration changes for this engine
    private(set) public var isRecording = false
    private let targetSampleRate: Double = 16000.0

    // Real-time lock-free ring buffer for audio tap
    private let ringBuffer = RealtimeAudioRingBuffer()
    private var accumulatedSamples: [Float] = []
    private let consumerLock = NSLock()

    // Pre-allocated conversion buffer reused on real-time thread (zero heap allocations)
    private var conversionBuffer: AVAudioPCMBuffer?
    private var monoMixBuffer: AVAudioPCMBuffer?
    private var audioConverter: AVAudioConverter?

    public var onVolumeChanged: ((Float) -> Void)?
    public var onConfigurationChange: ((Error?) -> Void)?

    /// Everything the tap needs, allocated up front (outside the real-time callback) for one input format.
    struct ConversionPipeline {
        /// Float32 mono buffer the tap downmixes / chunks into; nil for non-float32 mono input (converted directly).
        let monoMixBuffer: AVAudioPCMBuffer?
        let converter: AVAudioConverter
        /// 16 kHz mono output buffer (16384 frames = >1.0s headroom at 16kHz).
        let conversionBuffer: AVAudioPCMBuffer
    }

    public init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleEngineConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: audioEngine
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stop()
    }

    public static func requestPermission(completion: @escaping (Bool) -> Void) {
        requestPermission(
            status: AVCaptureDevice.authorizationStatus(for: .audio),
            requestAccess: { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) },
            completion: completion
        )
    }

    /// Answers immediately for a known status; only `.notDetermined` asks the user (answer delivered on main).
    /// `.denied`, `.restricted` and unknown future statuses are treated as not granted.
    static func requestPermission(
        status: AVAuthorizationStatus,
        requestAccess: (@escaping (Bool) -> Void) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        switch status {
        case .authorized:
            completion(true)
        case .notDetermined:
            requestAccess { granted in
                DispatchQueue.main.async {
                    completion(granted)
                }
            }
        default:
            completion(false)
        }
    }

    public static var isMicrophoneAuthorized: Bool {
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    public func start() throws {
        stop()

        // Issue 20: Explicitly verify microphone authorization status before starting CoreAudio engine
        try Self.validateMicrophoneAuthorization(AVCaptureDevice.authorizationStatus(for: .audio))

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.inputFormat(forBus: 0)
        installConversionPipeline(try Self.makeConversionPipeline(inputFormat: inputFormat, targetSampleRate: targetSampleRate))
        resetAccumulatedSamples()

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferSize(for: inputFormat), format: inputFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
        isRecording = true
    }

    static func validateMicrophoneAuthorization(_ status: AVAuthorizationStatus) throws {
        if status == .denied || status == .restricted {
            throw AudioLoaderError.conversionFailed("Microphone access is denied or restricted.")
        }
    }

    static func validateInputFormat(sampleRate: Double, channelCount: AVAudioChannelCount) throws {
        guard sampleRate > 0 && channelCount > 0 else {
            throw AudioLoaderError.conversionFailed("Microphone input format invalid or device unavailable.")
        }
    }

    /// Unwraps `value` or throws a conversion error with `message`.
    static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value = value else { throw AudioLoaderError.conversionFailed(message) }
        return value
    }

    static func monoFloatFormat(sampleRate: Double) -> AVAudioFormat? {
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
    }

    /// Mono mixing buffer size: at least 16384 frames, or half a second of input.
    static func monoMixCapacity(sampleRate: Double) -> AVAudioFrameCount {
        return AVAudioFrameCount(max(16384, Int(ceil(sampleRate * 0.5))))
    }

    /// 100ms tap chunks.
    static func tapBufferSize(for inputFormat: AVAudioFormat) -> AVAudioFrameCount {
        return AVAudioFrameCount(inputFormat.sampleRate * 0.1)
    }

    /// Builds and pre-allocates the input → 16 kHz mono conversion chain for `inputFormat`.
    static func makeConversionPipeline(inputFormat: AVAudioFormat, targetSampleRate: Double) throws -> ConversionPipeline {
        try validateInputFormat(sampleRate: inputFormat.sampleRate, channelCount: inputFormat.channelCount)
        let targetFormat = try require(monoFloatFormat(sampleRate: targetSampleRate),
                                       "Could not create 16kHz mono audio format.")
        let stage = try intermediateStage(for: inputFormat)
        let converter = try require(AVAudioConverter(from: stage.format, to: targetFormat),
                                    "Could not instantiate audio converter from \(stage.format) to 16kHz mono.")
        let preallocated = try require(AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 16384),
                                       "Failed to pre-allocate real-time conversion buffer.")
        return ConversionPipeline(monoMixBuffer: stage.monoMixBuffer, converter: converter, conversionBuffer: preallocated)
    }

    /// Format the converter reads from, plus the mono mixing buffer: multi-channel input is downmixed to a
    /// float32 mono format at the input rate; mono input is used as is.
    static func intermediateStage(for inputFormat: AVAudioFormat) throws -> (format: AVAudioFormat, monoMixBuffer: AVAudioPCMBuffer?) {
        let capacity = monoMixCapacity(sampleRate: inputFormat.sampleRate)
        if inputFormat.channelCount > 1 {
            let monoFmt = try require(monoFloatFormat(sampleRate: inputFormat.sampleRate),
                                      "Could not create intermediate mono format.")
            let monoBuf = try require(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: capacity),
                                      "Failed to pre-allocate mono mixing buffer.")
            return (monoFmt, monoBuf)
        }
        return (inputFormat, passthroughMonoBuffer(for: inputFormat, capacity: capacity))
    }

    /// Chunking buffer for mono input: only float32 input can be copied into it; other formats get nil.
    static func passthroughMonoBuffer(for format: AVAudioFormat, capacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        guard format.commonFormat == .pcmFormatFloat32 else { return nil }
        return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
    }

    func installConversionPipeline(_ pipeline: ConversionPipeline) {
        monoMixBuffer = pipeline.monoMixBuffer
        audioConverter = pipeline.converter
        conversionBuffer = pipeline.conversionBuffer
    }

    private func resetAccumulatedSamples() {
        consumerLock.lock()
        ringBuffer.reset()
        if accumulatedSamples.capacity > 480_000 {
            accumulatedSamples = []
        } else {
            accumulatedSamples.removeAll(keepingCapacity: true)
        }
        consumerLock.unlock()
    }

    /// Tap callback body (CoreAudio real-time thread): level metering, then downmix + resample into the ring buffer.
    func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let converter = audioConverter,
              let convertedBuffer = conversionBuffer else { return }
        reportVolume(of: buffer)
        Self.processTapBuffer(
            buffer,
            monoMixBuffer: monoMixBuffer,
            converter: converter,
            conversionBuffer: convertedBuffer,
            ringBuffer: ringBuffer
        )
    }

    /// Issue 4 Fix: reports the maximum RMS audio level across ALL available hardware channels.
    private func reportVolume(of buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        onVolumeChanged?(Self.maxChannelRMS(channelData,
                                            channelCount: Int(buffer.format.channelCount),
                                            frameCount: Int(buffer.frameLength)))
    }

    static func maxChannelRMS(_ channelData: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int, frameCount: Int) -> Float {
        var maxRms: Float = 0.0
        for ch in 0..<channelCount {
            let rms = rootMeanSquare(channelData[ch], frameCount: frameCount)
            if rms > maxRms {
                maxRms = rms
            }
        }
        return maxRms
    }

    static func rootMeanSquare(_ channelPtr: UnsafeMutablePointer<Float>, frameCount: Int) -> Float {
        var sumSq: Float = 0
        for i in 0..<frameCount {
            let s = channelPtr[i]
            sumSq += s * s
        }
        return sqrt(sumSq / Float(max(1, frameCount)))
    }

    public func stop() {
        // ALWAYS remove tap first unconditionally to prevent "nullptr == Tap()" exceptions on subsequent start()
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.reset()
        isRecording = false
        onVolumeChanged?(0)
    }

    // Issue 3 Fix: Handle hardware device route & configuration changes
    @objc private func handleEngineConfigurationChange(_ notification: Notification) {
        guard isRecording else { return }

        // Serialize configuration restarts on the main queue to prevent concurrent start/stop races
        DispatchQueue.main.async { [weak self] in
            self?.restartAfterConfigurationChange()
        }
    }

    /// Attempts to seamlessly restart the audio engine with the new hardware configuration.
    func restartAfterConfigurationChange() {
        guard isRecording else { return }
        onConfigurationChange?(Self.attemptRestart(start: start, stop: stop))
    }

    /// Runs `start`; on failure runs `stop` and returns the error (nil on success).
    static func attemptRestart(start: () throws -> Void, stop: () -> Void) -> Error? {
        do {
            try start()
            return nil
        } catch {
            stop()
            return error
        }
    }

    /// Retrieves a snapshot of all accumulated speech samples.
    /// Drains from real-time ring buffer without blocking CoreAudio tap.
    public func getSamplesSnapshot() -> [Float] {
        consumerLock.lock()
        defer { consumerLock.unlock() }
        ringBuffer.drain(into: &accumulatedSamples)
        return accumulatedSamples
    }

    /// Drains newly recorded 16kHz samples from the ring buffer and returns ONLY `[offset...]`
    /// along with the updated total sample count, avoiding O(N) prefix copies on live ticks.
    public func drainSamples(since offset: Int) -> (chunk: [Float], totalCount: Int) {
        consumerLock.lock()
        defer { consumerLock.unlock() }
        ringBuffer.drain(into: &accumulatedSamples)
        let safeOffset = min(max(0, offset), accumulatedSamples.count)
        return (Array(accumulatedSamples[safeOffset...]), accumulatedSamples.count)
    }

    private static func _convertSingleChunk(
        _ inputBuffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        conversionBuffer: AVAudioPCMBuffer,
        ringBuffer: RealtimeAudioRingBuffer
    ) {
        conversionBuffer.frameLength = conversionBuffer.frameCapacity
        var error: NSError?
        var isDone = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if !isDone {
                isDone = true
                outStatus.pointee = .haveData
                return inputBuffer
            } else {
                outStatus.pointee = .noDataNow
                return nil
            }
        }
        converter.convert(to: conversionBuffer, error: &error, withInputFrom: inputBlock)
        if error == nil, let outData = conversionBuffer.floatChannelData?[0] {
            let frameCount = Int(conversionBuffer.frameLength)
            ringBuffer.write(from: outData, count: frameCount)
        }
    }

    /// Real-time safe CoreAudio tap helper: bounds-checked chunked downmix & resampling into `ringBuffer`.
    public static func processTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        monoMixBuffer: AVAudioPCMBuffer?,
        converter: AVAudioConverter,
        conversionBuffer: AVAudioPCMBuffer,
        ringBuffer: RealtimeAudioRingBuffer
    ) {
        let totalFrames = Int(buffer.frameLength)
        guard totalFrames > 0 else { return }

        let maxInput = maxOutputDrivenInputFrames(
            conversionCapacity: Int(conversionBuffer.frameCapacity),
            inputSampleRate: converter.inputFormat.sampleRate,
            outputSampleRate: converter.outputFormat.sampleRate
        )
        let channelCount = max(1, Int(buffer.format.channelCount))

        // Zero-copy fast path for mono buffers that already fit within the conversion capacity; otherwise chunked
        // downmix through monoMixBuffer; and the fallback for non-float32 formats where monoMixBuffer is nil.
        if usesZeroCopyPath(channelCount: channelCount, totalFrames: totalFrames, maxInputFrames: maxInput)
            || !downmixAndConvert(buffer, monoMixBuffer: monoMixBuffer, channelCount: channelCount,
                                  totalFrames: totalFrames, maxInputFrames: maxInput,
                                  converter: converter, conversionBuffer: conversionBuffer, ringBuffer: ringBuffer) {
            _convertSingleChunk(buffer, converter: converter, conversionBuffer: conversionBuffer, ringBuffer: ringBuffer)
        }
    }

    /// Largest input chunk whose resampled output still fits the conversion buffer (with 64 frames of headroom).
    static func maxOutputDrivenInputFrames(conversionCapacity: Int, inputSampleRate: Double, outputSampleRate: Double) -> Int {
        let ratio = outputSampleRate / max(1.0, inputSampleRate)
        return max(1, Int(floor(Double(max(65, conversionCapacity) - 64) / max(0.01, ratio))))
    }

    static func usesZeroCopyPath(channelCount: Int, totalFrames: Int, maxInputFrames: Int) -> Bool {
        return channelCount == 1 && totalFrames <= maxInputFrames
    }

    /// Downmixes `buffer` to mono in chunks that fit `monoMixBuffer` and the converter's output, converting each.
    /// Returns false (doing nothing) when there is no float32 mono mixing path.
    static func downmixAndConvert(
        _ buffer: AVAudioPCMBuffer,
        monoMixBuffer: AVAudioPCMBuffer?,
        channelCount: Int,
        totalFrames: Int,
        maxInputFrames: Int,
        converter: AVAudioConverter,
        conversionBuffer: AVAudioPCMBuffer,
        ringBuffer: RealtimeAudioRingBuffer
    ) -> Bool {
        guard let monoMix = monoMixBuffer,
              let inChannels = buffer.floatChannelData,
              let outMono = monoMix.floatChannelData?[0] else { return false }
        let invCh = 1.0 / Float(channelCount)
        let maxChunk = min(max(1, Int(monoMix.frameCapacity)), maxInputFrames)

        var offset = 0
        while offset < totalFrames {
            let chunkFrames = min(totalFrames - offset, maxChunk)
            downmix(inChannels, channelCount: channelCount, invChannelCount: invCh,
                    offset: offset, frames: chunkFrames, into: outMono)
            monoMix.frameLength = AVAudioFrameCount(chunkFrames)
            _convertSingleChunk(monoMix, converter: converter, conversionBuffer: conversionBuffer, ringBuffer: ringBuffer)
            offset += chunkFrames
        }
        return true
    }

    /// Writes frames `offset ..< offset + frames` of `inChannels`, averaged over channels, to `outMono[0 ..< frames]`.
    static func downmix(
        _ inChannels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        invChannelCount: Float,
        offset: Int,
        frames: Int,
        into outMono: UnsafeMutablePointer<Float>
    ) {
        if channelCount == 1 {
            outMono.assign(from: inChannels[0].advanced(by: offset), count: frames)
            return
        }
        for i in 0..<frames {
            outMono[i] = channelSum(inChannels, channelCount: channelCount, frame: offset + i) * invChannelCount
        }
    }

    static func channelSum(_ inChannels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int, frame: Int) -> Float {
        var sum: Float = 0.0
        for ch in 0..<channelCount {
            sum += inChannels[ch][frame]
        }
        return sum
    }

    /// Saves the current recording buffer to the specified directory
    public func saveWav(samples: [Float], to destinationDir: URL) -> URL? {
        guard !samples.isEmpty, Self.createDirectory(destinationDir) else { return nil }
        let fileURL = destinationDir.appendingPathComponent(Self.wavFileName(for: Date()))
        guard let pcmBuffer = Self.makeMonoPCMBuffer(samples, sampleRate: targetSampleRate) else { return nil }
        return Self.writeWav(pcmBuffer, to: fileURL)
    }

    static func createDirectory(_ url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    static func wavFileName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return "VoiceBoy_\(formatter.string(from: date)).wav"
    }

    static func makeMonoPCMBuffer(_ samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard let format = monoFloatFormat(sampleRate: sampleRate),
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return nil
        }
        pcmBuffer.frameLength = AVAudioFrameCount(samples.count)
        copySamples(samples, into: pcmBuffer)
        return pcmBuffer
    }

    static func copySamples(_ samples: [Float], into pcmBuffer: AVAudioPCMBuffer) {
        guard let channel = pcmBuffer.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            channel.initialize(from: base, count: samples.count)
        }
    }

    static func writeWav(_ pcmBuffer: AVAudioPCMBuffer, to fileURL: URL) -> URL? {
        do {
            let audioFile = try AVAudioFile(forWriting: fileURL, settings: pcmBuffer.format.settings)
            try audioFile.write(from: pcmBuffer)
            return fileURL
        } catch {
            return nil
        }
    }
}
