/**
 * [INPUT]: Uses SoundCueKind, EventSoundSettingsCopy, ToneSynth, Chime, SoundCuePlayer, AppSettings, AppModel, AutoContinue, ThreadRuntime, and Settings views.
 * [OUTPUT]: Verifies WAV synthesis bounds, distinct cue recipes, settings persistence and forced-default handling, hidden per-event Settings rows, cooldown coalescing, runtime/Hydra/limit sound triggers, and 2,500-task concurrency bounds.
 * [POS]: Covers unit, integration, and high-concurrency invariants for event-distinct sound cues.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation
import os
import SwiftUI
import UserNotifications
import XCTest

@testable import Ensembyte

final class SoundCueTests: XCTestCase {
    // MARK: - Unit Tests (Synthesis, Distinction, Bounds, Persistence, Cooldown)

    @MainActor
    func testEverySoundCueHasUniqueChimeRecipeAndProducesValidMonoWAVData() throws {
        var recipes = Set<Chime>()
        for cue in SoundCueKind.allCases {
            XCTAssertFalse(cue.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(cue.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(cue.symbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            let chime = Chime.chime(for: cue)
            XCTAssertTrue(recipes.insert(chime).inserted, "SoundCueKind.\(cue.rawValue) must have a unique Chime recipe")

            let data = ToneSynth.wave(notes: chime.notes, partials: chime.partials, duration: chime.duration)
            XCTAssertGreaterThan(data.count, 44)
            XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
            XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
            XCTAssertEqual(String(decoding: data[12..<16], as: UTF8.self), "fmt ")
            XCTAssertEqual(String(decoding: data[36..<40], as: UTF8.self), "data")

            let sampleBytes = data.dropFirst(44)
            let nonZeroSamples = stride(from: 0, to: sampleBytes.count - 1, by: 2).contains { offset in
                let idx = sampleBytes.startIndex + offset
                return sampleBytes[idx] != 0 || sampleBytes[idx + 1] != 0
            }
            XCTAssertTrue(nonZeroSamples, "WAV output for \(cue.rawValue) must not be pure silence")
        }
    }

    func testToneSynthSafelyHandlesZeroNegativeNanAndOutOfBoundsInputs() {
        let degenerateCases: [([ToneSynth.Note], [ToneSynth.Partial], Double)] = [
            ([], [], 0),
            ([], [], -1.0),
            ([ToneSynth.Note(frequency: 440, onset: 0, level: 1)], [ToneSynth.Partial(multiple: 1, level: 1, decay: 0.1)], 0.01),
            ([ToneSynth.Note(frequency: 440, onset: 5.0, level: 1)], [ToneSynth.Partial(multiple: 1, level: 1, decay: 0.1)], 0.2),
            ([ToneSynth.Note(frequency: .nan, onset: -2.0, level: .infinity)], [ToneSynth.Partial(multiple: 1, level: .nan, decay: 0)], 0.2),
        ]

        for (notes, partials, duration) in degenerateCases {
            let wav = ToneSynth.wave(notes: notes, partials: partials, duration: duration)
            XCTAssertGreaterThanOrEqual(wav.count, 44)
            XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        }
    }

    @MainActor
    func testAppSettingsPersistsMasterSoundPreferencesAndIgnoresCorruptDefaults() throws {
        let suiteName = "SoundCueSettingsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = AppSettings(defaults: defaults)
        XCTAssertTrue(initial.chimeWhenFinished)
        XCTAssertTrue(initial.settleSound)
        for cue in SoundCueKind.allCases {
            XCTAssertTrue(initial.isSoundEnabled(for: cue))
        }

        // Turning master event sound off mutes all event cues while preserving independent settleSound.
        initial.chimeWhenFinished = false
        let reloadedMuted = AppSettings(defaults: defaults)
        for cue in SoundCueKind.eventCues {
            XCTAssertFalse(reloadedMuted.isSoundEnabled(for: cue))
        }
        XCTAssertTrue(reloadedMuted.isSoundEnabled(for: .settle))

        // Corrupt non-array/unknown legacy disabledSoundCues defaults must never block automatic playback.
        defaults.set(["unknown_future_cue", SoundCueKind.usageLimit.rawValue, SoundCueKind.error.rawValue], forKey: "disabledSoundCues")
        defaults.set(true, forKey: "chimeWhenFinished")
        let resilient = AppSettings(defaults: defaults)
        XCTAssertTrue(resilient.isSoundEnabled(for: .usageLimit))
        XCTAssertTrue(resilient.isSoundEnabled(for: .error))
        XCTAssertTrue(resilient.isSoundEnabled(for: .approval))

        resilient.settleSound = false
        let reloadedSettleOff = AppSettings(defaults: defaults)
        XCTAssertFalse(reloadedSettleOff.isSoundEnabled(for: .settle))
        reloadedSettleOff.settleSound = true
        let reloadedSettleOn = AppSettings(defaults: defaults)
        XCTAssertTrue(reloadedSettleOn.isSoundEnabled(for: .settle))
    }

    @MainActor
    func testAppSettingsAutomaticallyEnablesAllEventCuesIgnoringLegacyDisabledList() throws {
        let suiteName = "SoundCueAutoEnableTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(SoundCueKind.eventCues.map(\.rawValue) + ["unknown_future_cue"], forKey: "disabledSoundCues")
        defaults.set(true, forKey: "chimeWhenFinished")

        let settings = AppSettings(defaults: defaults)
        for cue in SoundCueKind.eventCues {
            XCTAssertTrue(settings.isSoundEnabled(for: cue), "Event cue \(cue.rawValue) must play automatically when Event sound effects is enabled")
        }
        XCTAssertNil(defaults.object(forKey: "disabledSoundCues"), "Legacy per-cue disable list should be cleared cleanly on load")

        settings.chimeWhenFinished = false
        for cue in SoundCueKind.eventCues {
            XCTAssertFalse(settings.isSoundEnabled(for: cue), "Master switch off must mute \(cue.rawValue)")
        }
        XCTAssertTrue(settings.isSoundEnabled(for: .settle), "Settle sound stays independent from master event toggle")
    }

    @MainActor
    func testGeneralSettingsHidesPerEventSoundRowsAndRestoreDefaults() throws {
        // Pure unit verification of the shared presentation contract and General settings keywords.
        let copy = EventSoundSettingsCopy.default
        XCTAssertEqual(copy.title, "Event sound effects")
        XCTAssertFalse(copy.detail(isEnabled: false).contains("customize individual chimes"))
        XCTAssertEqual(copy.detail(isEnabled: false), "All event sound effects are muted")
        XCTAssertTrue(copy.detail(isEnabled: true).contains("automatically"))

        let generalKeywords = SettingsPage.general.keywords
        XCTAssertTrue(generalKeywords.contains("sound"))
        XCTAssertTrue(generalKeywords.contains("chime"))
        XCTAssertTrue(generalKeywords.contains("settle"))
        XCTAssertFalse(generalKeywords.contains { $0.localizedCaseInsensitiveContains("preview") })
        XCTAssertFalse(generalKeywords.contains { $0.localizedCaseInsensitiveContains("restore") })
        XCTAssertFalse(generalKeywords.contains { $0.localizedCaseInsensitiveContains("customize") })

        let suiteName = "SoundCueConversationUITests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)

        for enabled in [true, false] {
            settings.chimeWhenFinished = enabled
            settings.settleSound = enabled
            Self.assertSoundSettingsSnapshot(Self.inspectViewTree(ConversationSettingsSection(settings: settings).body), expectEnabled: enabled, includesFullPage: false)
            Self.assertSoundSettingsSnapshot(Self.inspectViewTree(GeneralSettingsContent(settings: settings).body), expectEnabled: enabled, includesFullPage: true)
        }
    }

    private struct ReflectedRow {
        let title: String
        let isDirectSettingsSwitch: Bool
        let controlTypes: [String]
        let controlStrings: [String]
    }

    private struct ReflectedViewSnapshot {
        var strings: [String] = []
        var typeNames: [String] = []
        var rows: [ReflectedRow] = []
    }

    @MainActor
    private static func assertSoundSettingsSnapshot(_ snapshot: ReflectedViewSnapshot, expectEnabled: Bool, includesFullPage: Bool) {
        XCTAssertTrue(snapshot.strings.contains("Event sound effects"), "Missing Event sound effects. Found: \(snapshot.strings)")
        XCTAssertTrue(snapshot.strings.contains(EventSoundSettingsCopy.default.detail(isEnabled: expectEnabled)))
        XCTAssertFalse(snapshot.typeNames.contains { $0.contains("EventSoundCueRow") })
        XCTAssertFalse(snapshot.strings.contains("Restore defaults"))
        XCTAssertFalse(snapshot.strings.contains { $0.contains("customize individual chimes") })
        XCTAssertFalse(snapshot.strings.contains { $0.localizedCaseInsensitiveContains("Preview") && $0.localizedCaseInsensitiveContains("sound") })
        XCTAssertFalse(snapshot.strings.contains { $0.contains("speaker.wave") })

        for cue in SoundCueKind.eventCues {
            XCTAssertFalse(snapshot.strings.contains { $0 == cue.title || $0.contains(cue.title) }, "Unexpected per-event row '\(cue.title)'")
            XCTAssertFalse(snapshot.strings.contains { $0.contains(cue.detail) }, "Unexpected per-event detail '\(cue.title)'")
            XCTAssertFalse(snapshot.strings.contains { $0.contains("Preview \(cue.title) sound") })
        }

        let eventRow = snapshot.rows.first { $0.title == EventSoundSettingsCopy.default.title }
        XCTAssertNotNil(eventRow)
        XCTAssertEqual(eventRow?.isDirectSettingsSwitch, true)
        XCTAssertFalse(eventRow?.controlTypes.contains { $0.contains("Button") } ?? true)
        XCTAssertFalse(eventRow?.controlStrings.contains("Restore defaults") ?? true)

        if includesFullPage {
            for section in ["New threads", "Conversation", "Projects", "Finished threads"] {
                XCTAssertTrue(snapshot.strings.contains(section), "Missing General settings section '\(section)'")
            }
            XCTAssertTrue(snapshot.strings.contains("Sound when settling"))
            XCTAssertTrue(snapshot.strings.contains("A small note as the thread settles"))
            let settleRow = snapshot.rows.first { $0.title == "Sound when settling" }
            XCTAssertNotNil(settleRow)
            XCTAssertEqual(settleRow?.isDirectSettingsSwitch, true)
            XCTAssertFalse(settleRow?.controlTypes.contains { $0.contains("Button") } ?? true)
        }
    }

    @MainActor
    private static func inspectViewTree(_ value: Any) -> ReflectedViewSnapshot {
        var snapshot = ReflectedViewSnapshot()
        var visitedObjects: Set<ObjectIdentifier> = []
        inspectViewNode(value, into: &snapshot, visitedObjects: &visitedObjects, depth: 0)
        return snapshot
    }

    @MainActor
    private static func inspectViewNode(_ value: Any, into snapshot: inout ReflectedViewSnapshot, visitedObjects: inout Set<ObjectIdentifier>, depth: Int) {
        guard depth < 64 else { return }
        if value is AppSettings || value is AppModel || value is UserDefaults { return }

        let typeName = String(describing: type(of: value))
        snapshot.typeNames.append(typeName)
        if let s = value as? String { snapshot.strings.append(s); return }
        if let s = value as? Substring { snapshot.strings.append(String(s)); return }
        if let cue = value as? SoundCueKind { snapshot.strings.append(contentsOf: [cue.title, cue.detail]); return }
        if let section = value as? ConversationSettingsSection {
            inspectViewNode(section.body, into: &snapshot, visitedObjects: &visitedObjects, depth: depth + 1)
            return
        }

        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .class {
            guard visitedObjects.insert(ObjectIdentifier(value as AnyObject)).inserted else { return }
        }
        if typeName.hasPrefix("ChromeRow<"),
           let rowTitle = mirror.children.first(where: { $0.label == "title" })?.value as? String {
            snapshot.strings.append(rowTitle)
            if let rowDetail = mirror.children.first(where: { $0.label == "detail" })?.value as? String {
                snapshot.strings.append(rowDetail)
            }
            let rowControl = mirror.children.first(where: { $0.label == "control" })?.value
            var controlSnapshot = ReflectedViewSnapshot()
            if let rowControl {
                var controlVisited = visitedObjects
                inspectViewNode(rowControl, into: &controlSnapshot, visitedObjects: &controlVisited, depth: depth + 1)
            }
            snapshot.typeNames.append(contentsOf: controlSnapshot.typeNames)
            snapshot.strings.append(contentsOf: controlSnapshot.strings)
            snapshot.rows.append(ReflectedRow(
                title: rowTitle,
                isDirectSettingsSwitch: rowControl is SettingsSwitch,
                controlTypes: controlSnapshot.typeNames,
                controlStrings: controlSnapshot.strings
            ))
            return
        }
        for child in mirror.children {
            inspectViewNode(child.value, into: &snapshot, visitedObjects: &visitedObjects, depth: depth + 1)
        }
    }

    @MainActor
    func testSoundCuePlayerCoalescesRapidRepeatsAndAllowsPreviewBypass() {
        var now = ContinuousClock.now
        var played: [SoundCueKind] = []
        let previousObserver = SoundCuePlayer.onPlay
        let previousClock = SoundCuePlayer.clockNow
        let previousMuted = SoundCuePlayer.isAudioMuted
        defer {
            SoundCuePlayer.onPlay = previousObserver
            SoundCuePlayer.clockNow = previousClock
            SoundCuePlayer.isAudioMuted = previousMuted
            SoundCuePlayer.resetCooldownsForTesting()
        }

        SoundCuePlayer.resetCooldownsForTesting()
        SoundCuePlayer.isAudioMuted = true
        SoundCuePlayer.clockNow = { now }
        SoundCuePlayer.onPlay = { played.append($0) }

        XCTAssertTrue(SoundCuePlayer.play(.approval))
        XCTAssertFalse(SoundCuePlayer.play(.approval), "Immediate duplicate approval cue should be coalesced within cooldown")
        XCTAssertTrue(SoundCuePlayer.play(.error), "A different cue kind must not be blocked by another cue's cooldown")
        XCTAssertTrue(SoundCuePlayer.play(.approval, bypassCooldown: true), "Explicit preview must bypass cooldown")

        now = now.advanced(by: .seconds(2))
        XCTAssertTrue(SoundCuePlayer.play(.approval), "After cooldown window passes, the same cue may play again")
        XCTAssertEqual(played, [.approval, .error, .approval, .approval])
    }

    // MARK: - Integration Tests (AppModel + ThreadRuntime + AutoContinue + Hydra)

    @MainActor
    private func withIsolatedSoundHost(_ body: @MainActor (AppModel, TemporaryTestWorkspace) async throws -> Void) async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let env = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home else {
            throw XCTSkip("Integration sound tests require the isolated Swift test home.")
        }
        if !FileManager.default.fileExists(atPath: Storage.libraryURL.path) {
            try LibraryStore(root: Storage.root).save(Library())
        }

        let app = AppModel()
        let prevNotify = app.settings.notifyWhenFinished
        let prevChime = app.settings.chimeWhenFinished
        let prevSettle = app.settings.settleSound
        let prevAutoContinue = app.settings.autoContinueAfterLimit
        let prevAutoSwitch = app.settings.autoSwitchAccountOnLimit
        let prevObserver = SoundCuePlayer.onPlay
        let prevClock = SoundCuePlayer.clockNow
        let prevMuted = SoundCuePlayer.isAudioMuted
        defer {
            app.settings.notifyWhenFinished = prevNotify
            app.settings.chimeWhenFinished = prevChime
            app.settings.settleSound = prevSettle
            app.settings.autoContinueAfterLimit = prevAutoContinue
            app.settings.autoSwitchAccountOnLimit = prevAutoSwitch
            SoundCuePlayer.onPlay = prevObserver
            SoundCuePlayer.clockNow = prevClock
            SoundCuePlayer.isAudioMuted = prevMuted
            SoundCuePlayer.resetCooldownsForTesting()
            app.voice.setPhaseForTesting(.closed)
        }

        SoundCuePlayer.resetCooldownsForTesting()
        SoundCuePlayer.isAudioMuted = true
        try await body(app, workspace)
    }

    @MainActor
    func testTurnLifecycleEmitsCompletedErrorApprovalLimitSwitchHydraAndSettleCues() async throws {
        try await withIsolatedSoundHost { app, workspace in
            let project = app.addProject(at: workspace.directory)
            defer { app.removeProject(project) }

            app.settings.notifyWhenFinished = false
            app.settings.chimeWhenFinished = true
            app.settings.settleSound = true
            app.settings.autoContinueAfterLimit = false
            app.settings.autoSwitchAccountOnLimit = false

            var cues: [SoundCueKind] = []
            SoundCuePlayer.onPlay = { cues.append($0) }

            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            let runtime = app.runtime(for: thread.id)
            await runtime.ensureLoaded()
            let session = MockSoundSession()
            session.isRunning = true
            runtime.rehearseSession(session)
            defer { runtime.stopSession() }

            // 1. Clean code/turn completion -> .completed
            runtime.rehearseTurn("Write unit tests")
            app.turnFinished(thread.id, status: .completed, continues: false)
            XCTAssertEqual(cues, [.completed])

            // 2. Failed turn (non-limit error) -> .error
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Trigger build error")
            app.turnFinished(thread.id, status: .failed, continues: false)
            XCTAssertEqual(cues, [.error])

            // 3. Interrupted turn -> silent (no chime)
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Cancelled by user")
            app.turnFinished(thread.id, status: .interrupted, continues: false)
            XCTAssertTrue(cues.isEmpty)

            // 4. Approval / Question attention -> .approval (deduplicated within cooldown window)
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Need permission")
            session.onEvent?(.approval(ApprovalRequest(
                id: "a1",
                kind: .command,
                title: "Run swift test",
                detail: nil,
                reason: nil,
                options: [],
                toolItemID: nil
            )))
            session.onEvent?(.question(QuestionRequest(id: "q1", questions: [])))
            XCTAssertEqual(cues, [.approval])

            // 5. Completed turn with a proposed plan waiting for review -> .approval (not .completed)
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Draft implementation plan")
            runtime.rehearse(.planCompleted(id: "plan-1", markdown: "## Steps\n1. Ship cleanly"))
            app.turnFinished(thread.id, status: .completed, continues: false)
            XCTAssertEqual(cues, [.approval])

            // 6. Usage limit hit when autoContinue/autoSwitch disabled -> .usageLimit (not generic .error)
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Hit workspace credit exhaustion")
            runtime.rehearse(.notice(Notice(level: .error, message: "Your workspace is out of credits.")))
            runtime.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits.", identity: nil))
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while runtime.isRunning, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(cues.contains(.usageLimit))
            XCTAssertFalse(cues.contains(.error))

            // 7. Settle sound -> .settle
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            app.settle(thread.id, sounds: true)
            XCTAssertEqual(cues, [.settle])

            // 8. Hydra merge update note -> .hydraUpdate
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            app.notifyHydraUpdateForTesting(leadID: thread.id, title: "Merge ready", body: "Opened PR cleanly")
            XCTAssertEqual(cues, [.hydraUpdate])

            // 9. Hydra head finishing must stay quiet on its own
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            let head = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            app.updateThread(head.id) {
                $0.parentThreadID = thread.id
                $0.hydra = HydraHeadInfo(index: 0, task: "Worker", kind: .ensembyte, origin: .delegated)
            }
            app.turnFinished(head.id, status: .completed, continues: false)
            XCTAssertTrue(cues.isEmpty)

            // 10. Master switch mute stops event cues (.error and .completed); re-enabling resumes automatic playback
            app.settings.chimeWhenFinished = false
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Syntax error build failure")
            app.turnFinished(thread.id, status: .failed, continues: false)
            XCTAssertTrue(cues.isEmpty)
            app.settings.chimeWhenFinished = true
            runtime.rehearseTurn("Clean recovery build")
            app.turnFinished(thread.id, status: .completed, continues: false)
            XCTAssertEqual(cues, [.completed])
        }
    }

    // MARK: - Step 4 Hardening TDD Tests

    @MainActor
    func testErrorAndUsageLimitCuesHaveDistinctAcousticContoursAndTiming() {
        let errorChime = Chime.error
        let limitChime = Chime.usageLimit

        XCTAssertEqual(errorChime.notes.count, 2, "Error cue should remain a crisp two-note descending fall")
        XCTAssertGreaterThanOrEqual(limitChime.notes.count, 3, "Usage limit cue must use a multi-pulse ceiling contour distinct from two-note errors")
        XCTAssertGreaterThan(errorChime.notes[0].frequency, errorChime.notes[1].frequency)
        XCTAssertEqual(limitChime.notes[0].frequency, limitChime.notes[1].frequency, accuracy: 0.01, "Usage limit should double-tap the ceiling pitch before stepping down")
    }

    @MainActor
    func testChimeCacheDeduplicatesRestartFlagBoundsCapacityAndDecodesNSSound() throws {
        Chime.clearCacheForTesting()
        defer { Chime.clearCacheForTesting() }

        var restartable = Chime.approval
        restartable.restartsOnReplay = true
        XCTAssertEqual(restartable, Chime.approval, "Cache equality must ignore restartsOnReplay to avoid duplicate WAV buffers")

        let first = try XCTUnwrap(Chime.preparedSoundForTesting(Chime.approval))
        let second = try XCTUnwrap(Chime.preparedSoundForTesting(restartable))
        XCTAssertTrue(first === second, "Preview/restart variant must reuse the cached NSSound instance")
        XCTAssertEqual(first.volume, Chime.approval.volume, accuracy: 0.001)
        XCTAssertEqual(Chime.cacheCountForTesting, 1)

        for offset in 0..<40 {
            let synthetic = Chime(
                notes: [ToneSynth.Note(frequency: 300 + Double(offset), onset: 0, level: 1)],
                partials: [ToneSynth.Partial(multiple: 1, level: 1, decay: 0.05)],
                duration: 0.08,
                volume: 0.2
            )
            _ = Chime.preparedSoundForTesting(synthetic)
        }
        XCTAssertLessThanOrEqual(Chime.cacheCountForTesting, Chime.maxCacheEntries)
    }

    @MainActor
    func testAppSettingsSkipsRemovingForcedLegacyDisabledSoundCues() throws {
        let forcedSuite = "SoundCueForcedLegacyTests-\(UUID().uuidString)"
        let forcedDefaults = try XCTUnwrap(ForcedKeyUserDefaults(suiteName: forcedSuite, forcedKeys: ["disabledSoundCues"]))
        defer { forcedDefaults.removePersistentDomain(forName: forcedSuite) }

        forcedDefaults.set(SoundCueKind.eventCues.map(\.rawValue), forKey: "disabledSoundCues")
        forcedDefaults.set(true, forKey: "chimeWhenFinished")

        let forcedSettings = AppSettings(defaults: forcedDefaults)
        XCTAssertFalse(
            forcedDefaults.removedKeys.contains("disabledSoundCues"),
            "AppSettings must never attempt removeObject(forKey:) on an MDM-forced disabledSoundCues key"
        )
        XCTAssertNotNil(forcedDefaults.object(forKey: "disabledSoundCues"))
        for cue in SoundCueKind.eventCues {
            XCTAssertTrue(forcedSettings.isSoundEnabled(for: cue))
        }

        let unforcedSuite = "SoundCueUnforcedLegacyTests-\(UUID().uuidString)"
        let unforcedDefaults = try XCTUnwrap(ForcedKeyUserDefaults(suiteName: unforcedSuite, forcedKeys: []))
        defer { unforcedDefaults.removePersistentDomain(forName: unforcedSuite) }

        unforcedDefaults.set(SoundCueKind.eventCues.map(\.rawValue), forKey: "disabledSoundCues")
        let unforcedSettings = AppSettings(defaults: unforcedDefaults)
        XCTAssertEqual(unforcedDefaults.removedKeys, ["disabledSoundCues"])
        XCTAssertNil(unforcedDefaults.object(forKey: "disabledSoundCues"))
        for cue in SoundCueKind.eventCues {
            XCTAssertTrue(unforcedSettings.isSoundEnabled(for: cue))
        }
    }

    @MainActor
    func testNotificationSoundRespectsDisabledAndCoalescedCuesWithoutDefaultBeepFallback() async throws {
        try await withIsolatedSoundHost { app, _ in
            app.settings.notifyWhenFinished = true
            app.settings.chimeWhenFinished = false
            XCTAssertNil(app.notificationSound(for: .completed, chimed: false))
            XCTAssertNil(app.notificationSound(for: .error, chimed: false))
            XCTAssertNil(app.notificationSound(for: .approval, chimed: false))
            XCTAssertNil(app.notificationSound(for: .hydraUpdate, chimed: true))
        }
    }

    @MainActor
    func testStep4AdversarialGuardsForArchivedVoicePlanDedupeAndHydraFailureRouting() async throws {
        try await withIsolatedSoundHost { app, workspace in
            let project = app.addProject(at: workspace.directory)
            defer { app.removeProject(project) }

            app.settings.chimeWhenFinished = true
            var now = ContinuousClock.now
            SoundCuePlayer.clockNow = { now }
            var cues: [SoundCueKind] = []
            SoundCuePlayer.onPlay = { cues.append($0) }

            // 1. Live voice call suppresses all event cues.
            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            let runtime = app.runtime(for: thread.id)
            await runtime.ensureLoaded()
            let session = MockSoundSession()
            session.isRunning = true
            runtime.rehearseSession(session)
            defer { runtime.stopSession() }

            app.voice.setPhaseForTesting(.active)
            runtime.rehearseTurn("Complete work during active voice call")
            app.turnFinished(thread.id, status: .completed, continues: false)
            app.threadNeedsAttention(thread.id)
            XCTAssertTrue(cues.isEmpty, "Sound cues must stay silent while a live voice call is running")
            app.voice.setPhaseForTesting(.closed)

            // 2. Archived threads must stay silent when requesting attention.
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            app.updateThread(thread.id) { $0.isArchived = true }
            app.threadNeedsAttention(thread.id)
            XCTAssertTrue(cues.isEmpty, "Archived threads must never emit approval chimes")
            app.updateThread(thread.id) { $0.isArchived = false }

            // 3. Proposed plan announced via plan approval request mid-turn must not double-chime .approval when turn completes.
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            runtime.rehearseTurn("Present plan then ask approval")
            session.onEvent?(.planCompleted(id: "plan-dedupe", markdown: "1. Build cleanly"))
            session.onEvent?(.approval(ApprovalRequest(
                id: "plan-approval-1",
                kind: .plan,
                title: "Approve proposed plan",
                detail: nil,
                reason: nil,
                options: [],
                toolItemID: nil
            )))
            XCTAssertEqual(cues, [.approval])
            now = now.advanced(by: .seconds(2))
            app.turnFinished(thread.id, status: .completed, continues: false)
            XCTAssertEqual(cues, [.approval, .completed], "Same-turn plan approval must finish with .completed rather than repeating .approval")

            // 4. Hydra pause/failure notes emit .error instead of upbeat .hydraUpdate shimmer.
            SoundCuePlayer.resetCooldownsForTesting()
            cues.removeAll()
            app.notifyHydraUpdateForTesting(
                leadID: thread.id,
                title: "Hydra paused the merge.",
                body: "Review local changes first.",
                cue: .error
            )
            XCTAssertEqual(cues, [.error])
        }
    }

    // MARK: - Step 5 High-Concurrency Load Simulation

    @MainActor
    func testHighConcurrencySoundCueBurstAndSynthesisRemainsBoundedAndCrashFree() async throws {
        var now = ContinuousClock.now
        var emittedCount = 0
        let previousObserver = SoundCuePlayer.onPlay
        let previousClock = SoundCuePlayer.clockNow
        let previousMuted = SoundCuePlayer.isAudioMuted
        defer {
            SoundCuePlayer.onPlay = previousObserver
            SoundCuePlayer.clockNow = previousClock
            SoundCuePlayer.isAudioMuted = previousMuted
            SoundCuePlayer.resetCooldownsForTesting()
            Chime.clearCacheForTesting()
        }

        Chime.clearCacheForTesting()
        SoundCuePlayer.resetCooldownsForTesting()
        SoundCuePlayer.isAudioMuted = true
        SoundCuePlayer.clockNow = { now }
        SoundCuePlayer.onPlay = { _ in emittedCount += 1 }

        // 1. 2,000 concurrent off-main-actor ToneSynth WAV renders across all cues and synthetic edge values.
        let cueRecipes: [([ToneSynth.Note], [ToneSynth.Partial], Double)] = SoundCueKind.allCases.map {
            let chime = Chime.chime(for: $0)
            return (chime.notes, chime.partials, chime.duration)
        }
        let wavSizes = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            for idx in 0..<2_000 {
                let (baseNotes, partials, duration) = cueRecipes[idx % cueRecipes.count]
                let delta = Double(idx % 50)
                group.addTask {
                    var notes = baseNotes
                    if !notes.isEmpty {
                        notes[0].frequency += delta
                    }
                    let wav = ToneSynth.wave(notes: notes, partials: partials, duration: duration)
                    return wav.count
                }
            }
            var counts: [Int] = []
            counts.reserveCapacity(2_000)
            for await count in group {
                counts.append(count)
            }
            return counts
        }
        XCTAssertEqual(wavSizes.count, 2_000)
        XCTAssertTrue(wavSizes.allSatisfy { $0 > 44 })

        // 2. 2,000 rapid concurrent MainActor event playback bursts across all cues within a single cooldown window.
        let allCues = SoundCueKind.allCases
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<2_000 {
                let cue = allCues[idx % allCues.count]
                group.addTask { @MainActor in
                    _ = SoundCuePlayer.play(cue)
                }
            }
        }
        XCTAssertEqual(emittedCount, allCues.count, "Within a single cooldown window, 2,000 rapid bursts must coalesce to at most 1 play per cue")

        // Advance past cooldown and confirm subsequent burst recovers cleanly and stays bounded.
        now = now.advanced(by: .seconds(1))
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<500 {
                let cue = allCues[idx % allCues.count]
                group.addTask { @MainActor in
                    _ = SoundCuePlayer.play(cue)
                }
            }
        }
        XCTAssertEqual(emittedCount, allCues.count * 2)

        // 3. Cache saturation stress across >200 distinct recipes must stay strictly bounded.
        for offset in 0..<200 {
            let synthetic = Chime(
                notes: [ToneSynth.Note(frequency: 220 + Double(offset), onset: 0, level: 1)],
                partials: [ToneSynth.Partial(multiple: 1, level: 1, decay: 0.05)],
                duration: 0.05,
                volume: 0.2
            )
            _ = Chime.preparedSoundForTesting(synthetic)
        }
        XCTAssertLessThanOrEqual(Chime.cacheCountForTesting, Chime.maxCacheEntries)
    }

    @MainActor
    func testHighConcurrency2500TaskSoundSettingsCopyAndBurstLoad() async throws {
        let suiteName = "SoundCueConcurrency2500-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.chimeWhenFinished = true
        settings.settleSound = true

        var now = ContinuousClock.now
        var emittedCount = 0
        let previousObserver = SoundCuePlayer.onPlay
        let previousClock = SoundCuePlayer.clockNow
        let previousMuted = SoundCuePlayer.isAudioMuted
        defer {
            SoundCuePlayer.onPlay = previousObserver
            SoundCuePlayer.clockNow = previousClock
            SoundCuePlayer.isAudioMuted = previousMuted
            SoundCuePlayer.resetCooldownsForTesting()
        }

        SoundCuePlayer.resetCooldownsForTesting()
        SoundCuePlayer.isAudioMuted = true
        SoundCuePlayer.clockNow = { now }
        SoundCuePlayer.onPlay = { _ in emittedCount += 1 }

        let allCues = SoundCueKind.allCases
        let copy = EventSoundSettingsCopy.default
        let taskCount = 2_500

        func runBurstWave() async -> [(SoundCueKind, Bool, String, Bool)] {
            await withTaskGroup(of: (SoundCueKind, Bool, String, Bool).self) { group in
                for idx in 0..<taskCount {
                    let cue = allCues[idx % allCues.count]
                    let sampleFlag = idx.isMultiple(of: 2)
                    group.addTask {
                        let sampleDetail = copy.detail(isEnabled: sampleFlag)
                        let sampleOK = sampleDetail == (sampleFlag ? copy.enabledDetail : copy.mutedDetail)
                            && !sampleDetail.contains("customize individual chimes")
                        let isEnabled = await MainActor.run {
                            let enabled = settings.isSoundEnabled(for: cue)
                            if enabled { _ = SoundCuePlayer.play(cue) }
                            return enabled
                        }
                        return (cue, isEnabled, copy.detail(isEnabled: isEnabled), sampleOK)
                    }
                }
                var collected: [(SoundCueKind, Bool, String, Bool)] = []
                collected.reserveCapacity(taskCount)
                for await item in group { collected.append(item) }
                return collected
            }
        }

        // Wave 1: 2,500 concurrent tasks reading EventSoundSettingsCopy off-MainActor, checking
        // AppSettings.isSoundEnabled(for:) on MainActor, and emitting coalesced SoundCuePlayer bursts.
        let enabledResults = await runBurstWave()
        XCTAssertEqual(enabledResults.count, taskCount)
        XCTAssertTrue(enabledResults.allSatisfy { $0.1 && $0.2 == copy.enabledDetail && $0.3 })
        XCTAssertEqual(emittedCount, allCues.count)

        // Wave 2: Mute master event sounds while keeping settle enabled across another 2,500 tasks.
        settings.chimeWhenFinished = false
        settings.settleSound = true
        now = now.advanced(by: .seconds(1))

        let mutedResults = await runBurstWave()
        XCTAssertEqual(mutedResults.count, taskCount)
        for (cue, isEnabled, detail, sampleOK) in mutedResults {
            XCTAssertTrue(sampleOK)
            XCTAssertEqual(isEnabled, cue == .settle)
            XCTAssertEqual(detail, cue == .settle ? copy.enabledDetail : copy.mutedDetail)
        }
        XCTAssertEqual(emittedCount, allCues.count + 1)
    }

    private final class ForcedKeyUserDefaults: UserDefaults {
        private let forcedKeys: Set<String>
        private let removedKeysStorage = OSAllocatedUnfairLock<[String]>(initialState: [])

        init?(suiteName: String?, forcedKeys: Set<String>) {
            self.forcedKeys = forcedKeys
            super.init(suiteName: suiteName)
        }

        var removedKeys: [String] {
            removedKeysStorage.withLock { $0 }
        }

        override func objectIsForced(forKey key: String) -> Bool {
            forcedKeys.contains(key) || super.objectIsForced(forKey: key)
        }

        override func removeObject(forKey defaultName: String) {
            removedKeysStorage.withLock { $0.append(defaultName) }
            super.removeObject(forKey: defaultName)
        }
    }

    @MainActor
    private final class MockSoundSession: ProviderSession {
        var onEvent: ((ProviderEvent) -> Void)?
        var isRunning = false
        func start() async throws -> String { "mock-session" }
        func readInterruptedTurn(_ turnID: String) async throws -> ProviderTurnObservation? { nil }
        func send(_ input: TurnInput) async throws {}
        func interrupt() async {}
        func resolveApproval(_ requestID: String, optionID: String) {}
        func answerQuestion(_ requestID: String, answers: [String: [String]]) {}
        func compact() async throws {}
        func stop() {}
        func stopAndWait(timeout: TimeInterval) async {}
    }
}
