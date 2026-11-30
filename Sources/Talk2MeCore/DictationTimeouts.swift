import Foundation

/// Deadlines that grow with the size of the dictation. Fixed limits sized for short
/// dictations killed long recordings on slower machines (analyzer backlog) and slower
/// models (cleanup rewrite time).
public enum DictationTimeouts {
    /// Deadline for the analyzer to drain its backlog after the key is released.
    /// An analyzer running just below realtime accumulates unprocessed audio for the
    /// whole recording, so the wait scales with recording length: half the duration
    /// covers an analyzer at two-thirds realtime, with a 30 s floor for short clips.
    public static func transcription(recordingDuration: Duration) -> Duration {
        max(.seconds(30), recordingDuration / 2)
    }

    /// The user's cleanup timeout plus one second per 50 words, because Claude rewrites
    /// the whole transcript and a long ramble needs more time than a short command.
    public static func cleanup(base: Duration, transcript: String) -> Duration {
        let words = transcript.isEmpty ? 0 : transcript.split(separator: /\s/).count
        return base + .seconds(words / 50)
    }
}
