import Foundation

/// After recording stops: paste the live text or run the final pass, then deliver the transcript.
extension AppState {
    func finishStoppedSession(samples: [Float], sessionID: UUID, finalizeGen: UInt64) {
        persistRecordingIfEnabled(samples)
        // Guard against zero recorded audio
        guard !samples.isEmpty else {
            finishWithoutAudio()
            return
        }
        guard !handOffLivePreviewOnStop(totalSamples: samples.count) else { return }
        startFinalPass(samples: samples, sessionID: sessionID, finalizeGen: finalizeGen)
    }

    /// Save recording in chosen recordings directory only if explicitly enabled (Issue 10)
    func persistRecordingIfEnabled(_ samples: [Float]) {
        if saveRecordingsToDisk && !samples.isEmpty {
            _ = streamer.saveWav(samples: samples, to: self.recordingsDirectory)
        }
    }

    private func finishWithoutAudio() {
        activeSessionID = nil
        AudioTranscriber.shared.cancelAsr4allStreamAsync()
        ToastWindowController.shared.hideToast()
        statusMessage = "No audio detected"
    }

    /// When Post-processing is OFF (!enableFinalizing): pastes the live transcript instantly if it already covers
    /// all recorded audio and returns true. Otherwise the words spoken after the last live cycle would be dropped,
    /// so the caller flushes the uncommitted tail (fast: at most a few seconds of audio) without the "Finalizing..." UI.
    /// When Post-processing is ON: shows the "Finalizing..." UI and returns false so a full final pass runs.
    func handOffLivePreviewOnStop(totalSamples: Int) -> Bool {
        let currentLive = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !enableFinalizing else {
            statusMessage = "Processing final transcript..."
            ToastWindowController.shared.showToast(status: "Finalizing...", text: liveText, audioLevel: 0.0)
            return false
        }
        guard DictationRules.shouldPasteLivePreviewOnStop(
            enableFinalizing: enableFinalizing,
            usingIncrementalAsr4allStream: usingIncrementalAsr4allStream,
            totalSamples: totalSamples,
            lastTranscribedSampleCount: lastTranscribedSampleCount,
            liveText: currentLive
        ) else { return false }
        activeSessionID = nil
        AudioTranscriber.shared.cancelAsr4allStreamAsync()
        lastTranscript = currentLive
        statusMessage = "Pasted live transcript"
        ToastWindowController.shared.hideToast {
            TextPaster.paste(text: currentLive, copyToClipboard: self.copyToClipboard)
        }
        return true
    }

    /// Runs the finalizing/flush pass asynchronously; expectedGeneration: finalizeGen safely resets abort inside queue.sync.
    private func startFinalPass(samples: [Float], sessionID: UUID, finalizeGen: UInt64) {
        let language = transcriptionLanguage
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performFinalPass(samples: samples, sessionID: sessionID, finalizeGen: finalizeGen, language: language)
        }
    }

    /// Background: resolves the model and computes the final transcript.
    private func performFinalPass(samples: [Float], sessionID: UUID, finalizeGen: UInt64, language: String) {
        guard let modelPath = ModelLocator.resolveModelPath(named: selectedModel) else {
            DispatchQueue.main.async { self.reportMissingModelOnStop(sessionID: sessionID) }
            return
        }
        deliverFinalPass(sessionID: sessionID) {
            try self.finalTranscript(samples: samples, modelPath: modelPath, finalizeGen: finalizeGen, language: language)
        }
    }

    /// Background: runs the final pass and hands its transcript (or error) to the main thread.
    func deliverFinalPass(sessionID: UUID, compute: () throws -> (text: String, result: TranscriptionResult)) {
        do {
            let output = try compute()
            DispatchQueue.main.async { self.deliverFinalTranscript(output.text, result: output.result, sessionID: sessionID) }
        } catch {
            DispatchQueue.main.async { self.handleFinalPassError(error, sessionID: sessionID) }
        }
    }

    private func finalTranscript(samples: [Float], modelPath: String, finalizeGen: UInt64, language: String) throws -> (text: String, result: TranscriptionResult) {
        if ModelCatalog.isAsr4allBundle(at: modelPath) {
            return try finishAsr4allFinalPass(samples: samples, modelPath: modelPath, finalizeGen: finalizeGen)
        }
        return try whisperFinalTranscript(samples: samples) { audio in
            try AudioTranscriber.shared.transcribe(
                audioData: audio,
                modelPath: modelPath,
                useDynamicContext: true,
                language: language,
                expectedGeneration: finalizeGen
            )
        }
    }

    private func finishAsr4allFinalPass(samples: [Float], modelPath: String, finalizeGen: UInt64) throws -> (text: String, result: TranscriptionResult) {
        let dur = Double(samples.count) / Double(DictationRules.sampleRate)
        let result = try AudioTranscriber.shared.finishAsr4allStream(
            modelPath: modelPath,
            tierName: "stream_c16r4",
            originalDurationSec: dur,
            trimmedDurationSec: dur,
            expectedGeneration: finalizeGen,
            sampleSliceProvider: { fromOffset in DictationRules.sampleTail(samples, from: fromOffset) }
        )
        return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), result)
    }

    /// Whisper final pass: with a committed prefix only the remaining uncommitted tail audio is transcribed.
    func whisperFinalTranscript(samples: [Float], transcribe: SliceTranscriber) throws -> (text: String, result: TranscriptionResult) {
        let window = DictationRules.finalTranscriptionWindow(samples: samples, committedOffset: committedSampleOffset, committedPrefix: committedPrefixText)
        let result = try transcribe(DictationRules.trimmedAudio(window.samples))
        let activeText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (DictationRules.joinTranscript(prefix: window.prefix, active: activeText), result)
    }

    func reportMissingModelOnStop(sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        showTransientError(status: "No speech model found", toastStatus: "No speech model found", text: "Download a model in settings to enable dictation.")
    }

    func deliverFinalTranscript(_ finalText: String, result: TranscriptionResult, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        lastTranscript = finalText

        if DictationRules.isPasteableTranscript(finalText) {
            statusMessage = "Done • \(result.humanReadableLatency) (\(result.humanReadableDuration))"
            // Close the toast BEFORE typing/pasting text into the active app
            ToastWindowController.shared.hideToast {
                TextPaster.paste(text: finalText, copyToClipboard: self.copyToClipboard)
            }
        } else {
            statusMessage = "No speech detected"
            ToastWindowController.shared.showToast(status: "No speech detected", text: "", audioLevel: 0.0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                ToastWindowController.shared.hideToast()
            }
        }
    }

    func handleFinalPassError(_ error: Error, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        ToastWindowController.shared.hideToast()
        statusMessage = DictationRules.finalPassErrorMessage(error)
    }
}
