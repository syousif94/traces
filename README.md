<p align="center"><img src="docs/images/icon.png" width="128" alt="Traces icon"></p>

# Traces

Circuit boards you can talk to. A native SwiftUI app for iPhone, iPad and Mac (iOS/macOS 26) for designing
circuit boards as [tscircuit](https://tscircuit.com) code, with a built-in agent. Traces is an independent app
built on the open-source tscircuit packages and not an official tscircuit product.

<p>
  <img src="docs/screenshots/ipad-studio.png" width="49%" alt="iPad: PCB view with the parts list and agent panel">
  <img src="docs/screenshots/phone-studio.png" width="24%" alt="iPhone: the studio">
  <img src="docs/screenshots/phone-start.png" width="24%" alt="iPhone: start page with a 3D picture of a board">
</p>

- Describe a board and the agent writes the tscircuit code, places parts, routes and runs DRC on a branch you review
- Live schematic, PCB, 3D and code views; drag, rotate, place vias and route by touch
- Real parts from JLCPCB with their symbols and footprints
- Several boards in one project: a panel, boards side by side, or a board stacked on another, each checked and exported on its own
- Real 3D models of parts in the 3D view (library parts carry theirs); the agent makes a model for any other part from shapes, or hands a drawing to a second model you pick in Settings
- Gerber, drill, BOM and pick-and-place export; every project is a plain folder with its own git history
- A manager: one chat for all your boards on your strongest model, which makes small changes itself, hands larger jobs to your other models, checks their work and keeps todos, a progress log and notes
- AI Proxy (sign in by email, pay as you go), Claude (your Anthropic API key) or any tool-calling model through OpenRouter (your key); a local agent API on the Mac

## Install

- **Mac**: download `Traces.dmg` from the [website](https://syousif94.github.io/traces/) or the
  [latest release](https://github.com/syousif94/traces/releases/latest). Signed and notarized; macOS 26, Apple silicon.
- **iPhone / iPad**: the repo has a [`selfstore.yml`](selfstore.yml), so you can add `syousif94/traces` to
  [SelfStore](https://github.com/syousif94/SelfStore) and install `selfstore/Traces-iOS.ipa` over the air. iOS 26 or later.

## Layout

| Path | What |
|---|---|
| `engine/` | Bun bundle of the real tscircuit packages (`tscircuit`, `@tscircuit/eval`, `@tscircuit/checks`, Gerber/BOM/PnP converters) → `app/Shared/Resources/engine.js`, run in a hidden WKWebView. Jobs: `compile`, `drc`, `export`. |
| `crates/traceworks-core/` | Rust core (UniFFI → `TraceworksCore.xcframework`): agent loop, 17-tool registry, the manager (its tools, delegation and state), Claude + OpenRouter providers, search/replace diff applier, git (libgit2), agent branches, placement writer, `call_tool` for the agent API. |
| `app/Shared/` | SwiftUI app: native PCB / schematic / 3D renderers, code editor with diff review, agent panel, parts library, and one Nurby-style studio layout for Mac, iPad and iPhone (`Layouts/StudioWorkspace.swift`). |
| `templates/blank/` | What new boards start from: an empty board. |
| `templates/esp32-s3-devboard/` | The demo board (added to the library on first launch, or from "ESP32-S3 demo"): ESP32-S3-WROOM-1-N8R8, two USB-C ports (native USB and a CH340C UART with auto-program), AMS1117-3.3, all real JLCPCB parts, with `part-notes.json`. |

## Build

Requires Xcode 27+, Rust (targets `aarch64-apple-ios`, `aarch64-apple-ios-sim`, `aarch64-apple-darwin`), Bun, and XcodeGen.

```sh
make engine   # tscircuit bundle
make core     # Rust XCFramework + Swift bindings
make mac ios  # generate the Xcode project and build both apps
make test     # Rust tests + engine smoke compile
```

Or open `app/Traces.xcodeproj` after `make project` and run `Traces-Mac` / `Traces-iOS`.

Launch arguments for testing: `-newFromTemplate` (creates and opens a project from the template), `-openFirst`, `-open <folder>`, and `-anthropicBase http://127.0.0.1:<port>` (Claude calls go to a stand-in server there, no key needed, to script agent and manager turns).

## How it works

- **Projects** are plain folders the `tsci` CLI can open; each is a git repo (`main`). Mac library: `~/Documents/Traces` (moved from `~/Documents/Traceworks` on first launch); iOS: the app's Documents folder (visible in Files). "Open Folder…" adds folders from anywhere.
- **Compile** runs 300 ms after the last edit; DRC runs after each compile. Export writes `<project>-<short commit>.zip` (Gerbers, drill, BOM, pick-and-place) and is blocked while DRC has errors.
- **Agent** turns run in Rust. Writes land on an `agent/<slug>` branch shown as a diff; *Accept & commit* three-way-merges onto `main`, *Discard* deletes the branch. Max 40 tool calls per turn; the harness requires `compile` after edits and `run_drc` after placement/routing changes. The Anthropic key lives in the Keychain. Claude requests opt in to server-side fallbacks (`anthropic-beta: server-side-fallback-2026-07-01`).
- **Manager** (on by default; Settings ▸ Manager turns it off, and each board then has its own agent and chats as before). One chat for the whole app, the same on the home screen and in every board's agent panel, on its own model (Claude Fable 5.2 by default). It has the board tools for the board that is open, and its own:
  `list_boards`, `open_board` and `create_board` (the app switches to that board, so you watch it work), `list_models`, `delegate` (runs a worker chat on the open board with a model it picks, and gets back the summary, compile and DRC results and changed files to review; the worker's steps show under the call), `list_chats` and `read_chat` (any board's chats, in brief), `todo_write`, `log_progress` and `update_agents_md`.
  Each turn it is given its open todos, the delegated chats still in progress and the last log lines, so it doesn't re-read chats. Its chats, `todos.json`, `tasks.json`, `log.md` and its own `AGENTS.md` are in Application Support/Traces/manager; a board's `AGENTS.md` (in the board's folder) is read by the manager and by every agent on that board. The checklist button in the agent header shows all of it. You still accept or discard changes; the manager is told when you do.
- **Layout** follows Nurby: the live view full-bleed and one glass bar at the bottom (back, the Schematic / PCB / 3D / Code switcher, the view's tools, PCB layer toggles, DRC, in groups, scrolling sideways when it doesn't fit, with the panels button in its own circle beside it (above it when space is tight); hold a finger on it and slide to read each control's name, lift to use it; drag it up or down to resize or hide the panels), and a right sidebar (drawer: parts, layers, files, history; agent below). Taller-than-wide windows dock the two panels along the bottom; the docked panels page sideways: Selected (each selected part with its 3D package, ⓘ and position; "Select multiple" or shift/⌘-click picks several), the drawer in the middle where they open, then the agent. All four views stay loaded and cross-fade when you switch; the 2D views fit the board into the area the bar and panels leave open, and keep refitting until you pan or zoom (then they only recentre). The start page shows a 3D picture of each board (`Thumbnails`, SceneKit, redrawn after compiles; boards never opened are compiled once in the background).
- **Part notes**: `part-notes.json` in each project holds what each part is for, its datasheet and a line per pin. The parts list shows the purpose under each part and a picture of its 3D package once downloaded (the part's `cadModel` OBJ, cached in Application Support/Traces/Models); the ⓘ sheet lists every pin with its net and note, and *Describe with AI* asks the agent to fill them in.
- **Real parts** (Add a part, a sheet): JLCPCB search via tscircuit's jlcsearch index; choosing one fetches its EasyEDA symbol/footprint natively and converts it in the engine (`easyeda` job, tscircuit's own converter, as `tsci import` does) into `imports/<Part>.tsx` with pin labels and `supplierPartNumbers.jlcpcb`.
- **Touch edits** (drag, number input with expressions and `vars.ts` variables, rotate, place part/via, route) rewrite source literals, or `manual-edits.json` where there are none; they auto-commit after 10 s idle. Undo/redo cover touch edits.
- **Agent API** (Mac, `App/AgentAPI.swift`; always on, `defaults write com.sammy.traceworks agentAPIEnabled -bool NO` turns it off): an HTTP server on `127.0.0.1:47617` (next free port if taken) for other agents and scripts. The URL and a bearer token are in `~/Library/Application Support/Traces/agent.json` (0600); requests with an `Origin` header are refused. On the Mac several projects can be open, each in its own window: a request acts on the one in front, or on the one named by `?project=<name or folder path>` (or an `X-Traces-Project` header); `GET /v1/status` lists them under `open`. `POST /v1/agent {message, wait?, new_thread?}` runs a turn of the manager (with or without a project open; of the open project's own agent when the manager is off), shown live in the panel, and returns its steps and summary (202 while still running; poll `GET /v1/agent`); a message sent while the project's agent is working is queued for its next step, and `new_thread` then starts a second chat beside the running one; `GET /v1/tools` and `POST /v1/tools/<name>` call the tool registry directly; `GET /v1/status`, `POST /v1/agent/cancel`, `POST /v1/agent/new`, `GET /v1/help`. Writes land on the agent branch for review, as the built-in agent's do.

## Release

`scripts/deploy.sh ["notes"]` builds everything through [SelfStore](https://github.com/syousif94/SelfStore) running on
this Mac (`http://localhost:8765`):

1. builds the engine bundle and Rust core if they're missing (`FULL=1` rebuilds them) and regenerates the Xcode project;
2. builds `Traces-iOS`, exports it to `selfstore/Traces-iOS.ipa` + `selfstore.yml` and commits them (it's also
   installable from that SelfStore right away);
3. builds `Traces-Mac`, signed with Developer ID and notarized, and releases `Traces.dmg` / `Traces.zip` on GitHub;
4. writes `docs/latest.json` (the website's download link), pushes, and turns on GitHub Pages for `docs/`.

`SKIP_IOS=1`, `SKIP_MAC=1`, `SITE_ONLY=1` (just push `docs/`), `DRY_RUN=1` and `DRAFT=1` narrow it down.
Icons come from `design/icon-source.png`: `swift scripts/make-icons.swift` regenerates the iOS and Mac app icons and
the website's icon. The bundle ID stays `com.sammy.traceworks` (the app's earlier name) so installs, boards and
Keychain items carry over; Rust crates and the XCFramework keep the `traceworks` name too.

## Not done yet

Apple Foundation Models provider; USDZ/PDF export and GLB 3D models; tree-sitter highlighting; Metal renderer (2D uses Core Graphics via `Canvas`); `autoroute` ignores its `nets` argument; cancel marks results stale rather than interrupting the engine; the code editor's undo is separate from the board undo stack.

## Credits

Agent reference docs in `crates/traceworks-core/prompt/tscircuit-reference.md` come from [tscircuit/skill](https://github.com/tscircuit/skill) (MIT, see `tscircuit-skill-LICENSE`).
