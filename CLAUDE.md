# Traces — notes for Claude

The app was called Traceworks: the bundle ID (`com.sammy.traceworks`), Keychain service, Rust crates, `TraceworksCore` and `.traceworks/` project settings keep that name on purpose. User-facing name, Xcode project, schemes (`Traces-iOS`, `Traces-Mac`) and product are Traces.

See README.md for layout. Build order matters: `make engine` → `make core` → `make project` → build.
- Rust API changes need `make core` (regenerates `app/Shared/Generated/traceworks_core.swift`); never edit the generated file.
- UniFFI generates `EngineHostImpl`; the Swift engine host is `AppEngineHost`.
- `manual-edits.json` placements are relative to the group centre and do not override literal `pcbX`/`pcbY`; `Project::place` edits literals when they exist.
- Engine smoke test: `cd engine && bun test-engine.ts ../templates/esp32-s3-devboard`.
- Test the open Mac project end to end through MCP: pipe JSON-RPC lines into `build/dd/Build/Products/Debug/Traces.app/Contents/MacOS/Traces --mcp` (enable MCP in Settings first).
- One studio layout everywhere (`Layouts/StudioWorkspace.swift`, ported from Nurby's StudioView; keep the two in step). Library parts: `PartsCatalog` → `DocumentModel.choose` arms the Place tool; the module is written on first placement.
- The studio's one bar is `StudioBar` (`Layouts/Common.swift`); all views live in `LiveView` and stay loaded. Pass the room the bar and panels cover as `fitInsets` (it includes the bottom safe area); views fit with `ViewTransform.fit(_:in:insets:padding:)`, refit until `userMoved`, then `recentre`.
- Colours follow the view mode (`Palette` in `Views/Theme.swift`): the studio sets `\.palette`, `.tint` and the colour scheme. Read accents from `@Environment(\.palette)` in studio views, not `Theme.accent` (home screen only).
- Deploys: `scripts/deploy.sh` (SelfStore builds iOS → `selfstore/Traces-iOS.ipa`, Mac → GitHub release + `docs/latest.json` for the Pages site). See ~/Developer/SelfStore/AGENTS.md. It does not re-sign extra executables in the bundle, so keep the Mac app to one binary.
- Costs: the core emits a `usage` event per model call (tokens, served model, OpenRouter's `cost`); `AgentSession` prices it with `Core/Pricing.swift` (same table as Nurby's; keep the two in step) and shows it under the step's text or first tool call, with the thread total in the agent header.
- Agent providers: "anthropic" (Claude API) and "openrouter" (`Core/OpenRouter.swift` loads the tool-calling model list with prices and image support; the core's `openrouter_send` posts Chat Completions). Old project settings saying "openai" (the removed LM Studio provider) are read as "openrouter".
- Side sidebar: drawer and agent are each a fixed 80% of the height (`sidePanelShare`, not resizable); together they scroll. Same as Nurby's sidebar.
- Keyboard (iOS): up only while a keyboard really covers the screen, rechecked after rotation (else the bar stays hidden); a Done strip on a light blur sits over it (`keyboardDone`); a tap on the agent's messages also puts it away.
- Agent streaming: both providers stream (`post_stream`). Claude gets `thinking: {type: "adaptive", display: "summarized"}` on current models (`adaptive_thinking`); OpenRouter's `delta.reasoning` is shown when a model sends it. The core sends `thinking_delta` live and one `thinking` event per call (saved); the panel shows a "Thinking…" row with the last four lines that taps open. Tool rows (and iPhone chips) tap open to the full arguments (`tool_start.input`), the result (`tool_end.result`) and a snapshot (`tool_end.image`, live only). Stream parsing is tested against a local SSE server in `agent.rs`.
- Selection: `DocumentModel.selected` (ordered; `selection` is the last, the primary one the position fields edit). `multiSelect` or shift/⌘-click (`addingModifier`, Mac) adds and removes. Docked layouts always page Selected (`SelectedPanel`) · drawer (default) · agent.
- Datasheets: `read_datasheet` takes an LCSC id (PDF link from LCSC's product API) or a URL, cuts it to 30 pages (`pages`, lopdf) and attaches it as a `document` block (OpenRouter: a `file` part after the tool messages). After the turn `drop_documents` swaps the PDFs for a note.
- Tool calls whose streamed JSON is cut off (output limit) or broken are marked `_cut` and answered with an error instead of running with `{}`.
