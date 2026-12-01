import AppKit
import AVFAudio
import AVFoundation
import Combine
import Foundation
import Talk2MeCore

/// Runs one dictation at a time: hold key → record → on-device transcript → Claude cleanup → paste.
@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable {
        case idle, recording, transcribing, cleaning, inserting
    }

    private(set) var phase: Phase = .idle { didSet { changed() } }
    private(set) var isHandsFree = false { didSet { changed() } }
    private(set) var lastResult = "No dictation yet." { didSet { changed() } }
    private var prepareError: String? { didSet { changed() } }
    /// For the menu bar; SwiftUI views observe the controller instead.
    var onChange: (() -> Void)?
    /// Microphone loudness (0...1) while recording, on the main thread.
    var onLevel: ((Float) -> Void)?
    /// Routes orchestrator dictations. Set by AppDelegate after creating OrchestratorController.
    var sendToOrchestrator: ((String) async -> String)?
    /// "Prompt N" while actively recording into a slot; nil otherwise.
    private(set) var recordingTargetLabel: String? { didSet { changed() } }
    /// Zero-based slot index while recording into a slot; nil otherwise. Always in sync with recordingTargetLabel.
    private(set) var recordingSlotIndex: Int?
    /// Zero-based slot index whose text is on the clipboard, nil when cleared or overwritten.
    private(set) var armedSlotIndex: Int? { didSet { changed() } }

    private func changed() {
        objectWillChange.send()
        onChange?()
    }

    /// Sets both slot-capture properties together so they can never drift.
    private func setSlotCapture(slotIndex: Int?) {
        recordingSlotIndex = slotIndex
        recordingTargetLabel = slotIndex.map { "Prompt \($0 + 1)" }
    }

    var holdKeyName: String { KeyboardLayout.name(of: settings.holdKey) }

    var readiness: String {
        if let prepareError { return "Dictation unavailable: \(prepareError)" }
        guard let prepared else { return "Preparing on-device dictation…" }
        return "Ready: hold \(holdKeyName) to dictate (\(prepared.locale.identifier))."
    }

    private let settings: AppSettings
    private let capture = AudioCapture()
    private let inserter = TextInserter()
    private var machine = HotkeyStateMachine()
    private var prepared: (localeID: String, locale: Locale, format: AVAudioFormat)? { didSet { changed() } }
    private var current: (session: DictationSession, started: Task<Error?, Never>,
                          startedAt: ContinuousClock.Instant)?
    private var cachedAPIKey: String?

    /// Audio after the hold key is released, so the last word is not clipped.
    private let releaseTail: Duration = .milliseconds(150)

    init(settings: AppSettings) {
        self.settings = settings
    }

    /// Key presses matter only while a shortcut key is down or hands-free mode is on.
    var wantsKeyEvents: Bool {
        switch machine.state {
        case .holding, .tapping, .handsFree: true
        case .idle, .awaitingRelease: false
        }
    }

    var handsFreeKeyName: String { KeyboardLayout.name(of: settings.handsFreeKey) }

    // MARK: - Setup

    func prepareDictation() async {
        let id = settings.localeID
        prepared = nil
        prepareError = nil
        do {
            let (locale, format) = try await OnDeviceDictation.prepare(locale: Locale(identifier: id))
            prepared = (id, locale, format)
        } catch {
            prepareError = error.localizedDescription
        }
    }

    func updateAPIKeyCache(_ key: String?) {
        cachedAPIKey = key
    }

    // MARK: - Hotkey input

    func shortcutChanged(_ roles: ShortcutRoles, down: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        perform(down ? machine.shortcutDown(roles, at: now) : machine.shortcutUp(roles, at: now))
    }

    /// The user picked different shortcuts: drop any recording tied to the old ones.
    func shortcutsWereReplaced() {
        if phase == .recording { cancelRecording() }
        machine.reset()
        isHandsFree = false
        changed()
    }

    /// Returns true when the key was used (Enter finishing or Escape discarding hands-free)
    /// and should not reach the app being typed in.
    func keyDown(_ keyCode: Int64) -> Bool {
        let wasHandsFree = machine.state == .handsFree
        let action = machine.otherKeyDown(keyCode, at: ProcessInfo.processInfo.systemUptime)
        perform(action)
        return wasHandsFree && action != nil
    }

    /// Called from the event tap, which macOS turns off if it answers slowly and which delays
    /// every key press until it returns. The state machine has already decided; starting the
    /// microphone and updating the UI wait for the next main-loop turn, in order.
    private func perform(_ action: HotkeyStateMachine.Action?) {
        DispatchQueue.main.async { [self] in
            switch action {
            case .startRecording(let target):
                pendingTarget = target
                startRecording()
            case .stopRecording: stopRecording()
            case .cancelRecording: cancelRecording()
            case .arm(let target):
                // Cancel the recording started by the arming tap before arming the slot.
                cancelRecording()
                if case .promptSlot(let n) = target { armSlot(n) }
            case nil: break
            }
            isHandsFree = machine.state == .handsFree
        }
    }

    /// The target the current recording is for. Consumed by the orchestrator in Task 9.
    private var pendingTarget: HotkeyStateMachine.RecordingTarget = .focusedApp

    // MARK: - Recording

    private func startRecording() {
        guard phase == .idle else {
            // Still finishing the previous dictation.
            machine.reset()
            // Refused start must not leave an orchestrator target armed.
            pendingTarget = .focusedApp
            setSlotCapture(slotIndex: nil)
            return
        }
        guard let prepared, prepared.localeID == settings.localeID else {
            lastResult = "Not ready yet: \(readiness)"
            machine.reset()
            setSlotCapture(slotIndex: nil)
            Task { await prepareDictation() }
            return
        }
        let session = DictationSession(locale: prepared.locale, format: prepared.format,
                                        hints: settings.recognizerHints)
        do {
            try capture.start { [weak self] buffer in
                session.append(buffer)
                let level = AudioCapture.level(of: buffer)
                DispatchQueue.main.async { self?.onLevel?(level) }
            }
        } catch {
            lastResult = "Microphone error: \(error.localizedDescription)"
            machine.reset()
            return
        }
        let started = Task<Error?, Never> {
            do { try await session.start(); return nil } catch { return error }
        }
        current = (session, started, ContinuousClock().now)
        // Show "Prompt N" in the menu bar while recording into a slot.
        if case .promptSlot(let n) = pendingTarget {
            setSlotCapture(slotIndex: n)
        } else {
            setSlotCapture(slotIndex: nil)
        }
        phase = .recording
    }

    private func cancelRecording() {
        capture.stop()
        if let current {
            // Cancelling before the analyzer has started would race its start.
            Task {
                _ = await current.started.value
                await current.session.cancel()
            }
        }
        current = nil
        // A cancelled recording must not leave an orchestrator target visible to the next recording.
        pendingTarget = .focusedApp
        setSlotCapture(slotIndex: nil)
        if phase == .recording { phase = .idle }
    }

    private func stopRecording() {
        guard let current else {
            // The start was refused (e.g. the previous dictation is still being cleaned up): leave that phase alone.
            if phase == .recording { phase = .idle }
            return
        }
        self.current = nil
        // Consume the target now so it cannot be overwritten by a concurrent startRecording.
        let target = pendingTarget
        pendingTarget = .focusedApp
        setSlotCapture(slotIndex: nil)
        phase = .transcribing
        let recordingDuration = ContinuousClock().now - current.startedAt
        Task {
            await finish(current.session, started: current.started, target: target,
                         recordingDuration: recordingDuration)
        }
    }

    private func finish(_ session: DictationSession, started: Task<Error?, Never>,
                        target: HotkeyStateMachine.RecordingTarget,
                        recordingDuration: Duration) async {
        try? await Task.sleep(for: releaseTail)
        capture.stop()

        // A stuck analyzer would block every later dictation; cancelling it makes finish() return.
        // The deadline scales with the recording, since a below-realtime analyzer leaves a backlog.
        let watchdog = Task {
            try await Task.sleep(for: DictationTimeouts.transcription(recordingDuration: recordingDuration))
            await session.cancel()
        }
        defer { watchdog.cancel() }

        if let error = await started.value {
            lastResult = "Transcription could not start: \(error.localizedDescription)"
            phase = .idle
            return
        }
        let raw: String
        do {
            raw = try await session.finish()
        } catch {
            lastResult = "Transcription failed: \(error.localizedDescription)"
            phase = .idle
            return
        }
        guard session.receivedAudio else {
            // After an update macOS can still report access as granted while sending no audio,
            // because the permission belongs to the old build's signature.
            let device = AVCaptureDevice.default(for: .audio)?.localizedName ?? "the microphone"
            lastResult = Permissions.microphoneStatus == .granted
                ? "No sound from \(device). If Talk2Me was just updated, allow it again in System Settings > Privacy & Security > Microphone. Otherwise hold the key a little longer."
                : "No microphone access. Allow Talk2Me in System Settings > Privacy & Security > Microphone."
            phase = .idle
            return
        }
        guard !raw.isEmpty else {
            lastResult = "Heard nothing."
            phase = .idle
            return
        }

        // Orchestrate path: apply dictionary, skip snippets and cleanup, send to the orchestrator session.
        if target == .orchestrator {
            let transcript = PersonalDictionary.apply(settings.dictionary, to: raw)
            phase = .inserting
            lastResult = await sendToOrchestrator?(transcript) ?? "Orchestrate is not wired up."
            phase = .idle
            return
        }

        // Prompt-slot capture: run full cleanup, then store instead of pasting. Skip snippets.
        if case .promptSlot(let n) = target {
            phase = .cleaning
            let transcript = PersonalDictionary.apply(settings.dictionary, to: raw)
            let outcome = await CleanupRouter.run(
                transcript: transcript,
                backend: makeBackend(),
                model: settings.model,
                instructions: settings.cleanupInstructions,
                timeout: DictationTimeouts.cleanup(base: .seconds(settings.timeoutSeconds),
                                                   transcript: transcript)
            )
            let slot = PromptSlot(text: outcome.text, savedAt: Date())
            settings.promptSlots[n] = slot
            // A fresh recording into this slot replaces whatever was armed — the old clipboard text
            // is stale now regardless of what else the user may have copied.
            if armedSlotIndex == n { armedSlotIndex = nil }
            let wordCount = slot.wordCount
            if outcome.cleaned {
                lastResult = "Saved to Prompt \(n + 1) (\(wordCount) words)."
            } else if let failure = outcome.failure {
                lastResult = "Saved to Prompt \(n + 1) (\(wordCount) words), raw transcript (\(failure))."
            } else {
                lastResult = "Saved to Prompt \(n + 1) (\(wordCount) words), raw transcript."
            }
            phase = .idle
            return
        }

        if let snippet = Snippets.match(settings.snippets, transcript: raw) {
            phase = .inserting
            lastResult = await run(snippet)
            phase = .idle
            return
        }

        phase = .cleaning
        // Replaced before cleanup, so a raw paste (cleanup off or failed) still uses the dictionary.
        let transcript = PersonalDictionary.apply(settings.dictionary, to: raw)
        let outcome = await CleanupRouter.run(
            transcript: transcript,
            backend: makeBackend(),
            model: settings.model,
            instructions: settings.cleanupInstructions,
            timeout: DictationTimeouts.cleanup(base: .seconds(settings.timeoutSeconds),
                                               transcript: transcript)
        )

        phase = .inserting
        let inserted = await inserter.insert(outcome.text)
        lastResult = describe(outcome, inserted)
        phase = .idle
    }

    // MARK: - Snippets

    /// Returns the line shown in the menu bar.
    private func run(_ snippet: Snippet) async -> String {
        let name = "\"\(snippet.trigger.trimmingCharacters(in: .whitespacesAndNewlines))\""
        switch snippet.kind {
        case .openLink:
            guard let url = snippet.url, NSWorkspace.shared.open(url) else {
                return "Snippet \(name): could not open \"\(snippet.value)\"."
            }
            return "Snippet \(name): opened \(url.absoluteString)."
        case .runShortcut:
            return runShortcut(named: snippet.value.trimmingCharacters(in: .whitespacesAndNewlines), for: name)
        case .insertText:
            switch await inserter.insert(snippet.value) {
            case .pasted: return "Snippet \(name): pasted."
            case .copiedOnly(let reason): return "Snippet \(name): \(reason)"
            }
        }
    }

    /// Starts the shortcut and returns at once, since a shortcut can run for a long time.
    /// The menu bar line is updated again when it ends.
    private func runShortcut(named shortcut: String, for name: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = ["run", shortcut]
        process.terminationHandler = { [weak self] process in
            let succeeded = process.terminationStatus == 0
            DispatchQueue.main.async {
                self?.lastResult = succeeded
                    ? "Snippet \(name): shortcut \"\(shortcut)\" finished."
                    : "Snippet \(name): shortcut \"\(shortcut)\" failed. Check that it exists in the Shortcuts app."
            }
        }
        do {
            try process.run()
        } catch {
            return "Snippet \(name): could not run Shortcuts: \(error.localizedDescription)"
        }
        return "Snippet \(name): running shortcut \"\(shortcut)\"…"
    }

    // MARK: - Prompt bank

    /// Arms slot n: writes its text to the clipboard so the user can Cmd+V it anywhere.
    /// An empty slot shows a status message instead.
    private func armSlot(_ n: Int) {
        let slot = settings.promptSlots[n]
        guard !slot.isEmpty else {
            lastResult = "Prompt \(n + 1) is empty."
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(slot.text, forType: .string)
        armedSlotIndex = n
        lastResult = "Prompt \(n + 1) armed — Cmd+V to paste."
    }

    /// Clears `armedSlotIndex` when the clipboard no longer holds the armed slot's text
    /// (the user copied something else). Called periodically by StatusBarController.
    func refreshArmedState() {
        // TextInserter holds dictation text on the clipboard for ~500 ms (snapshot→paste→restore).
        // The string compare would fail mid-cycle and wrongly disarm the slot, so skip the check.
        guard phase != .inserting else { return }
        guard let n = armedSlotIndex else { return }
        // String compare is the source of truth; changeCount is bumped by TextInserter's
        // restore cycle while preserving the armed text, so we must not use it.
        if NSPasteboard.general.string(forType: .string) != settings.promptSlots[n].text {
            armedSlotIndex = nil
        }
    }

    // MARK: - Cleanup

    func makeBackend() -> (any CleanupBackend)? {
        switch settings.backend {
        case .off:
            return nil
        case .claudeCode:
            guard let path = ClaudeCodeBackend.locate(customPath: settings.claudePath) else {
                return MissingClaudeCode()
            }
            return ClaudeCodeBackend(executable: path)
        case .apiKey:
            let key = cachedAPIKey
            return AnthropicMessagesBackend { key }
        }
    }

    private func describe(_ outcome: CleanupOutcome, _ inserted: TextInserter.Outcome) -> String {
        let seconds = String(format: "%.1f", Double(outcome.duration.components.seconds)
            + Double(outcome.duration.components.attoseconds) / 1e18)
        var parts: [String] = []
        switch inserted {
        case .pasted: parts.append("Pasted")
        case .copiedOnly(let reason): parts.append(reason)
        }
        if outcome.cleaned {
            parts.append("cleaned by \(settings.model.displayName) in \(seconds) s.")
        } else if let failure = outcome.failure {
            parts.append("raw transcript (\(failure))")
        } else {
            parts.append("raw transcript.")
        }
        return parts.joined(separator: ", ")
    }
}

/// Stands in when Claude Code can't be found, so the router reports why instead of silently skipping.
private struct MissingClaudeCode: CleanupBackend {
    func cleanUp(_ transcript: String, model: ClaudeModel, instructions: String) async throws -> String {
        throw CleanupError.claudeNotFound
    }
}
