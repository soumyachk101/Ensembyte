/**
 * [INPUT]: Uses scoped MCP definitions and local provider settings.
 * [OUTPUT]: Supplies Copilot config file arguments and OpenCode environment overrides.
 * [POS]: Adapts launch inputs without putting secret values in arguments.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum MCPSessionOverrides {
    static func copilotUserServerNames() -> [String] {
        let url = URL(fileURLWithPath: LoginEnvironment.homeDirectory)
            .appendingPathComponent(".copilot/mcp-config.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any]
        else { return [] }
        return servers.keys.sorted()
    }

    static func copilotArguments(for access: MCPSessionAccess) -> [String] {
        let servers = MCPProviderConfig.servers(for: access)
        guard let path = MCPProviderConfig.copilotConfigPath(for: access, servers: servers) else { return [] }
        let ids = Set(servers.map(\.id))
        var arguments = ["--additional-mcp-config", "@" + path]
        for name in copilotUserServerNames() where !ids.contains(name) {
            arguments += ["--disable-mcp-server", name]
        }
        if ids.contains("github") {
            arguments.append("--disable-builtin-mcps")
        }
        return arguments
    }

    static func opencodeEnvironment(for access: MCPSessionAccess) -> [String: String] {
        let config = MCPProviderConfig.claude(MCPProviderConfig.servers(for: access))
        guard let root = try? JSONSerialization.jsonObject(with: config.data()) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any], !servers.isEmpty else { return [:] }
        var mcp: [String: Any] = [:]
        for (id, value) in servers {
            guard let entry = value as? [String: Any] else { continue }
            if (entry["type"] as? String) == "http" {
                var remote: [String: Any] = [
                    "type": "remote",
                    "url": entry["url"] as? String ?? "",
                    "enabled": true,
                ]
                let headers = stringMap(entry["headers"])
                if !headers.isEmpty { remote["headers"] = headers }
                mcp[id] = remote
            } else {
                guard let command = entry["command"] as? String, !command.isEmpty else { continue }
                let args = stringArray(entry["args"])
                var local: [String: Any] = [
                    "type": "local",
                    "command": [command] + args,
                    "enabled": true,
                ]
                let environment = stringMap(entry["env"])
                if !environment.isEmpty { local["environment"] = environment }
                mcp[id] = local
            }
        }
        guard !mcp.isEmpty else { return [:] }
        let rootObject: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "mcp": mcp,
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: rootObject, options: [.sortedKeys]),
              let json = String(data: jsonData, encoding: .utf8)
        else { return [:] }
        return ["OPENCODE_CONFIG_CONTENT": json]
    }

    private static func stringArray(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { $0 as? String }
    }

    private static func stringMap(_ value: Any?) -> [String: String] {
        var result: [String: String] = [:]
        for (key, item) in (value as? [String: Any] ?? [:]) {
            if let text = item as? String { result[key] = text }
        }
        return result
    }
}
