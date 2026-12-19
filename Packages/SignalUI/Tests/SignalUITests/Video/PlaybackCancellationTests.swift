import AVFAudio
import Testing
@testable import SignalUI

private actor PlaybackGate {
    var entered = false
    var open = false
    var waiting: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true
        arrive()
        if open { return }
        await withCheckedContinuation { waiting = $0 }
    }
    enum Failure: Error { case neverEntered }
    private var finished = false
    private var arrival: CheckedContinuation<Void, Never>?
    /// Waits for `hold()`, or for the operation to end without it. There is no time limit: other
    /// suites can keep the main actor, which the engine needs, busy for minutes.
    func waitUntilEntered() async throws {
        if !entered, !finished { await withCheckedContinuation { arrival = $0 } }
        guard entered else { throw Failure.neverEntered }
    }
    /// The operation that should have reached `hold()` has ended.
    func finish() { finished = true; arrive() }
    private func arrive() { arrival?.resume(); arrival = nil }
    func release() { open = true; waiting?.resume(); waiting = nil }
}

private actor RewindHeldVideo: VideoFrameSource {
    let gate: PlaybackGate
    init(_ gate: PlaybackGate) { self.gate = gate }
    func frames(_ count: Int) async throws -> [VideoPlanes] { [] }
    func seek(to seconds: Double) async throws { await gate.hold() }
}

@MainActor @Suite struct PlaybackCancellationTests {
    @Test(arguments: ["unload", "pause", "replace"])
    func cancelledRewindCannotRestartPlayback(_ change: String) async throws {
        let gate = PlaybackGate()
        let engine = VideoPlaybackEngine(now: { 0 }, autoDrive: false)
        await engine.load(RewindHeldVideo(gate), duration: 1, rotation: 0)
        let playing = Task { await engine.play(); await gate.finish() }
        do {
            try await gate.waitUntilEntered()
            switch change {
            case "unload": await engine.unload()
            case "pause": engine.pause()
            default: await engine.load(FakeVideo(count: 12), duration: 1, rotation: 0)
            }
            await gate.release()
            await playing.value
            #expect(!engine.isPlaying, "cancelled playback restarted after \(change)")
            if change == "unload" { #expect(!engine.isLoaded) }
        } catch { await gate.release(); await playing.value; throw error }
    }

    @Test func cancelledAudioLoadCannotInstallItsSource() async throws {
        let gate = PlaybackGate()
        let engine = AudioPlaybackEngine(offlineFormat: AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!)
        let loading = Task {
            defer { Task { await gate.finish() } }
            try await engine.load { start, count in
                await gate.hold()
                return PCMChunk(sampleRate: 48000, channels: 2, totalFrames: 100, startFrame: start,
                                samples: Array(repeating: 0, count: min(count, 100) * 2))
            }
        }
        do {
            try await gate.waitUntilEntered()
            engine.pause()
            await gate.release()
            try await loading.value
            #expect(!engine.isLoaded, "cancelled load installed a late source")
            #expect(!engine.isPlaying)
            try await engine.load { start, count in
                PCMChunk(sampleRate: 48000, channels: 2, totalFrames: 100, startFrame: start,
                         samples: Array(repeating: 0, count: min(count, 100) * 2))
            }
            #expect(engine.isLoaded, "a new load after cancellation must succeed")
        } catch { await gate.release(); _ = await loading.result; throw error }
    }
}
