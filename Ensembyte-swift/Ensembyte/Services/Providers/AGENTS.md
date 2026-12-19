# Providers/
> L2 | Parent: ../../../../AGENTS.md

- ACPSession.swift drives ACP sessions. It distinguishes effort scales from switches and orders catalog values through Core's EffortScale.
- APIKeychain.swift isolates native provider credential access in Keychain.
- AntigravitySession.swift separates model-group buckets, distinguishes login prompts from helper errors and supplies effort flags at launch.
- CLIUpdates.swift resolves the package owner and provider CLI update command.
- ClaudeSession.swift launches Claude Code with stream JSON, effort and tool permissions.
- CodexSession+Limits.swift Codex-এর অনুমতি, workspace-এর হ্যাশ, ব্যবহারের সময়সীমা আর reset ক্রেডিট আলাদা করে।
- CodexSession.swift সদস্য আর workspace-এর আলাদা ক্রেডিট কোড পড়ে। সেশনের টার্ন, অনুমোদন আর রিকভারি নির্দিষ্ট অ্যাকাউন্টে রাখে। খরচের সংযোগেই reset, মালিক আর workspace মিলিয়ে নেয়।
- CodexVoiceHost.swift exchanges audio and call events with the packaged voice helper.
- CommandCodeAPI.swift CLI-এর লগইন আর সেটিংসের চাবি আলাদা করে। প্রাপ্ত সংখ্যা যাচাই করে ক্রেডিট, কোটা আর মডেল দেয়।
- CommandCodeSession.swift launches each print-mode turn with only supported flags.
- CopilotSession.swift Copilot RPC থেকে চ্যাট, অনুমতি, লগইন আর যাচাই করা কোটার হিসাব দেয়।
- DeepSeekAPI.swift চাবি আর মডেল যাচাই করে। ব্যালান্সে ব্যবহারযোগ্য মুদ্রা বাছে।
- DeepSeekSession.swift adds DeepSeek reasoning and usage fields to chat requests.
- MetaAPI.swift reads Muse Spark model capabilities and validates credentials.
- MetaSession.swift maps per-model effort into Meta chat requests.
- NativeFileTools.swift scopes native tool reads and edits to permitted workspace paths.
- OmpCLI.swift reads the omp catalog and prepares local session support files.
- OmpPlanLimits.swift একই ইমেলের পৃথক অ্যাকাউন্ট আর সময়সীমার জন্য আলাদা মিটার তৈরি করে।
- OmpSession.swift drives the persistent omp RPC session and selects thinking levels.
- OpenAICompatibleSession.swift প্রতি অনুরোধের আগে চাবি বদলেছে কি না দেখে। HTTP আর SSE থেকে টুল, লগইন আর বিলিংয়ের ফল দেয়।
- PiCLI.swift recognizes Pi login records, reads the Pi catalog and prepares the tool approval extension.
- PiPlanLimits.swift Pi-এর প্রোভাইডারভেদে আলাদা উইন্ডো আর reset সময় দেয়।
- PiSession.swift drives the Pi RPC session and selects thinking levels.
- PlanLimits.swift কোটার সময়সীমা আর ব্যবহারযোগ্য reset আলাদা করে। ResetBinding-এ মালিক, workspace আর চাবির সংস্করণ রাখে।
- ProjectGuidance.swift reads project instructions for native API sessions.
- ProviderAccountStore.swift সুইচের জন্য Codex workspace-এর হ্যাশ নেয়। এটি রিসেটের অনুমতি দেয় না। CLI হোম আলাদা করে। Grok শুধু টোকেন দিলে পুরোনো ইমেল আর প্ল্যান সরায়। অ্যাকাউন্টের পরিচয় মিললে নিজের হোম থেকে পুরোনো লক আর IPC লিংক সরায়।
- ProviderCredits.swift DeepSeek আর Command Code-এর ব্যালান্স পড়ে। অবৈধ সংখ্যা থেকে শূন্য ব্যালান্স বানায় না।
- ProviderRegistry+Accounts.swift একই workspace-এর সাময়িক ক্রেডিট বাধা ব্যবহার মিটার থেকে আলাদা রাখে। একই অ্যাকাউন্টের চেক একত্র করে। প্রতি লগইনের টার্মিনাল ফল আলাদা রাখে। সফল হলে আবার পরিচয় আর মিটার পড়ে। আংশিক উত্তরে workspace-এর নিষেধ রাখে।
- ProviderRegistry+Auth.swift প্রতিটি CLI-তে লগইনের প্রমাণ চায়। Grok-এর পরিচয় বা টোকেন আর Devin-এর সরাসরি স্ট্যাটাস পড়ে। ProviderMeterReads থেকে API-এর পরিচয়, কোটা আর ব্যালান্স পড়ে।
- ProviderRegistry+CLIUpdates.swift coordinates provider CLI update discovery and installation.
- ProviderRegistry.swift workspace-এ ক্রেডিট না থাকলে রিসেট থামায়। খরচের আগে নির্বাচিত কার্ড আর খরচের পর চাবির পরিচয় যাচাই করে। চাবি বদলালে আগের সেশন, মডেল আর মিটারের ফল বাতিল করে। Codex তালিকায় অনুপস্থিত Astra যোগ করে।
- ProviderSession.swift defines session configuration, turn input and provider events.
- SessionSupport.swift tracks streamed message identifiers and pre-edit file contents.
- TextGeneration.swift requests titles and commit messages without tools.
- UsageLimitSignal.swift লগইন ব্যর্থতা, workspace ক্রেডিট আর ব্যক্তিগত কোটা আলাদা করে। রিসেটের সময় পড়ে।
- ZaiAPI.swift GLM-এর মডেল, কোটা আর reset কার্ড পড়ে। খরচের আগে বর্তমান কার্ড, চাবি আর সময়সীমা মেলায়। খালি মিটারে খরচ করে না। চাবি বদলালে ফলের অপেক্ষা থামায়।
- ZaiSession.swift applies GLM thinking and token limits to chat requests.

[PROTOCOL]: Update this header on change, then check AGENTS.md
