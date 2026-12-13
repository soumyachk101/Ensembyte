/**
 * [INPUT]: ChatThread, AppModel, AppSettings, ThreadRuntime আর স্থানীয় ProviderSession।
 * [OUTPUT]: পছন্দ সংরক্ষণ, মডেল বদল, Reset আর পাঠানো turn পরীক্ষা করে।
 * [POS]: লাইভ অ্যাকাউন্ট ছাড়াই Composer থেকে প্রোভাইডার পর্যন্ত পথ যাচাই করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class EffortRoutingTests: XCTestCase {
    func testPersistenceKeepsGuidanceDistinctFromProviderFlagsAndReadsLegacyData() throws {
        var thread = ChatThread(projectID: UUID(), provider: .copilot, model: "auto", effort: nil, runtimeMode: .supervised)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let original = try encoder.encode(thread)
        XCTAssertNil(try decoder.decode(ChatThread.self, from: original).effortGuidance)
        thread.effortGuidance = .thorough
        let hydrated = try decoder.decode(ChatThread.self, from: encoder.encode(thread))
        XCTAssertEqual(hydrated.effortGuidance, .thorough)
        XCTAssertNil(hydrated.effort)
        let oldPreference = try decoder.decode(ModelPreference.self, from: Data(#"{"effort":"high","fastMode":true}"#.utf8))
        XCTAssertEqual(oldPreference.effort, "high")
        XCTAssertNil(oldPreference.effortGuidance)
        var newPreference = ModelPreference()
        newPreference.effortGuidance = .quick
        XCTAssertEqual(try decoder.decode(ModelPreference.self, from: encoder.encode(newPreference)), newPreference)
    }

    @MainActor
    func testCatalogMappingPreservesRealNativeAPILevels() {
        for effort in DeepSeekAPI.deepseekEfforts {
            XCTAssertEqual(DeepSeekSession.reasoningEffort(effort), effort)
        }
        for effort in ZaiAPI.zaiEfforts {
            XCTAssertEqual(ZaiSession.reasoningEffort(effort), effort)
        }
        for effort in MetaAPI.efforts(for: "muse-spark-1.3") {
            XCTAssertEqual(MetaSession.reasoningEffort(effort, model: "muse-spark-1.3"), effort)
        }
        XCTAssertTrue(EffortScale(ProviderRegistry.copilotAuto).isGuided)
        for option in ProviderRegistry.commandcodeSeed + ProviderRegistry.piSeed + ProviderRegistry.ompSeed {
            let scale = EffortScale(option)
            XCTAssertFalse(scale.isGuided, option.id)
            for level in option.efforts { XCTAssertEqual(scale.providerEffort(level), level) }
        }
    }

    @MainActor
    func testAstraSurvivesOldAndLiveCodexCatalogsWithoutTakingOverTheDefault() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let registry = app.providers
        let id = "gpt-6.3-astra"
        let older = ModelOption(id: "gpt-6-astra", name: "GPT-6-Astra", isDefault: true)
        app.settings.remember(model: nil, effort: nil, for: .codex)
        registry.updateCatalog([older], for: .codex)
        let cached = ProviderRegistry(settings: app.settings)
        for source in [registry, cached] {
            let option = try XCTUnwrap(source.model(id, for: .codex))
            XCTAssertEqual(option.shortName, "6.3 Astra")
            XCTAssertEqual(ModelCatalog.title(option, provider: .codex), "GPT-6.3 Astra")
            XCTAssertEqual(option.efforts, ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
            XCTAssertEqual(option.fastTier, "priority")
            XCTAssertEqual(option.defaultEffort, "low")
            XCTAssertEqual(source.defaultModel(for: .codex)?.id, older.id)
            XCTAssertEqual(source.models(for: .codex).filter { $0.id == id }.count, 1)
            XCTAssertNil(source.model(id, for: .claude))
            XCTAssertNil(source.model(id, for: .commandcode))
        }
        let live = ModelOption(id: id, name: "GPT-6.3-Astra", detail: "From the account",
                               efforts: ["low", "high"], defaultEffort: "high")
        registry.updateCatalog([older, live], for: .codex)
        XCTAssertEqual(registry.models(for: .codex), [older, live])
        XCTAssertNil(registry.model(id, for: .codex)?.fastTier)
        XCTAssertEqual(registry.model(id, for: .codex)?.efforts, ["low", "high"])
        for query in ["GPT 6.3 Astra", "gpt-6.3-astra", "6.3 Astra", "gpt-6.3 Astra", "Astra", "Codex"] {
            XCTAssertTrue(ModelCatalog.matches(live, id: id, provider: .codex, query: query), query)
        }
        XCTAssertFalse(ModelCatalog.matches(older, id: older.id, provider: .codex, query: "6.3 Astra"))
        XCTAssertEqual(ModelCatalog.title(live, provider: .codex), "GPT-6.3 Astra")
        XCTAssertEqual(ModelCatalog.title(live, provider: .commandcode), "6.3 Astra")
    }

    @MainActor
    func testAstraSelectionReachesCodexWithNativePersistentAndSpeedAndResetsToLow() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let id = fixture.id
        let modelID = "gpt-6.3-astra"
        let previous = app.settings.preference(for: .codex, model: modelID)
        defer { app.settings.setPreference(previous, for: .codex, model: modelID) }
        let option = try XCTUnwrap(app.providers.model(modelID, for: .codex))
        app.chooseModel(.init(provider: .codex, option: option), for: id)
        app.updateThread(id) {
            $0.hydraEnabled = false
            $0.providerSessionID = "effort-local"
        }
        let snapshot = try XCTUnwrap(app.thread(id))
        let scale = EffortScale(option)
        for (index, value) in option.efforts.enumerated() {
            let choice = try XCTUnwrap(scale.choice(at: index))
            app.setEffort(choice, for: snapshot)
            XCTAssertEqual(app.thread(id)?.effort, value)
        }
        app.setFastMode(true, for: snapshot)
        let runtime = app.runtime(for: id)
        await runtime.ensureLoaded()
        let session = RecordingSession()
        runtime.rehearseSession(session)
        defer { runtime.stopSession() }
        let turn = try await send("Check the selection.", runtime: runtime, session: session)
        XCTAssertEqual(turn.model, modelID)
        XCTAssertEqual(turn.effort, "persistent")
        XCTAssertEqual(turn.serviceTier, "priority")
        XCTAssertEqual(turn.text, "Check the selection.")
        try await checkCodexWire(turn, in: fixture.workspace)
        XCTAssertEqual(app.settings.lastModel(for: .codex), modelID)
        app.resetEffort(for: try XCTUnwrap(app.thread(id)))
        let reset = try await send("Check reset.", runtime: runtime, session: session)
        XCTAssertEqual(reset.model, modelID)
        XCTAssertEqual(reset.effort, "low")
        XCTAssertEqual(reset.serviceTier, ModelSpeedTier.standardID)
    }

    @MainActor
    private func checkCodexWire(_ turn: TurnInput, in workspace: TemporaryTestWorkspace) async throws {
        let cli = try workspace.writeCLI(#"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        while IFS= read -r request; do
            case "$request" in
                *'"method":"initialized"'*) continue ;;
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"thread/start"'*) result='{"thread":{"id":"astra-test"}}' ;;
                *'"method":"turn/start"'*)
                    printf '%s\n' "$request" > "$HOME/turn.json"
                    result='{"turn":{"id":"test-turn"}}' ;;
                *) exit 3 ;;
            esac
            id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            printf '{"id":%s,"result":%s}\n' "$id" "$result"
        done
        """#)
        let session = CodexSession(configuration: SessionConfiguration(
            provider: .codex, executable: cli, workingDirectory: workspace.directory, environment: workspace.environment,
            resumeID: nil, resumeAt: nil, model: turn.model, effort: turn.effort, runtimeMode: .supervised,
            interactionMode: .build, apiKey: nil, hydra: nil, antiSlopEnabled: false
        ))
        defer { session.stop() }
        _ = try await session.start()
        try await session.send(turn)
        let data = try Data(contentsOf: workspace.directory.appending(path: "turn.json"))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let params = try XCTUnwrap(json?["params"] as? [String: Any])
        XCTAssertEqual(params["model"] as? String, "gpt-6.3-astra")
        XCTAssertEqual(params["effort"] as? String, "persistent")
        XCTAssertEqual(params["serviceTierForTurn"] as? String, "priority")
        let mode = try XCTUnwrap(params["collaborationMode"] as? [String: Any])
        let settings = try XCTUnwrap(mode["settings"] as? [String: Any])
        XCTAssertEqual(settings["model"] as? String, "gpt-6.3-astra")
        XCTAssertEqual(settings["reasoning_effort"] as? String, "persistent")
    }

    @MainActor
    func testSettingsResetClearsRememberedEffortOnlyOnTheMatchingModel() throws {
        let suite = "Ensembyte.EffortTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.remember(model: "opus", effort: "high", for: .claude)
        settings.remember(model: "other", effort: "low", for: .codex)
        settings.setPreference(.init(), for: .claude, model: "sonnet")
        XCTAssertEqual(settings.lastEffort(for: .claude), "high")
        settings.setPreference(.init(effort: "medium"), for: .claude, model: "opus")
        XCTAssertEqual(settings.lastEffort(for: .claude), "medium")
        settings.setPreference(.init(), for: .claude, model: "opus")
        let reopened = AppSettings(defaults: defaults)
        XCTAssertNil(reopened.lastEffort(for: .claude))
        XCTAssertEqual(reopened.lastModel(for: .claude), "opus")
        XCTAssertEqual(reopened.lastEffort(for: .codex), "low")
    }

    @MainActor
    func testFastModeAndHydraResetRestoreTheLeadAndPreserveWorkerEffort() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let id = fixture.id
        let original = app.settings.preference(for: .claude, model: "opus")
        let enabled = app.settings.hydraEnabled
        let hydraDefault = app.settings.hydraDefaultEnabled
        var pair = HydraPair(provider: .claude)
        pair.orchestratorModel = "opus"
        pair.orchestratorEffort = "high"
        pair.orchestratorSpeed = "fast"
        pair.workerEffort = "medium"
        app.settings.addHydraPair(pair)
        defer {
            app.removeHydraPair(pair.id)
            app.settings.hydraEnabled = enabled
            app.settings.hydraDefaultEnabled = hydraDefault
            app.settings.setPreference(original, for: .claude, model: "opus")
        }
        app.chooseModel(.init(provider: .copilot, option: ProviderRegistry.copilotAuto), for: id)
        app.setFastMode(true, for: try XCTUnwrap(app.thread(id)))
        XCTAssertEqual(app.thread(id)?.fastMode, false)
        app.enterHydraPair(pair, for: id)
        app.updateThread(id) { $0.hydraIgnoresPermissions = true }
        let paired = try XCTUnwrap(app.thread(id))
        XCTAssertTrue(paired.fastMode)
        app.setFastMode(false, for: paired)
        app.setEffort(.native("low"), for: paired)
        XCTAssertEqual(app.thread(id)?.fastMode, false)
        XCTAssertEqual(app.thread(id)?.effort, "low")
        app.resetEffort(for: try XCTUnwrap(app.thread(id)))
        let reset = try XCTUnwrap(app.thread(id))
        XCTAssertEqual(reset.effort, "high")
        XCTAssertTrue(reset.fastMode)
        XCTAssertEqual(app.hydraLaunch(for: reset)?.workerEffort, "medium")
        app.leaveHydraPair(for: id)
        app.setEffort(.native("low"), for: paired)
        XCTAssertEqual(app.thread(id)?.effort, "high")
        app.resetEffort(for: try XCTUnwrap(app.thread(id)))
        XCTAssertNil(app.thread(id)?.effort)
        XCTAssertEqual(app.thread(id)?.fastMode, false)
    }

    @MainActor
    func testChoosingModelsRestoresSeparatePreferencesAndResetClearsGuidance() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let id = fixture.id
        let fixed = ModelCatalog.Entry(provider: .copilot, option: ProviderRegistry.copilotAuto)
        let native = ModelCatalog.Entry(provider: .claude, option: try XCTUnwrap(app.providers.model("opus", for: .claude)))
        let oldPreference = app.settings.preference(for: .claude, model: native.option.id)
        defer { app.settings.setPreference(oldPreference, for: .claude, model: native.option.id) }

        app.chooseModel(fixed, for: id)
        let before = try XCTUnwrap(app.thread(id))
        app.setEffort(.guided(.thorough), for: before)
        XCTAssertEqual(app.thread(id)?.effortGuidance, .thorough)
        XCTAssertNil(app.thread(id)?.effort)
        XCTAssertEqual(app.settings.preference(for: .copilot, model: "auto").effortGuidance, .thorough)
        app.chooseModel(native, for: id)
        let opus = try XCTUnwrap(app.thread(id))
        app.setEffort(.native("high"), for: opus)
        app.setEffort(.native("not-in-catalog"), for: opus)
        app.setEffort(.guided(.quick), for: before)
        XCTAssertEqual(app.thread(id)?.effort, "high")
        XCTAssertNil(app.thread(id)?.effortGuidance)
        app.chooseModel(fixed, for: id)
        XCTAssertNil(app.thread(id)?.effort)
        XCTAssertEqual(app.thread(id)?.effortGuidance, .thorough)
        let carried = try XCTUnwrap(app.newThread(in: fixture.project, workspace: .local))
        XCTAssertEqual(carried.effortGuidance, .thorough)
        app.resetEffort(for: try XCTUnwrap(app.thread(id)))
        XCTAssertNil(app.thread(id)?.effortGuidance)
        XCTAssertEqual(app.settings.preference(for: .copilot, model: "auto"), ModelPreference())
        XCTAssertEqual(app.thread(carried.id)?.effortGuidance, .thorough)
        app.chooseModel(native, for: id)
        XCTAssertEqual(app.thread(id)?.effort, "high")
    }

    @MainActor
    func testCatalogRefreshRetiresInvalidSelectionAndNativeLevelsTakePrecedence() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let id = fixture.id
        let fixed = ModelOption(id: "local-native", name: "Local", efforts: ["medium"], defaultEffort: "medium")
        app.providers.updateCatalog([fixed], for: .copilot)
        app.chooseModel(.init(provider: .copilot, option: fixed), for: id)
        let before = try XCTUnwrap(app.thread(id))
        app.setEffort(.guided(.thorough), for: before)
        let native = ModelOption(id: fixed.id, name: "Local", efforts: ["low", "high"], defaultEffort: "high")
        app.providers.updateCatalog([native], for: .copilot)
        app.setEffort(.guided(.quick), for: before)
        XCTAssertNotEqual(app.thread(id)?.effortGuidance, .quick)
        app.setEffort(.native("low"), for: try XCTUnwrap(app.thread(id)))
        XCTAssertEqual(app.thread(id)?.effort, "low")
        XCTAssertNil(app.thread(id)?.effortGuidance)
        app.providers.updateCatalog([fixed], for: .copilot)
        app.setEffort(.native("high"), for: before)
        XCTAssertNotEqual(app.thread(id)?.effort, "high")
        let scale = EffortScale(fixed)
        XCTAssertEqual(scale.providerEffort(app.thread(id)?.effort), "medium")
    }

    @MainActor
    func testRealTurnPipelineSendsGuidanceOnlyForFixedModelsAndKeepsTranscriptClean() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let app = fixture.app
        let id = fixture.id
        let runtime = app.runtime(for: id)
        await runtime.ensureLoaded()
        let session = RecordingSession()
        defer { runtime.stopSession() }

        app.chooseModel(.init(provider: .copilot, option: ProviderRegistry.copilotAuto), for: id)
        app.updateThread(id) {
            $0.hydraEnabled = false
            $0.providerSessionID = "effort-local"
        }
        app.setEffort(.guided(.quick), for: try XCTUnwrap(app.thread(id)))
        runtime.rehearseSession(session)
        let prompt = "Check the project configuration."
        let quick = try await send(prompt, runtime: runtime, session: session)
        XCTAssertNil(quick.effort)
        XCTAssertEqual(quick.text, EffortScale(ProviderRegistry.copilotAuto).prompt(prompt, guidance: .quick))
        XCTAssertTrue(runtime.entries.contains {
            if case .user(let message) = $0.item.content { return message.text == prompt }
            return false
        })

        app.resetEffort(for: try XCTUnwrap(app.thread(id)))
        let normal = try await send("Continue.", runtime: runtime, session: session)
        XCTAssertEqual(normal.text, "Continue.")
        XCTAssertNil(normal.effort)

        let option = ModelOption(id: "local-native", name: "Local", efforts: ["low", "high"], defaultEffort: "low")
        app.providers.updateCatalog([ProviderRegistry.copilotAuto, option], for: .copilot)
        app.chooseModel(.init(provider: .copilot, option: option), for: id)
        app.setEffort(.native("high"), for: try XCTUnwrap(app.thread(id)))
        let native = try await send("Native turn", runtime: runtime, session: session)
        XCTAssertEqual(native.effort, "high")
        XCTAssertEqual(native.text, "Native turn")
        app.resetEffort(for: try XCTUnwrap(app.thread(id)))
        let reset = try await send("Reset turn", runtime: runtime, session: session)
        XCTAssertEqual(reset.effort, "low")
        XCTAssertEqual(reset.text, "Reset turn")
    }

    @MainActor
    private func send(_ text: String, runtime: ThreadRuntime, session: RecordingSession) async throws -> TurnInput {
        let count = session.inputs.count
        runtime.draft = ComposerDraft(text: text)
        runtime.send()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (session.inputs.count == count || runtime.isRunning), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(session.inputs.count, count + 1)
        return try XCTUnwrap(session.inputs.last)
    }

    @MainActor
    private struct Fixture {
        let workspace: TemporaryTestWorkspace
        let app: AppModel
        let project: Project
        let id: UUID
        let originalProvider: ProviderKind
        let lastPair: UUID?
        let originalPreferences: [String: ModelPreference]
        let originalCatalog: [ModelOption]
        let originalCatalogData: Data?
        let last: [(ProviderKind, String?, String?)]

        init() throws {
            let env = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home else {
                throw XCTSkip("Requires the isolated Swift test host.")
            }
            workspace = try TemporaryTestWorkspace()
            if !FileManager.default.fileExists(atPath: Storage.libraryURL.path) {
                try LibraryStore(root: Storage.root).save(Library())
            }
            let app = AppModel()
            self.app = app
            originalProvider = app.settings.defaultProvider
            lastPair = app.settings.lastHydraPairID
            originalCatalog = app.providers.models(for: .copilot)
            originalCatalogData = UserDefaults.standard.data(forKey: "providerModelCatalogs")
            originalPreferences = Dictionary(uniqueKeysWithValues: ["auto", "local-native"].map {
                ($0, app.settings.preference(for: .copilot, model: $0))
            })
            last = [ProviderKind.copilot, .claude, .codex].map { ($0, app.settings.lastModel(for: $0), app.settings.lastEffort(for: $0)) }
            project = app.addProject(at: workspace.directory)
            id = try XCTUnwrap(app.newThread(in: project, workspace: .local)).id
        }

        func cleanUp() {
            for (key, value) in originalPreferences { app.settings.setPreference(value, for: .copilot, model: key) }
            for (provider, model, effort) in last { app.settings.remember(model: model, effort: effort, for: provider) }
            app.settings.defaultProvider = originalProvider
            app.settings.lastHydraPairID = lastPair
            app.providers.updateCatalog(originalCatalog, for: .copilot)
            UserDefaults.standard.set(originalCatalogData, forKey: "providerModelCatalogs")
            app.removeProject(project)
            workspace.cleanUp()
        }
    }

    @MainActor
    private final class RecordingSession: ProviderSession {
        var isRunning = true
        var onEvent: ((ProviderEvent) -> Void)?
        private(set) var inputs: [TurnInput] = []
        func start() async throws -> String { "effort-local" }
        func send(_ input: TurnInput) async throws {
            inputs.append(input)
            onEvent?(.turnCompleted(status: .completed, error: nil, identity: nil))
        }
        func readInterruptedTurn(_ turnID: String) async throws -> ProviderTurnObservation? { nil }
        func interrupt() async {}
        func resolveApproval(_ requestID: String, optionID: String) {}
        func answerQuestion(_ requestID: String, answers: [String: [String]]) {}
        func compact() async throws {}
        func stop() { isRunning = false }
        func stopAndWait(timeout: TimeInterval) async { stop() }
    }
}
