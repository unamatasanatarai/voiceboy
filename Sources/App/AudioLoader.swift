import Foundation
import AVFoundation

public enum AudioLoaderError: LocalizedError {
    case fileNotFound(String)
    case unsupportedFormat(String)
    case conversionFailed(String)
    
    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Audio file not found: \(path)"
        case .unsupportedFormat(let msg):
            return "Unsupported audio format: \(msg)"
        case .conversionFailed(let msg):
            return "Failed to convert audio to 16kHz mono PCM: \(msg)"
        }
    }
}

public struct AudioData {
    public let samples: [Float]
    public let originalDurationSec: Double
    public let trimmedDurationSec: Double
    public let sampleRate: Int
    
    public init(samples: [Float], originalDurationSec: Double, trimmedDurationSec: Double, sampleRate: Int = 16000) {
        self.samples = samples
        self.originalDurationSec = originalDurationSec
        self.trimmedDurationSec = trimmedDurationSec
        self.sampleRate = sampleRate
    }
}

public final class AudioLoader {

    /// Loads any audio file supported by macOS CoreAudio and resamples to 16kHz Float32 mono.
    public static func loadAudio(from url: URL, trimSilence: Bool = true) throws -> AudioData {
        let audioFile = try openAudioFile(at: url)

        let targetRate: Double = 16000.0
        let targetFormat = try _require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
            orThrow: AudioLoaderError.conversionFailed("Unable to create 16kHz mono format")
        )

        let srcFormat = audioFile.processingFormat
        let origDuration = Double(audioFile.length) / srcFormat.sampleRate
        let rawSamples = try convert(audioFile, to: targetFormat)
        return makeAudioData(rawSamples, originalDurationSec: origDuration, trimSilence: trimSilence, sampleRate: Int(targetRate))
    }

    /// Returns `value`, or throws `error` when it is nil.
    static func _require<T>(_ value: T?, orThrow error: Error) throws -> T {
        guard let value = value else { throw error }
        return value
    }

    /// Opens `url` for reading, mapping a missing file and an unreadable format to `AudioLoaderError`.
    static func openAudioFile(at url: URL) throws -> AVAudioFile {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AudioLoaderError.fileNotFound(url.path)
        }
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            throw AudioLoaderError.unsupportedFormat(error.localizedDescription)
        }
    }

    /// Resamples the whole of `audioFile` into `targetFormat` and returns its first channel.
    static func convert(_ audioFile: AVAudioFile, to targetFormat: AVAudioFormat) throws -> [Float] {
        let srcFormat = audioFile.processingFormat
        let converter = try _require(
            AVAudioConverter(from: srcFormat, to: targetFormat),
            orThrow: AudioLoaderError.conversionFailed("Unable to instantiate AVAudioConverter for \(srcFormat)")
        )

        // Estimated frames at target sample rate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(audioFile.length) * (targetFormat.sampleRate / srcFormat.sampleRate)) + 4096)
        let outBuffer = try _require(
            AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames),
            orThrow: AudioLoaderError.conversionFailed("Failed to allocate destination PCM buffer")
        )

        var convertError: NSError?
        let inputBlock: AVAudioConverterInputBlock = { inNumPackets, outStatus in
            let (buffer, status) = readChunk(from: audioFile, format: srcFormat, frames: inNumPackets)
            outStatus.pointee = status
            return buffer
        }
        let status = converter.convert(to: outBuffer, error: &convertError, withInputFrom: inputBlock)
        try checkConversion(status: status, error: convertError)

        let channelData = try _require(
            outBuffer.floatChannelData,
            orThrow: AudioLoaderError.conversionFailed("Missing channel data in converted buffer")
        )
        return Array(UnsafeBufferPointer(start: channelData[0], count: Int(outBuffer.frameLength)))
    }

    /// Reads up to `frames` frames for the converter; a failed or empty read ends the stream.
    static func readChunk(from audioFile: AVAudioFile, format: AVAudioFormat, frames: AVAudioPacketCount) -> (AVAudioPCMBuffer?, AVAudioConverterInputStatus) {
        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            return (nil, .endOfStream)
        }
        do {
            try audioFile.read(into: readBuffer, frameCount: frames)
            return (readBuffer, inputStatus(forFramesRead: readBuffer.frameLength))
        } catch {
            return (nil, .endOfStream)
        }
    }

    /// Converter input status after a read: no frames means end of stream.
    static func inputStatus(forFramesRead frameLength: AVAudioFrameCount) -> AVAudioConverterInputStatus {
        return frameLength == 0 ? .endOfStream : .haveData
    }

    /// Throws `conversionFailed` for an error status or a reported conversion error.
    static func checkConversion(status: AVAudioConverterOutputStatus, error: NSError?) throws {
        if status == .error || error != nil {
            throw AudioLoaderError.conversionFailed(error?.localizedDescription ?? "Conversion ended in error status")
        }
    }

    /// Wraps converted samples, trimming leading and trailing silence when requested.
    static func makeAudioData(_ rawSamples: [Float], originalDurationSec: Double, trimSilence: Bool, sampleRate: Int) -> AudioData {
        guard trimSilence else {
            return AudioData(samples: rawSamples,
                             originalDurationSec: originalDurationSec,
                             trimmedDurationSec: originalDurationSec,
                             sampleRate: sampleRate)
        }
        let (trimmed, trimmedDur) = stripLeadingAndTrailingSilence(samples: rawSamples, sampleRate: sampleRate)
        return AudioData(samples: trimmed,
                         originalDurationSec: originalDurationSec,
                         trimmedDurationSec: trimmedDur,
                         sampleRate: sampleRate)
    }

    /// RMS energy of the `windowSize` samples starting at `offset`.
    static func windowRms(_ samples: [Float], at offset: Int, windowSize: Int) -> Float {
        var sumSq: Float = 0.0
        for j in 0..<windowSize {
            let v = samples[offset + j]
            sumSq += v * v
        }
        return sqrt(sumSq / Float(windowSize))
    }

    /// RMS of every whole, non-overlapping window, in order.
    static func windowLevels(_ samples: [Float], windowSize: Int) -> [Float] {
        var levels: [Float] = []
        var w = 0
        while w + windowSize <= samples.count {
            levels.append(windowRms(samples, at: w, windowSize: windowSize))
            w += windowSize
        }
        return levels
    }

    /// Adapts `threshold` to the microphone's noise floor (10th percentile window RMS) so quiet mics and
    /// soft sentence endings aren't mistaken for silence. Never exceeds `threshold`. `levels` must be non-empty.
    static func adaptiveThreshold(levels: [Float], threshold: Float) -> Float {
        let sorted = levels.sorted()
        let noiseFloor = sorted[sorted.count / 10]
        return min(threshold, max(0.002, noiseFloor * 2.5))
    }

    /// Start of the first window louder than `threshold`, or nil when there is none.
    static func firstLoudWindow(_ samples: [Float], windowSize: Int, threshold: Float) -> Int? {
        var i = 0
        while i + windowSize <= samples.count {
            if windowRms(samples, at: i, windowSize: windowSize) > threshold {
                return i
            }
            i += windowSize
        }
        return nil
    }

    /// Start of the last window (scanning back from the end, not below `lowerBound`) louder than `threshold`.
    static func lastLoudWindow(_ samples: [Float], windowSize: Int, lowerBound: Int, threshold: Float) -> Int? {
        var k = samples.count - windowSize
        while k >= lowerBound {
            if windowRms(samples, at: k, windowSize: windowSize) > threshold {
                return k
            }
            k -= windowSize
        }
        return nil
    }

    /// Trims leading and trailing silence using RMS energy detection to eliminate empty encoder cycles.
    public static func stripLeadingAndTrailingSilence(samples: [Float],
                                                      sampleRate: Int = 16000,
                                                      threshold: Float = 0.008) -> ([Float], Double) {
        let windowSize = sampleRate / 20 // 50ms chunk
        guard samples.count > windowSize * 2 else {
            return (samples, Double(samples.count) / Double(sampleRate))
        }
        let effectiveThreshold = adaptiveThreshold(levels: windowLevels(samples, windowSize: windowSize), threshold: threshold)
        let startIndex = speechStart(samples, windowSize: windowSize, sampleRate: sampleRate, threshold: effectiveThreshold)
        let endIndex = speechEnd(samples, windowSize: windowSize, sampleRate: sampleRate, startIndex: startIndex, threshold: effectiveThreshold)
        guard startIndex < endIndex else {
            return (samples, Double(samples.count) / Double(sampleRate))
        }

        let slice = Array(samples[startIndex..<endIndex])
        let duration = Double(slice.count) / Double(sampleRate)
        return (slice, duration)
    }

    /// Speech onset with 100ms lead-in padding (0 when no window is loud).
    static func speechStart(_ samples: [Float], windowSize: Int, sampleRate: Int, threshold: Float) -> Int {
        guard let onset = firstLoudWindow(samples, windowSize: windowSize, threshold: threshold) else { return 0 }
        return max(0, onset - sampleRate / 10)
    }

    /// Speech offset with 300ms lead-out padding: trailing consonants and falling intonation are quiet
    /// (the full length when no window is loud).
    static func speechEnd(_ samples: [Float], windowSize: Int, sampleRate: Int, startIndex: Int, threshold: Float) -> Int {
        guard let offset = lastLoudWindow(samples, windowSize: windowSize, lowerBound: startIndex, threshold: threshold) else {
            return samples.count
        }
        return min(samples.count, offset + windowSize + sampleRate * 3 / 10)
    }

    /// A non-empty search range lying within `count` samples.
    static func isValidSearchRange(count: Int, start: Int, end: Int) -> Bool {
        return start >= 0 && end <= count && start < end
    }

    /// Locates an optimal natural pause / silence split point (RMS < threshold) within the given search range.
    public static func findSilenceSplitPoint(samples: [Float],
                                             sampleRate: Int = 16000,
                                             searchStart: Int,
                                             searchEnd: Int,
                                             threshold: Float = 0.012) -> Int? {
        guard isValidSearchRange(count: samples.count, start: searchStart, end: searchEnd) else { return nil }
        let windowSize = sampleRate / 20 // 50ms window
        var bestIndex: Int? = nil
        var lowestRms: Float = Float.greatestFiniteMagnitude

        var idx = searchStart
        while idx + windowSize <= searchEnd {
            let rms = windowRms(samples, at: idx, windowSize: windowSize)
            // Quieter than the threshold and than every earlier candidate.
            if rms < min(threshold, lowestRms) {
                lowestRms = rms
                bestIndex = idx + windowSize / 2
            }
            idx += windowSize
        }
        return bestIndex
    }
}
