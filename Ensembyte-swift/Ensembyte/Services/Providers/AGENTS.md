# Providers/
> L2 | Parent: ../../../../AGENTS.md

- ACPSession.swift drives ACP sessions. It distinguishes effort scales from switches and orders catalog values through Core's EffortScale.
- APIKeychain.swift isolates native provider credential access in Keychain.
- AntigravitySession.swift groups model variants and supplies supported effort flags at launch.
- CLIUpdates.swift resolves the package owner and provider CLI update command.
- ClaudeSession.swift launches Claude Code with stream JSON, effort and tool permissions.
- CodexSession.swift binds app-server turns, approvals and recovery to the selected account.
- CodexVoiceHost.swift exchanges audio and call events with the packaged voice helper.
- CommandCodeAPI.swift reads Command Code credentials, balances and per-model capabilities.
- CommandCodeSession.swift launches each print-mode turn with only supported flags.
- CopilotSession.swift sends model and effort selections through the Copilot CLI RPC session.
- DeepSeekAPI.swift validates credentials and reads the DeepSeek catalog.
- DeepSeekSession.swift adds DeepSeek reasoning and usage fields to chat requests.
- MetaAPI.swift reads Muse Spark model capabilities and validates credentials.
- MetaSession.swift maps per-model effort into Meta chat requests.
- NativeFileTools.swift scopes native tool reads and edits to permitted workspace paths.
- OmpCLI.swift reads the omp catalog and prepares local session support files.
- OmpPlanLimits.swift reads subscription windows from omp usage output.
- OmpSession.swift drives the persistent omp RPC session and selects thinking levels.
- OpenAICompatibleSession.swift streams chat completions and coordinates approved tools for native API providers.
- PiCLI.swift reads the Pi catalog and prepares the tool approval extension.
- PiPlanLimits.swift fetches usage windows for Pi provider accounts.
- PiSession.swift drives the Pi RPC session and selects thinking levels.
- PlanLimits.swift models subscription windows and resolves provider usage readers.
- ProjectGuidance.swift reads project instructions for native API sessions.
- ProviderAccountStore.swift selects account homes and prepares isolated session environments.
- ProviderCredits.swift reads prepaid API balances.
- ProviderRegistry+Accounts.swift ties identity, authentication and usage observations to account selection.
- ProviderRegistry+CLIUpdates.swift coordinates provider CLI update discovery and installation.
- ProviderRegistry.swift caches provider catalogs and status. It adds GPT-6.3 Astra to the Codex picker when missing. The account row takes precedence and the fallback never changes the provider default.
- ProviderSession.swift defines session configuration, turn input and provider events.
- SessionSupport.swift tracks streamed message identifiers and pre-edit file contents.
- TextGeneration.swift requests titles and commit messages without tools.
- UsageLimitSignal.swift recognizes quota exhaustion and extracts reset times.
- ZaiAPI.swift validates Z.ai credentials and reads the GLM catalog.
- ZaiSession.swift applies GLM thinking and token limits to chat requests.

[PROTOCOL]: Update this header on change, then check AGENTS.md
