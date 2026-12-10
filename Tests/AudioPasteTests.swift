import Foundation
import Cocoa
import AVFoundation

// CRAP-driven tests for: LiveAudioStreamer.swift, TextPaster.swift
extension VoiceBoyTests {
    static func runAudioPasteTests() {
        print("\n[AudioPaste] CRAP coverage tests...")
        testSecureInputDecision()
        testSecureInputBlocking()
        testPasteDebounce()
        testPastePermissionAndPaste()
        testClipboardStageAndRestore()
        testRingBufferWriteEdges()
        testStartDecisions()
        testConversionPipeline()
        testTapHandling()
        testProcessTapBufferPaths()
        testConfigurationRestart()
        testSaveWav()
    }

    // MARK: - TextPaster

    private static func testSecureInputDecision() {
        assert(TextPaster.secureInputDecision(focusedSubrole: nil, secureEventInputEnabled: false) == nil,
               "No secure field and no Secure Event Input: paste allowed")
        assert(TextPaster.secureInputDecision(focusedSubrole: "AXSecureTextField", secureEventInputEnabled: false) == .passwordField,
               "Focused AXSecureTextField blocks as password field")
        assert(TextPaster.secureInputDecision(focusedSubrole: "AXSecureTextField", secureEventInputEnabled: true) == .passwordField,
               "Password field verdict wins over global Secure Event Input")
        assert(TextPaster.secureInputDecision(focusedSubrole: "AXTextField", secureEventInputEnabled: true) == .globalSecureEventInput,
               "Ordinary field with Secure Event Input active blocks as global secure input")
        assert(TextPaster.secureInputDecision(focusedSubrole: "AXTextField", secureEventInputEnabled: false) == nil,
               "Ordinary field without Secure Event Input is allowed")

        // System queries: must not crash with or without Accessibility permission; results depend on live state.
        let systemWide = AXUIElementCreateSystemWide()
        assert(TextPaster.subrole(of: nil) == nil, "subrole(of: nil) is nil")
        assert(TextPaster.copyAXAttribute(systemWide, "AXVoiceBoyNoSuchAttribute") == nil, "Unknown AX attribute yields nil")
        _ = TextPaster.subrole(of: systemWide)
        _ = TextPaster.focusedUIElement()
        if !AXIsProcessTrusted() {
            assert(TextPaster.focusedElementSubrole() == nil, "Without Accessibility permission the focused subrole is nil")
        } else {
            _ = TextPaster.focusedElementSubrole()
        }

        TextPaster.secureInputOverrideForTesting = .passwordField
        assert(TextPaster.secureInputBlockReason() == .passwordField, "Override forces the secure-input verdict")
        TextPaster.secureInputOverrideForTesting = nil
        _ = TextPaster.secureInputBlockReason()

        assert(TextPaster.secureInputBlockDetail(reason: .passwordField, copiedToClipboard: false) == "Password field detected",
               "Password detail without clipboard copy")
        assert(TextPaster.secureInputBlockDetail(reason: .passwordField, copiedToClipboard: true) == "Password field detected — text copied to clipboard",
               "Password detail with clipboard copy")
        assert(TextPaster.secureInputBlockDetail(reason: .globalSecureEventInput, copiedToClipboard: false) == "Secure input is active (another app)",
               "Global secure input detail without clipboard copy")
        assert(TextPaster.secureInputBlockDetail(reason: .globalSecureEventInput, copiedToClipboard: true) == "Secure input is active (another app) — text copied to clipboard",
               "Global secure input detail with clipboard copy")
    }

    private static func testSecureInputBlocking() {
        let pb = TextPaster.pasteboard
        TextPaster.secureInputOverrideForTesting = .passwordField
        defer { TextPaster.secureInputOverrideForTesting = nil }

        TextPaster.writeString("before block", to: pb)
        assert(TextPaster.blockForSecureInput("secret dictation", copyToClipboard: false), "Secure target blocks the paste")
        assert(pb.string(forType: .string) == "before block", "Blocked paste without clipboard opt-in leaves the clipboard alone")

        assert(TextPaster.blockForSecureInput("kept text", copyToClipboard: true), "Secure target blocks the paste (clipboard opt-in)")
        assert(pb.string(forType: .string) == "kept text", "Blocked paste with clipboard opt-in leaves the text on the clipboard")

        assert(TextPaster.pastePermission(for: "anything", copyToClipboard: true) == nil, "pastePermission stops on secure input")
    }

    private static func testPasteDebounce() {
        assert(TextPaster.isDuplicatePaste("a", now: 10.1, lastText: "a", lastTimestamp: 10.0), "Same text within 300ms is a duplicate")
        assert(!TextPaster.isDuplicatePaste("a", now: 10.5, lastText: "a", lastTimestamp: 10.0), "Same text after 300ms is not a duplicate")
        assert(!TextPaster.isDuplicatePaste("b", now: 10.1, lastText: "a", lastTimestamp: 10.0), "Different text is never a duplicate")

        TextPaster.resetDebounceForTesting()
        defer { TextPaster.resetDebounceForTesting() }
        assert(TextPaster.shouldPasteAfterDebounce("debounce", now: 100.0), "First paste passes the debounce")
        assert(!TextPaster.shouldPasteAfterDebounce("debounce", now: 100.1), "Repeat within 300ms is suppressed")
        assert(TextPaster.shouldPasteAfterDebounce("other", now: 100.2), "Different text passes immediately")
        assert(TextPaster.shouldPasteAfterDebounce("other", now: 100.6), "Same text passes once the window elapsed")
    }

    private static func testPastePermissionAndPaste() {
        assert(TextPaster.normalizedPasteText("  e\u{301}cole \n") == "\u{e9}cole", "Paste text is trimmed and NFC-normalised")
        assert(TextPaster.pastePermission(for: "", copyToClipboard: true) == nil, "Empty text is never pasted")
        assert(TextPaster.accessibilityAllowsPaste(axTrusted: true, copyToClipboard: false), "Trusted process may paste")
        let axTrusted = AXIsProcessTrusted()
        if !axTrusted {
            // Untrusted: these show (at most) the same system prompt the paste path itself requests.
            assert(TextPaster.accessibilityAllowsPaste(axTrusted: false, copyToClipboard: true),
                   "Untrusted with clipboard opt-in continues as clipboard copy")
            assert(!TextPaster.accessibilityAllowsPaste(axTrusted: false, copyToClipboard: false),
                   "Untrusted without clipboard opt-in stops")
        }

        let pb = TextPaster.pasteboard
        TextPaster.resetDebounceForTesting()
        defer { TextPaster.resetDebounceForTesting() }
        TextPaster.writeString("unchanged", to: pb)
        TextPaster.paste(text: "   \n", copyToClipboard: true)
        assert(pb.string(forType: .string) == "unchanged", "Whitespace-only paste is ignored")

        guard TextPaster.secureInputBlockReason() == nil else { return } // live Secure Event Input: covered elsewhere
        let text = "permission \(UUID().uuidString)"
        assert(TextPaster.pastePermission(for: text, copyToClipboard: true) == axTrusted,
               "pastePermission reports Accessibility trust when the paste may proceed")
        assert(TextPaster.pastePermission(for: text, copyToClipboard: true) == nil, "pastePermission applies the debounce")

        TextPaster.resetDebounceForTesting()
        let pasted = "pasted \(UUID().uuidString)"
        TextPaster.paste(text: pasted, copyToClipboard: true)
        assert(pb.string(forType: .string) == pasted, "paste(copyToClipboard: true) leaves the text on the clipboard")
    }

    private static func testClipboardStageAndRestore() {
        let pb = TextPaster.pasteboard
        let customType = NSPasteboard.PasteboardType("com.voiceboy.test.custom")
        let original = NSPasteboardItem()
        original.setString("original text", forType: .string)
        original.setData(Data([1, 2, 3]), forType: customType)
        pb.clearContents()
        pb.writeObjects([original])

        let staged = TextPaster.stageClipboard("dictated", copyToClipboard: false)
        assert(staged.savedItems.count == 1 && staged.savedItems[0].count == 2, "Backup keeps every item and type")
        assert(pb.string(forType: .string) == "dictated", "Staging puts the dictated text on the clipboard")
        assert(staged.expectedChangeCount == pb.changeCount, "Staging records the post-write changeCount")
        assert(TextPaster.restoreClipboard(staged), "Untouched clipboard is restored")
        assert(pb.string(forType: .string) == "original text" && pb.data(forType: customType) == Data([1, 2, 3]),
               "Restore brings back every type with full fidelity")

        let raced = TextPaster.stageClipboard("dictated again", copyToClipboard: false)
        TextPaster.writeString("external copy", to: pb)
        assert(!TextPaster.restoreClipboard(raced), "Clipboard changed by someone else is not restored")
        assert(pb.string(forType: .string) == "external copy", "External clipboard content survives")

        let kept = TextPaster.stageClipboard("keep me", copyToClipboard: true)
        assert(kept.savedItems.isEmpty, "copyToClipboard skips the backup")
        assert(pb.string(forType: .string) == "keep me", "copyToClipboard leaves the dictated text")

        assert(TextPaster.snapshotItems([NSPasteboardItem()]).isEmpty, "Items without data are dropped from the backup")
        let rebuilt = TextPaster.makePasteboardItem([(.string, Data("x".utf8))])
        assert(rebuilt.string(forType: .string) == "x", "makePasteboardItem restores data per type")
    }

    // MARK: - RealtimeAudioRingBuffer

    private static func testRingBufferWriteEdges() {
        let ring = RealtimeAudioRingBuffer(capacity: 8)
        let six: [Float] = [1, 2, 3, 4, 5, 6]
        six.withUnsafeBufferPointer { ptr in
            assert(ring.write(from: ptr.baseAddress!, count: 0) == 0, "Zero-count write is a no-op")
            assert(ring.write(from: ptr.baseAddress!, count: 6) == 6, "Write within capacity stores everything")
        }
        var out: [Float] = []
        ring.drain(into: &out)
        assert(out == six, "Drain returns written samples")

        let wrap: [Float] = [7, 8, 9, 10, 11]
        wrap.withUnsafeBufferPointer { ptr in
            assert(ring.write(from: ptr.baseAddress!, count: 5) == 5, "Write wrapping around the end stores everything")
            assert(ring.write(from: ptr.baseAddress!, count: 5) == 3, "Overflowing write stores only the free space")
            assert(ring.write(from: ptr.baseAddress!, count: 2) == 0, "Write into a full buffer stores nothing")
        }
        assert(ring.droppedSampleCount == 4, "Dropped samples are counted (got \(ring.droppedSampleCount))")
        out = []
        ring.drain(into: &out)
        assert(out == [7, 8, 9, 10, 11, 7, 8, 9], "Wrapped samples drain in order")
    }

    // MARK: - LiveAudioStreamer

    private static func throwsError(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch {
            return true
        }
    }

    private static func testPermissionRequest() {
        var answers: [Bool] = []
        var asked = 0
        let fakeRequest: (@escaping (Bool) -> Void) -> Void = { _ in asked += 1 }
        for status in [AVAuthorizationStatus.authorized, .denied, .restricted] {
            LiveAudioStreamer.requestPermission(status: status, requestAccess: fakeRequest) { answers.append($0) }
        }
        assert(answers == [true, false, false] && asked == 0, "Known authorization statuses answer immediately without asking")
        LiveAudioStreamer.requestPermission(status: .notDetermined, requestAccess: fakeRequest) { answers.append($0) }
        assert(asked == 1, "Undetermined authorization asks the user")
    }

    private static func testStartDecisions() {
        testPermissionRequest()
        assert(throwsError { try LiveAudioStreamer.validateMicrophoneAuthorization(.denied) }, "Denied microphone access throws")
        assert(throwsError { try LiveAudioStreamer.validateMicrophoneAuthorization(.restricted) }, "Restricted microphone access throws")
        assert(!throwsError { try LiveAudioStreamer.validateMicrophoneAuthorization(.authorized) }, "Authorized microphone access passes")
        assert(!throwsError { try LiveAudioStreamer.validateMicrophoneAuthorization(.notDetermined) }, "Undetermined microphone access passes")

        assert(throwsError { try LiveAudioStreamer.validateInputFormat(sampleRate: 0, channelCount: 1) }, "Zero sample rate is invalid")
        assert(throwsError { try LiveAudioStreamer.validateInputFormat(sampleRate: 48000, channelCount: 0) }, "Zero channels is invalid")
        assert(!throwsError { try LiveAudioStreamer.validateInputFormat(sampleRate: 48000, channelCount: 2) }, "48 kHz stereo is valid")

        assert(throwsError { _ = try LiveAudioStreamer.require(Optional<Int>.none, "missing") }, "require(nil) throws")
        assert((try? LiveAudioStreamer.require(Optional(5), "present")) == 5, "require returns the wrapped value")

        assert(LiveAudioStreamer.monoMixCapacity(sampleRate: 48000) == 24000, "Mono mix capacity is half a second at 48 kHz")
        assert(LiveAudioStreamer.monoMixCapacity(sampleRate: 16000) == 16384, "Mono mix capacity has a 16384-frame floor")
        if let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) {
            assert(LiveAudioStreamer.tapBufferSize(for: fmt) == 4800, "Tap buffer is 100 ms of input")
        }
        assert(LiveAudioStreamer.monoFloatFormat(sampleRate: 16000)?.channelCount == 1, "monoFloatFormat is mono")
    }

    private static func testConversionPipeline() {
        guard let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false),
              let monoFloat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 1, interleaved: false),
              let monoInt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: false) else {
            assert(false, "Could not create synthetic input formats")
            return
        }
        if let p = try? LiveAudioStreamer.makeConversionPipeline(inputFormat: stereo, targetSampleRate: 16000) {
            assert(p.monoMixBuffer?.format.channelCount == 1 && p.monoMixBuffer?.frameCapacity == 24000,
                   "Stereo input gets a pre-allocated mono mixing buffer")
            assert(p.converter.inputFormat.channelCount == 1 && p.converter.outputFormat.sampleRate == 16000,
                   "Stereo converter reads the mono intermediate and writes 16 kHz")
            assert(p.conversionBuffer.frameCapacity == 16384, "Conversion buffer is pre-allocated with 16384 frames")
        } else {
            assert(false, "Stereo pipeline builds")
        }
        if let p = try? LiveAudioStreamer.makeConversionPipeline(inputFormat: monoFloat, targetSampleRate: 16000) {
            assert(p.monoMixBuffer?.format == monoFloat, "Float mono input chunks through a buffer of its own format")
            assert(p.converter.inputFormat == monoFloat, "Float mono input is converted directly")
        } else {
            assert(false, "Float mono pipeline builds")
        }
        if let p = try? LiveAudioStreamer.makeConversionPipeline(inputFormat: monoInt, targetSampleRate: 16000) {
            assert(p.monoMixBuffer == nil, "Non-float mono input has no mixing buffer")
        } else {
            assert(false, "Int16 mono pipeline builds")
        }
        assert(LiveAudioStreamer.passthroughMonoBuffer(for: monoInt, capacity: 16) == nil, "No passthrough buffer for Int16")
    }

    private static func makeFloatBuffer(_ format: AVAudioFormat, frames: Int, values: [Float]) -> AVAudioPCMBuffer? {
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buf.frameLength = AVAudioFrameCount(frames)
        if let ch = buf.floatChannelData {
            for c in 0..<Int(format.channelCount) {
                for i in 0..<frames { ch[c][i] = values[c % values.count] }
            }
        }
        return buf
    }

    private static func testTapHandling() {
        guard let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false),
              let monoInt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: false),
              let stereoBuf = makeFloatBuffer(stereo, frames: 4800, values: [0.5, 0.25]),
              let intBuf = AVAudioPCMBuffer(pcmFormat: monoInt, frameCapacity: 4800),
              let stereoPipeline = try? LiveAudioStreamer.makeConversionPipeline(inputFormat: stereo, targetSampleRate: 16000),
              let intPipeline = try? LiveAudioStreamer.makeConversionPipeline(inputFormat: monoInt, targetSampleRate: 16000) else {
            assert(false, "Could not build tap test fixtures")
            return
        }
        let streamer = LiveAudioStreamer()
        var levels: [Float] = []
        streamer.onVolumeChanged = { levels.append($0) }

        streamer.handleTapBuffer(stereoBuf)
        assert(levels.isEmpty && streamer.getSamplesSnapshot().isEmpty, "Tap before pipeline setup is ignored")

        streamer.installConversionPipeline(stereoPipeline)
        streamer.handleTapBuffer(stereoBuf)
        assert(levels.count == 1 && abs(levels[0] - 0.5) < 0.0001, "Tap reports the loudest channel RMS (got \(levels))")
        let converted = streamer.getSamplesSnapshot().count
        assert(converted > 1000 && converted <= 1600, "100 ms of 48 kHz stereo becomes ~1600 16 kHz samples (got \(converted))")

        intBuf.frameLength = 4800
        streamer.installConversionPipeline(intPipeline)
        streamer.handleTapBuffer(intBuf)
        assert(levels.count == 1, "Non-float tap buffers skip level metering")
        assert(streamer.getSamplesSnapshot().count > converted, "Int16 mono tap buffer is converted directly")
        streamer.onVolumeChanged = nil

        if let silent = makeFloatBuffer(stereo, frames: 4, values: [0, 0]), let data = silent.floatChannelData {
            assert(LiveAudioStreamer.maxChannelRMS(data, channelCount: 0, frameCount: 4) == 0, "No channels means zero level")
            assert(LiveAudioStreamer.rootMeanSquare(data[0], frameCount: 0) == 0, "Empty channel RMS is zero")
            data[1][0] = 2
            assert(LiveAudioStreamer.maxChannelRMS(data, channelCount: 2, frameCount: 4) == 1, "RMS of [2,0,0,0] is 1")
        }
    }

    private static func testProcessTapBufferPaths() {
        assert(LiveAudioStreamer.usesZeroCopyPath(channelCount: 1, totalFrames: 10, maxInputFrames: 10), "Fitting mono uses zero-copy")
        assert(!LiveAudioStreamer.usesZeroCopyPath(channelCount: 1, totalFrames: 11, maxInputFrames: 10), "Oversized mono is chunked")
        assert(!LiveAudioStreamer.usesZeroCopyPath(channelCount: 2, totalFrames: 10, maxInputFrames: 10), "Stereo is always downmixed")
        let maxIn = LiveAudioStreamer.maxOutputDrivenInputFrames(conversionCapacity: 16384, inputSampleRate: 48000, outputSampleRate: 16000)
        assert(maxIn >= 48959 && maxIn <= 48960, "48 kHz → 16 kHz fits (16384-64)*3 input frames (got \(maxIn))")
        assert(LiveAudioStreamer.maxOutputDrivenInputFrames(conversionCapacity: 0, inputSampleRate: 0, outputSampleRate: 16000) == 1,
               "Degenerate capacity / rate still allows one frame")

        guard let mono48 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false),
              let stereo48 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false),
              let int48 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: false),
              let target = LiveAudioStreamer.monoFloatFormat(sampleRate: 16000),
              let converter = AVAudioConverter(from: mono48, to: target),
              let smallOut = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 1024),
              let monoMix = AVAudioPCMBuffer(pcmFormat: mono48, frameCapacity: 16384),
              let bigMono = makeFloatBuffer(mono48, frames: 6000, values: [0.3]),
              let stereoBuf = makeFloatBuffer(stereo48, frames: 4, values: [1.0, 0.0]),
              let intBuf = AVAudioPCMBuffer(pcmFormat: int48, frameCapacity: 16),
              let empty = AVAudioPCMBuffer(pcmFormat: mono48, frameCapacity: 16) else {
            assert(false, "Could not build processTapBuffer fixtures")
            return
        }
        let ring = RealtimeAudioRingBuffer(capacity: 65536)
        var drained: [Float] = []

        LiveAudioStreamer.processTapBuffer(empty, monoMixBuffer: monoMix, converter: converter, conversionBuffer: smallOut, ringBuffer: ring)
        assert(ring.pendingSampleCount == 0, "Empty tap buffer produces nothing")

        // 6000 mono frames exceed the 2880-frame output-driven limit: chunked through the mono mix buffer.
        LiveAudioStreamer.processTapBuffer(bigMono, monoMixBuffer: monoMix, converter: converter, conversionBuffer: smallOut, ringBuffer: ring)
        ring.drain(into: &drained)
        assert(drained.count > 1500 && drained.count <= 2000, "Oversized mono buffer is converted in chunks (got \(drained.count))")

        // Without a mix buffer the same input falls back to a single bounded conversion.
        drained = []
        LiveAudioStreamer.processTapBuffer(bigMono, monoMixBuffer: nil, converter: converter, conversionBuffer: smallOut, ringBuffer: ring)
        ring.drain(into: &drained)
        assert(drained.count > 0 && drained.count <= 1024, "Fallback conversion is bounded by the output buffer (got \(drained.count))")

        intBuf.frameLength = 16
        assert(!LiveAudioStreamer.downmixAndConvert(intBuf, monoMixBuffer: monoMix, channelCount: 1, totalFrames: 16,
                                                    maxInputFrames: 16, converter: converter, conversionBuffer: smallOut, ringBuffer: ring),
               "Non-float input has no downmix path")
        assert(!LiveAudioStreamer.downmixAndConvert(bigMono, monoMixBuffer: nil, channelCount: 1, totalFrames: 6000,
                                                    maxInputFrames: 2880, converter: converter, conversionBuffer: smallOut, ringBuffer: ring),
               "Missing mix buffer has no downmix path")

        if let inCh = stereoBuf.floatChannelData, let outMono = monoMix.floatChannelData?[0] {
            LiveAudioStreamer.downmix(inCh, channelCount: 2, invChannelCount: 0.5, offset: 1, frames: 2, into: outMono)
            assert(outMono[0] == 0.5 && outMono[1] == 0.5, "Stereo downmix averages channels")
            assert(LiveAudioStreamer.channelSum(inCh, channelCount: 2, frame: 0) == 1.0, "channelSum adds all channels")
            LiveAudioStreamer.downmix(inCh, channelCount: 1, invChannelCount: 1, offset: 0, frames: 2, into: outMono)
            assert(outMono[0] == 1.0 && outMono[1] == 1.0, "Mono downmix copies the channel")
        }
    }

    private struct RestartFailure: Error {}

    private static func testConfigurationRestart() {
        let streamer = LiveAudioStreamer()
        var notified = false
        streamer.onConfigurationChange = { _ in notified = true }
        streamer.restartAfterConfigurationChange()
        assert(!notified, "Configuration change while idle does not restart")

        var stopped = false
        let ok = LiveAudioStreamer.attemptRestart(start: {}, stop: { stopped = true })
        assert(ok == nil && !stopped, "Successful restart reports no error and does not stop")
        let failed = LiveAudioStreamer.attemptRestart(start: { throw RestartFailure() }, stop: { stopped = true })
        assert(failed is RestartFailure && stopped, "Failed restart stops the engine and reports the error")
    }

    private static func testSaveWav() {
        let streamer = LiveAudioStreamer()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voiceboy-wav-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        assert(streamer.saveWav(samples: [], to: dir) == nil, "Empty recording is not saved")
        let url = streamer.saveWav(samples: [0.1, -0.1, 0.2], to: dir.appendingPathComponent("nested"))
        assert(url.map { FileManager.default.fileExists(atPath: $0.path) } == true, "Recording is saved as a WAV in a new directory")
        if let url = url, let file = try? AVAudioFile(forReading: url) {
            assert(file.length == 3 && file.fileFormat.sampleRate == 16000, "Saved WAV holds 3 frames at 16 kHz")
        }

        let blocker = dir.appendingPathComponent("plain-file")
        FileManager.default.createFile(atPath: blocker.path, contents: Data("x".utf8))
        assert(streamer.saveWav(samples: [0.1], to: blocker.appendingPathComponent("sub")) == nil,
               "Unwritable destination directory returns nil")
        assert(!LiveAudioStreamer.createDirectory(blocker.appendingPathComponent("sub")), "createDirectory fails under a file")

        let name = LiveAudioStreamer.wavFileName(for: Date(timeIntervalSince1970: 0))
        assert(name.hasPrefix("VoiceBoy_") && name.hasSuffix(".wav") && name.count == "VoiceBoy_yyyy-MM-dd_HH-mm-ss.wav".count,
               "WAV file name carries a timestamp (got \(name))")
        if let buf = LiveAudioStreamer.makeMonoPCMBuffer([0.5, 0.25], sampleRate: 16000) {
            assert(buf.frameLength == 2 && buf.floatChannelData?[0][1] == 0.25, "makeMonoPCMBuffer copies the samples")
            assert(LiveAudioStreamer.writeWav(buf, to: blocker.appendingPathComponent("x.wav")) == nil,
                   "Writing a WAV into a non-directory fails cleanly")
        } else {
            assert(false, "makeMonoPCMBuffer builds a buffer")
        }
    }
}
