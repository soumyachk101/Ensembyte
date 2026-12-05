# MCP/
> L2 | Parent: ../../../../AGENTS.md

- MCPBridgeSource.swift adapts MCP tools for extension-based command-line providers.
- MCPCatalogEntry+Resolve.swift fills catalog definitions from configured values.
- MCPExternalSync.swift removes provider config entries managed by earlier versions.
- MCPHub.swift owns in-app clients and their tool cache for API providers. Quit kills tracked processes by launch-bound fingerprint rather than by process group.
- MCPKeychain.swift reads and writes MCP credentials in Keychain.
- MCPOAuth.swift signs in and refreshes tokens for the registered server identity.
- MCPPaths.swift specifies persistent settings and obsolete generated config paths.
- MCPProbe.swift discovers server metadata and tools before a connection is enabled.
- MCPProviderConfig.swift serializes session definitions for each provider.
- MCPProxy.swift admits bounded loopback requests and forwards them to HTTPS endpoints.
- MCPProxyPolicy.swift checks leases, request types, and HTTPS redirects.
- MCPSessionAccess.swift ties a capability and private launch files to one client.
- MCPSessionOverrides.swift supplies provider-specific startup inputs.
- MCPStore.swift registers enabled routes and starts probes when the app enables services.
- MCPWire.swift implements shared MCP request and bounded JSON/SSE response framing.

[PROTOCOL]: Update this header on change, then check AGENTS.md
