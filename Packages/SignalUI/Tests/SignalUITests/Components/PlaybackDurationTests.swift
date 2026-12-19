import Testing
@testable import SignalUI

@Suite struct PlaybackDurationTests {
    /// `isValidDuration`: no text (and no trap) for a duration that is not one.
    @Test func invalidDurations() {
        #expect([Double.nan, .infinity, -.infinity, -1, 1e300].allSatisfy { durationToPlaybackText($0).isEmpty })
        #expect(durationToPlaybackText(0) == "0:00" && durationToPlaybackText(3725.9) == "1:02:05")
    }
}
