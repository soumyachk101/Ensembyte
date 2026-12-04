/**
 * [INPUT]: Uses the marked displayed benchmark profile and production Codex adapter.
 * [OUTPUT]: Runs an identified local stream of synthetic message fragments for each workload worker.
 * [POS]: Supplies actual subprocess and transcript ingress load while the isolated window scrolls.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import Foundation

@MainActor
final class DisplayedBenchmarkProviderLoad {
    private static let mockServer = #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        thread="display-worker-$FIXTURE_WORKER"
        while IFS= read -r request; do
            case "$request" in *'"method":"initialized"'*) continue ;; esac
            id=${request#*'"id":'}
            id=${id%%[!0-9]*}
            [ -n "$id" ] || exit 3
            case "$request" in
                *'"method":"initialize"'*)
                    printf '{"id":%s,"result":{}}\n' "$id"
                    ;;
                *'"method":"thread/start"'*)
                    printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\n' "$id" "$thread"
                    ;;
                *'"method":"turn/start"'*)
                    printf '{"id":%s,"result":{"turn":{"id":"%s-turn"}}}\n' "$id" "$thread"
                    printf '{"method":"turn/started","params":{"threadId":"%s","turn":{"id":"%s-turn"}}}\n' "$thread" "$thread"
                    i=0
                    while [ "$i" -lt 250 ]; do
                        printf '{"method":"item/agentMessage/delta","params":{"threadId":"%s","turnId":"%s-turn","itemId":"%s-row","delta":" Synthetic stream sample."}}\n' "$thread" "$thread" "$thread"
                        i=$((i + 1))
                        /bin/sleep 0.012
                    done
                    ;;
                *) exit 4 ;;
            esac
        done
        """#

    private struct Worker {
        let thread: String
        let session: CodexSession
    }

    private let workers: [Worker]
    private(set) var deltas: [Int]

    static func prepare(in directory: URL) throws {
        let executable = directory.appending(path: "display-stream-provider")
        try Data(mockServer.utf8).write(to: executable, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    static func validate(in directory: URL) throws -> Bool {
        try LibraryStore.readRegularFile(directory.appending(path: "display-stream-provider")) == Data(mockServer.utf8)
    }

    init(profile: InteractiveBenchmarkProfile, runtime: ThreadRuntime, count: Int) {
        deltas = Array(repeating: 0, count: count)
        workers = (0..<count).map { index in
            let environment = [
                "HOME": profile.home.path, "CFFIXED_USER_HOME": profile.home.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "FIXTURE_WORKER": String(index),
            ]
            let configuration = SessionConfiguration(
                provider: .codex, executable: profile.workspace.appending(path: "display-stream-provider"),
                workingDirectory: profile.workspace, environment: environment, resumeID: nil, resumeAt: nil,
                model: nil, effort: nil, runtimeMode: .supervised, interactionMode: .build
            )
            return Worker(thread: "display-worker-\(index)", session: CodexSession(configuration: configuration))
        }
        for (index, worker) in workers.enumerated() {
            let row = worker.thread + "-row"
            worker.session.onEvent = { [weak self, weak runtime] event in
                guard let self, case .messageDelta(let id, let text) = event, id == row else { return }
                self.deltas[index] += 1
                runtime?.receiveDisplayedBenchmarkDelta(id: id, text: text)
            }
        }
    }

    func start() async throws {
        for worker in workers {
            guard try await worker.session.start() == worker.thread else { throw CocoaError(.fileReadCorruptFile) }
        }
        let input = TurnInput(text: "Stream synthetic viewport workload", images: [], model: nil, effort: nil,
                              runtimeMode: .supervised, interactionMode: .build, command: nil)
        for worker in workers {
            try await worker.session.send(input)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while deltas.contains(0) {
            guard clock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func stop() {
        for worker in workers {
            worker.session.onEvent = nil
            worker.session.stop()
        }
    }

    func waitForExit() async {
        for worker in workers { await worker.session.stopAndWait(timeout: 2) }
    }
}
#endif
