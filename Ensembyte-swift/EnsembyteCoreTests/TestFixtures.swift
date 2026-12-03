/**
 * [INPUT]: Uses Foundation files, clocks, and HTTP response values.
 * [OUTPUT]: Provides synthetic workspace, executable, time, and transport fixtures.
 * [POS]: Supplies reusable fixtures to Swift tests without live provider access.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct TemporaryTestWorkspace {
  let directory: URL

  init() throws {
    directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    do {
      try Data().write(to: directory.appending(path: ".fixture-workspace"))
    } catch {
      cleanUp()
      throw error
    }
  }

  var environment: [String: String] {
    ["HOME": directory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
  }

  func writeCLI(_ script: String) throws -> URL {
    let executable = directory.appending(path: "fixture-cli")
    try Data(script.utf8).write(to: executable, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    return executable
  }

  func cleanUp() {
    try? FileManager.default.removeItem(at: directory)
  }
}

@MainActor
final class TestClock {
  private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)

  func advance(by seconds: TimeInterval) {
    now.addTimeInterval(seconds)
  }
}

@MainActor
final class TestHTTP {
  private var fixtures: [URL: (Int, Data)] = [:]
  private(set) var requestedURLs: [URL] = []

  func respond(to url: URL, status: Int = 200, with body: String) {
    fixtures[url] = (status, Data(body.utf8))
  }

  func send(_ request: URLRequest) throws -> (Data, URLResponse) {
    guard let url = request.url else { throw URLError(.badURL) }
    requestedURLs.append(url)
    guard let (status, data) = fixtures[url],
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: nil)
    else {
      throw URLError(.resourceUnavailable)
    }
    return (data, response)
  }
}
