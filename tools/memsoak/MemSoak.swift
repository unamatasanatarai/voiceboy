// Memory soak test: runs many dictations through the real AudioTranscriber and fails when the process
// footprint keeps growing. Built and run by tools/memsoak/run.sh (make memsoak); see that file for usage.
//
// Each iteration replays one recording the way AppState does: ASR4ALL models go through the incremental
// stream (step every half second of audio, then finish); whisper models through the batch transcribe().
// The process's physical footprint (what Activity Monitor shows as Memory) is sampled after each one.
// Warm-up iterations are excluded: the first runs load models and fill caches, which is growth by design.
//
// Gate (on the samples after warm-up):
//   slope   least-squares growth per iteration        <= --max-slope-kb
//   growth  mean of the last 3 minus mean of first 3  <= --max-growth-mb
//   every transcript contains --expect (so a soak that silently stopped transcribing cannot pass)
//
// Exit: 0 pass, 1 gate failed, 2 setup problem (model or audio missing).

import Darwin
import Foundation

@main
struct MemSoak {
    struct Options {
        var models = ["asr4all-s"]
        var iterations = 40
        var warmup = 5
        var audio = "deps/whisper.cpp/samples/jfk.wav"
        var expect = "country"
        var mode = "auto"  // auto | stream | batch
        var maxSlopeKB = 256.0
        var maxGrowthMB = 24.0
        var injectLeakKB = 0
        var out = "build/memsoak/report.json"
    }

    static func usage() -> Never {
        print("""
        usage: MemSoak [--models a,b] [--iterations N] [--warmup N] [--audio path] [--expect text]
                       [--mode auto|stream|batch] [--max-slope-kb N] [--max-growth-mb N]
                       [--inject-leak-kb N] [--out path]
          --models          model names in the models directory; iterations cycle through them, so two
                            models also exercise unload/reload (default asr4all-s)
          --inject-leak-kb  deliberately leak N KB per iteration, to prove the gate catches a leak
        """)
        exit(2)
    }

    static func parse() -> Options {
        var o = Options()
        var args = Array(CommandLine.arguments.dropFirst())
        func value() -> String {
            guard !args.isEmpty else { usage() }
            return args.removeFirst()
        }
        while !args.isEmpty {
            switch args.removeFirst() {
            case "--models": o.models = value().split(separator: ",").map(String.init)
            case "--iterations": o.iterations = Int(value()) ?? o.iterations
            case "--warmup": o.warmup = Int(value()) ?? o.warmup
            case "--audio": o.audio = value()
            case "--expect": o.expect = value()
            case "--mode": o.mode = value()
            case "--max-slope-kb": o.maxSlopeKB = Double(value()) ?? o.maxSlopeKB
            case "--max-growth-mb": o.maxGrowthMB = Double(value()) ?? o.maxGrowthMB
            case "--inject-leak-kb": o.injectLeakKB = Int(value()) ?? 0
            case "--out": o.out = value()
            default: usage()
            }
        }
        if o.iterations - o.warmup < 6 { print("need at least 6 iterations after warm-up"); exit(2) }
        return o
    }

    /// Physical footprint in bytes: the number Activity Monitor and jetsam use.
    static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// One dictation the way AppState runs it.
    static func dictate(_ samples: [Float], modelPath: String, stream: Bool) throws -> String {
        let t = AudioTranscriber.shared
        let gen = t.abortAndAdvanceGeneration()
        _ = t.resetAbort(ifMatchingGeneration: gen)
        let duration = Double(samples.count) / Double(AppState.sampleRate)
        guard stream else {
            let audio = AudioData(samples: samples, originalDurationSec: duration, trimmedDurationSec: duration)
            return try t.transcribe(audioData: audio, modelPath: modelPath, useDynamicContext: true,
                                    language: "en", expectedGeneration: gen).text
        }
        // Live steps: audio "arrives" half a second at a time.
        let chunk = AppState.sampleRate / 2
        var available = 0
        var first = true
        while available + chunk < samples.count {
            available += chunk
            let upTo = available
            _ = try t.stepAsr4allStream(modelPath: modelPath, restartStream: first, expectedGeneration: gen) { from in
                from < upTo ? Array(samples[from..<upTo]) : []
            }
            first = false
        }
        return try t.finishAsr4allStream(modelPath: modelPath, originalDurationSec: duration,
                                         trimmedDurationSec: duration, expectedGeneration: gen) { from in
            AppState.sampleTail(samples, from: from)
        }.text
    }

    static func slope(_ ys: [Double]) -> Double {
        let n = Double(ys.count)
        let xs = (0..<ys.count).map(Double.init)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        let num = zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +)
        let den = xs.map { ($0 - mx) * ($0 - mx) }.reduce(0, +)
        return den == 0 ? 0 : num / den
    }

    static func main() {
        let o = parse()
        let mb = { (b: Double) in String(format: "%.1f MB", b / 1_048_576) }

        var paths: [(name: String, path: String, stream: Bool)] = []
        for name in o.models {
            guard let path = AudioTranscriber.resolveExactModel(named: name) else {
                print("❌ model \(name) is not installed in \(AudioTranscriber.xdgModelsDirectory.path)")
                exit(2)
            }
            let isStream = AudioTranscriber.isAsr4allBundle(at: path)
            let stream = o.mode == "auto" ? isStream : o.mode == "stream"
            if stream && !isStream { print("❌ \(name) is not an ASR4ALL bundle; it cannot stream"); exit(2) }
            paths.append((name, path, stream))
        }
        let audio: AudioData
        do {
            audio = try AudioLoader.loadAudio(from: URL(fileURLWithPath: o.audio))
        } catch {
            print("❌ cannot load \(o.audio): \(error)")
            exit(2)
        }

        print("Memory soak: \(o.iterations) dictations (\(o.warmup) warm-up) of \(o.audio), " +
              "models \(o.models.joined(separator: ", "))")
        var samples: [UInt64] = []
        var failures: [String] = []
        var leaked: [UnsafeMutableRawPointer] = []
        let start = Date()
        for i in 0..<o.iterations {
            let m = paths[i % paths.count]
            autoreleasepool {
                do {
                    let text = try dictate(audio.samples, modelPath: m.path, stream: m.stream)
                    if !text.lowercased().contains(o.expect.lowercased()) {
                        failures.append("#\(i + 1) \(m.name): transcript lacks \"\(o.expect)\": \(text)")
                    }
                } catch {
                    failures.append("#\(i + 1) \(m.name): \(error)")
                }
            }
            if o.injectLeakKB > 0 {
                let p = UnsafeMutableRawPointer.allocate(byteCount: o.injectLeakKB * 1024, alignment: 16)
                memset(p, 1, o.injectLeakKB * 1024)  // touch it so it counts as resident
                leaked.append(p)
            }
            let f = footprint()
            samples.append(f)
            let tag = i < o.warmup ? " (warm-up)" : ""
            print(String(format: "  %3d  %@  %@%@", i + 1, m.name, mb(Double(f)), tag))
        }

        // Not `.map(Double.init)`: on UInt64 that resolves to Double(bitPattern:) and every value becomes ~0.
        let steady = samples.dropFirst(o.warmup).map { Double($0) }
        let perIteration = slope(Array(steady))
        let growth = steady.suffix(3).reduce(0, +) / 3 - steady.prefix(3).reduce(0, +) / 3
        let slopeOK = perIteration / 1024 <= o.maxSlopeKB
        let growthOK = growth / 1_048_576 <= o.maxGrowthMB
        let passed = slopeOK && growthOK && failures.isEmpty

        print("")
        print("  peak       \(mb(Double(samples.max() ?? 0)))")
        print(String(format: "  slope      %.1f KB per dictation (limit %.0f) %@", perIteration / 1024, o.maxSlopeKB,
                     slopeOK ? "✓" : "✗"))
        print(String(format: "  growth     %@ over %d dictations (limit %.0f MB) %@", mb(growth), steady.count,
                     o.maxGrowthMB, growthOK ? "✓" : "✗"))
        print("  transcripts \(o.iterations - failures.count)/\(o.iterations) correct \(failures.isEmpty ? "✓" : "✗")")
        failures.prefix(5).forEach { print("    \($0)") }
        print(String(format: "  time       %.0fs", Date().timeIntervalSince(start)))

        let report: [String: Any] = [
            "generated_at": ISO8601DateFormatter().string(from: Date()),
            "models": o.models, "audio": o.audio, "iterations": o.iterations, "warmup": o.warmup,
            "footprint_bytes": samples, "slope_bytes_per_iteration": perIteration, "growth_bytes": growth,
            "max_slope_kb": o.maxSlopeKB, "max_growth_mb": o.maxGrowthMB, "transcript_failures": failures,
            "inject_leak_kb": o.injectLeakKB, "passed": passed,
        ]
        let outURL = URL(fileURLWithPath: o.out)
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: outURL)
        }
        leaked.forEach { $0.deallocate() }
        print(passed ? "✅ Memory soak passed." : "❌ Memory soak failed.")
        exit(passed ? 0 : 1)
    }
}
