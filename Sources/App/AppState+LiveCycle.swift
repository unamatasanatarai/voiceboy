import Foundation

/// Live preview: every 0.7 s the newest audio is transcribed and shown in the dictation toast.
extension AppState {
    /// The session a live tick should work for, or nil when recording stopped or a chunk is still in flight.
    func liveCycleSessionID() -> UUID? {
        guard isRecording, !isTranscribingChunk else { return nil }
        return activeSessionID
    }

    func runLiveCycle() {
        guard let sessionID = liveCycleSessionID() else { return }
        if usingIncrementalAsr4allStream {
            runAsr4allLiveCycle(sessionID: sessionID)
        } else {
            runWhisperLiveCycle(sessionID: sessionID)
        }
    }

    func runAsr4allLiveCycle(sessionID: UUID) {
        let sessionGen = liveSessionGeneration
        guard !asr4allLiveStreamDisabled else { return }
        let totalCount = streamer.drainSamples(since: Int.max).totalCount
        guard DictationRules.hasEnoughNewAudio(totalCount - lastTranscribedSampleCount) else { return }

        let needsRestart = !asr4allStreamStartedForSession
        asr4allStreamStartedForSession = true
        isTranscribingChunk = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performAsr4allLiveStep(sessionID: sessionID, sessionGen: sessionGen, needsRestart: needsRestart)
        }
    }

    /// Background: advances the incremental ASR4ALL stream by the newly recorded audio.
    private func performAsr4allLiveStep(sessionID: UUID, sessionGen: UInt64, needsRestart: Bool) {
        guard let modelPath = ModelLocator.resolveModelPath(named: selectedModel) else {
            DispatchQueue.main.async { self.isTranscribingChunk = false }
            return
        }
        deliverAsr4allLiveStep(sessionID: sessionID) {
            try AudioTranscriber.shared.stepAsr4allStream(
                modelPath: modelPath,
                tierName: "stream_c16r4",
                restartStream: needsRestart,
                expectedGeneration: sessionGen,
                sampleSliceProvider: { [weak self] fromOffset in
                    guard let self = self else { return [] }
                    return self.streamer.drainSamples(since: fromOffset).chunk
                }
            ).0
        }
    }

    /// Background: runs one live step and hands its text (or error) to the main thread.
    func deliverAsr4allLiveStep(sessionID: UUID, step: () throws -> String) {
        do {
            let fullText = try step()
            DispatchQueue.main.async { self.applyAsr4allLiveText(fullText, sessionID: sessionID) }
        } catch {
            let fatal = DictationRules.isFatalLiveStreamError(error)
            DispatchQueue.main.async { self.handleAsr4allLiveError(error, fatal: fatal, sessionID: sessionID) }
        }
    }

    func applyAsr4allLiveText(_ fullText: String, sessionID: UUID) {
        guard isLiveSession(sessionID) else {
            isTranscribingChunk = false
            return
        }
        liveText = fullText
        lastTranscribedSampleCount = streamer.drainSamples(since: Int.max).totalCount
        showDictatingToast(text: fullText, audioLevel: 0.2)
        isTranscribingChunk = false
    }

    func handleAsr4allLiveError(_ error: Error, fatal: Bool, sessionID: UUID) {
        isTranscribingChunk = false
        guard fatal, isLiveSession(sessionID) else { return }
        // Stop retrying (each retry re-runs model load + integrity hashing); stop() reports via finish.
        asr4allLiveStreamDisabled = true
        statusMessage = "Live preview unavailable: \(error.localizedDescription)"
    }

    func runWhisperLiveCycle(sessionID: UUID) {
        let sessionGen = liveSessionGeneration
        let samples = streamer.getSamplesSnapshot()
        // Track the active window start locally: the prefix commit updates committedSampleOffset
        // asynchronously on main, so reading it back later would re-transcribe (and duplicate)
        // the just-committed prefix.
        let activeStart = committedSampleOffset
        guard DictationRules.hasEnoughNewAudio(samples.count - activeStart) else { return }

        isTranscribingChunk = true
        let language = transcriptionLanguage
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performWhisperLiveStep(samples: samples, activeStart: activeStart, sessionID: sessionID, sessionGen: sessionGen, language: language)
        }
    }

    /// Background: transcribes the active sliding window with the selected Whisper model.
    func performWhisperLiveStep(samples: [Float], activeStart: Int, sessionID: UUID, sessionGen: UInt64, language: String) {
        guard let modelPath = ModelLocator.resolveModelPath(named: selectedModel) else {
            DispatchQueue.main.async { self.isTranscribingChunk = false }
            return
        }
        runWhisperLiveStep(samples: samples, activeStart: activeStart, sessionID: sessionID) { audio in
            try AudioTranscriber.shared.transcribe(
                audioData: audio,
                modelPath: modelPath,
                useDynamicContext: true,
                language: language,
                expectedGeneration: sessionGen
            )
        }
    }

    /// Background: commits a stable prefix if the window grew long, then transcribes the rest and posts it to main.
    func runWhisperLiveStep(samples: [Float], activeStart: Int, sessionID: UUID, transcribe: SliceTranscriber) {
        let windowStart = commitStablePrefixIfNeeded(samples: samples, activeStart: activeStart, sessionID: sessionID, transcribe: transcribe)
        let audio = DictationRules.trimmedAudio(Array(samples[windowStart..<samples.count]))
        do {
            let result = try transcribe(audio)
            DispatchQueue.main.async { self.applyWhisperLiveResult(result.text, totalCount: samples.count, sessionID: sessionID) }
        } catch {
            DispatchQueue.main.async { self.isTranscribingChunk = false }
        }
    }

    /// Issue 9: Sliding window & prefix stabilization.
    /// If active uncommitted audio exceeds ~6 seconds, find a natural pause and commit the prefix before it.
    /// Returns the start of the window still to transcribe (the split point once a prefix was committed).
    func commitStablePrefixIfNeeded(samples: [Float], activeStart: Int, sessionID: UUID, transcribe: SliceTranscriber) -> Int {
        let rate = DictationRules.sampleRate
        guard samples.count - activeStart >= rate * 6,
              let splitPoint = AudioLoader.findSilenceSplitPoint(samples: samples, sampleRate: rate, searchStart: activeStart + rate * 3, searchEnd: activeStart + rate * 5)
        else { return activeStart }
        guard let prefix = DictationRules.transcribePrefix(Array(samples[activeStart..<splitPoint]), with: transcribe) else { return activeStart }
        DispatchQueue.main.async { self.commitPrefix(prefix, splitPoint: splitPoint, sessionID: sessionID) }
        return splitPoint
    }

    func commitPrefix(_ prefix: String, splitPoint: Int, sessionID: UUID) {
        guard isLiveSession(sessionID) else { return }
        committedPrefixText = DictationRules.joinTranscript(prefix: committedPrefixText, active: prefix)
        committedSampleOffset = splitPoint
    }

    func applyWhisperLiveResult(_ text: String, totalCount: Int, sessionID: UUID) {
        guard isLiveSession(sessionID) else {
            isTranscribingChunk = false
            return
        }
        let activeText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = DictationRules.joinTranscript(prefix: committedPrefixText, active: activeText)
        liveText = fullText
        lastTranscribedSampleCount = totalCount
        showDictatingToast(text: fullText, audioLevel: 0.2)
        isTranscribingChunk = false
    }
}
