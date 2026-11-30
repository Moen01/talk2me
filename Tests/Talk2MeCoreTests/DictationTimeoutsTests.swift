import Foundation
import Testing
@testable import Talk2MeCore

struct DictationTimeoutsTests {
    @Test func shortRecordingKeepsTheTranscriptionFloor() {
        #expect(DictationTimeouts.transcription(recordingDuration: .seconds(5)) == .seconds(30))
        #expect(DictationTimeouts.transcription(recordingDuration: .seconds(60)) == .seconds(30))
    }

    @Test func longRecordingScalesTheTranscriptionDeadline() {
        #expect(DictationTimeouts.transcription(recordingDuration: .seconds(180)) == .seconds(90))
        #expect(DictationTimeouts.transcription(recordingDuration: .seconds(369)) == .seconds(369) / 2)
    }

    @Test func shortTranscriptKeepsTheCleanupBase() {
        #expect(DictationTimeouts.cleanup(base: .seconds(15), transcript: "a few words only") == .seconds(15))
        #expect(DictationTimeouts.cleanup(base: .seconds(15), transcript: "") == .seconds(15))
    }

    @Test func longTranscriptGrowsTheCleanupDeadline() {
        let words = Array(repeating: "word", count: 462).joined(separator: " ")
        #expect(DictationTimeouts.cleanup(base: .seconds(15), transcript: words) == .seconds(24))
    }

    @Test func cleanupCountsWordsAcrossNewlines() {
        let words = Array(repeating: "word", count: 100).joined(separator: "\n")
        #expect(DictationTimeouts.cleanup(base: .seconds(15), transcript: words) == .seconds(17))
    }
}
