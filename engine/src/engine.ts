// Traceworks engine: the unmodified tscircuit compiler and exporters, behind a tiny JSON job API.
// Loaded into a hidden WKWebView (or JSContext). The host calls `TraceworksEngine.run(jobJson)`;
// results go back through `webkit.messageHandlers.engine.postMessage` (or the returned promise).
import "./polyfills"
import { CircuitRunner } from "@tscircuit/eval"
import { runAllChecks } from "@tscircuit/checks"
import {
  convertCircuitJsonToGerberFiles,
  convertSoupToExcellonDrillCommands,
  stringifyExcellonDrill,
  stringifyGerberCommandLayers,
  convertSoupToGerberCommands,
} from "circuit-json-to-gerber"
import { convertCircuitJsonToBomRows, convertBomRowsToCsv } from "circuit-json-to-bom-csv"
import { convertCircuitJsonToPickAndPlaceCsv } from "circuit-json-to-pnp-csv"
import { convertRawEasyToTsx } from "easyeda/browser"

type Job =
  | { id: string; kind: "compile"; files: Record<string, string>; entry: string; autoroute?: boolean }
  | { id: string; kind: "drc"; circuitJson: any[] }
  | { id: string; kind: "export"; circuitJson: any[]; formats: string[] }
  | { id: string; kind: "cancel"; target: string }
  | { id: string; kind: "version" }
  | { id: string; kind: "easyeda"; raw: any }

const cancelled = new Set<string>()

function errorLocation(err: any): { file?: string; line?: number; col?: number } {
  const stack = String(err?.stack ?? "")
  const m = stack.match(/([\w./-]+\.tsx?):(\d+):(\d+)/)
  if (m) return { file: m[1], line: Number(m[2]), col: Number(m[3]) }
  return {}
}

// ---- Several boards in one circuit (a panel, boards side by side, a board mounted on another) ----
// tscircuit emits a pcb_board for each, but leaves the parts unlinked to them, and its checks and
// exporters only look at the first board. So the engine links every PCB element to its board
// (`pcb_board_id`) and runs the checks and the exports a board at a time.

/** Source that asks for more than one board. */
function wantsSeveralBoards(files: Record<string, string>): boolean {
  let boards = 0
  for (const [name, src] of Object.entries(files)) {
    if (!/\.tsx?$/.test(name)) continue
    if (/<(mountedboard|panel|subpanel)\b/.test(src)) return true
    boards += src.match(/<board\b/g)?.length ?? 0
  }
  return boards > 1
}

/** What the source says about each `<mountedboard>`: the engine keeps none of it in the circuit. */
function mountedSpecs(files: Record<string, string>): { name?: string; distance?: number; orientation?: string }[] {
  const specs: { name?: string; distance?: number; orientation?: string }[] = []
  for (const [file, src] of Object.entries(files)) {
    if (!/\.tsx?$/.test(file)) continue
    for (const m of src.matchAll(/<mountedboard\b([^>]*)>/g)) {
      const attrs = m[1]
      const d = attrs.match(/boardToBoardDistance=\{?["']?([\d.]+)\s*(mm|in)?/)
      specs.push({
        name: attrs.match(/\bname=["']([^"']+)["']/)?.[1],
        distance: d ? Number(d[1]) * (d[2] === "in" ? 25.4 : 1) : undefined,
        orientation: attrs.match(/mountOrientation=["'](\w+)["']/)?.[1],
      })
    }
  }
  return specs
}

/** Adds `pcb_board_id` to each PCB element, and a name, subcircuit and stacking height to each board. */
function linkBoards(cj: any[], files: Record<string, string> = {}) {
  const boards = cj.filter((e) => e.type === "pcb_board")
  if (boards.length < 2) return
  const groups = cj.filter((e) => e.type === "source_group")
  const groupBySub = new Map<string, any>(groups.filter((g) => g.subcircuit_id).map((g) => [g.subcircuit_id, g]))
  // A mounted board comes without its subcircuit: pair them up in the order they were rendered.
  const mounted = boards.filter((b) => b.is_mounted_to_carrier_board && !b.subcircuit_id)
  if (mounted.length) {
    const specs = mountedSpecs(files)
    const taken = new Set(boards.map((b) => b.subcircuit_id).filter(Boolean))
    let free = groups.filter((g) => g.is_subcircuit && !taken.has(g.subcircuit_id))
    const named = free.filter((g) => specs.some((s) => s.name && s.name === g.name))
    if (named.length === mounted.length) free = named
    mounted.forEach((b, i) => {
      const g = free[i]
      if (!g) return
      b.subcircuit_id = g.subcircuit_id
      const spec = specs.find((s) => s.name && s.name === g.name) ?? (specs.length === mounted.length ? specs[i] : undefined)
      b.board_to_board_distance = spec?.distance ?? 5
      b.mount_orientation = spec?.orientation ?? "faceUp"
    })
  }
  const boardBySub = new Map<string, any>()
  for (const b of boards) {
    if (!b.subcircuit_id) continue
    boardBySub.set(b.subcircuit_id, b)
    const g = groupBySub.get(b.subcircuit_id)
    if (g?.name && !g.was_automatically_named) b.board_name = g.name
  }
  const unnamed = boards.filter((b) => !b.board_name)
  unnamed.forEach((b) => (b.board_name = unnamed.length === 1 ? "main" : `board${boards.indexOf(b) + 1}`))
  // Carriers before the boards mounted on them: whatever reads "the board" then gets a carrier.
  const first = cj.findIndex((e) => e.type === "pcb_board")
  const ordered = [...boards.filter((b) => !b.is_mounted_to_carrier_board), ...boards.filter((b) => b.is_mounted_to_carrier_board)]
  const rest = cj.filter((e) => e.type !== "pcb_board")
  cj.splice(0, cj.length, ...rest.slice(0, first), ...ordered, ...rest.slice(first))
  const boardOfSub = (sub?: string): any => {
    for (let s = sub, n = 0; s && n < 50; n++) {
      const b = boardBySub.get(s)
      if (b) return b
      s = groupBySub.get(s)?.parent_subcircuit_id
    }
  }
  const subOfComponent = new Map<string, string>()
  for (const e of cj) if (e.type === "pcb_component" && e.subcircuit_id) subOfComponent.set(e.pcb_component_id, e.subcircuit_id)
  for (const e of cj) {
    if (typeof e.type !== "string" || e.pcb_board_id) continue
    if (!e.type.startsWith("pcb_") && e.type !== "cad_component") continue
    if (e.type === "pcb_board" || e.type === "pcb_panel") continue
    const b = boardOfSub(e.subcircuit_id ?? subOfComponent.get(e.pcb_component_id))
    if (b) e.pcb_board_id = b.pcb_board_id
  }
}

/**
 * tscircuit routes a 2 mm slot along every edge of every board in a panel, whatever the gap between
 * the boards and whether or not there is a frame around them. Keep what can be made: slots are cut
 * back to the room between the boards, slots and mouse bites off the sheet (a panel without edge
 * padding) go, and the two copies of a slot that two neighbours share become one.
 */
function tidyPanel(cj: any[]) {
  const panel = cj.find((e) => e.type === "pcb_panel")
  if (!panel?.center || !(panel.width > 0) || !(panel.height > 0)) return
  type Box = { x0: number; x1: number; y0: number; y1: number }
  const box = (c: { x: number; y: number }, w: number, h: number): Box => ({ x0: c.x - w / 2, x1: c.x + w / 2, y0: c.y - h / 2, y1: c.y + h / 2 })
  const sheet = box(panel.center, panel.width, panel.height)
  const boards: Box[] = cj.filter((e) => e.type === "pcb_board" && e.center && e.width > 0 && e.height > 0).map((b) => box(b.center, b.width, b.height))
  const eps = 0.01, thinnest = 0.3
  const drop = new Set<any>()
  const seen = new Set<string>()
  const key = (...n: number[]) => n.map((v) => v.toFixed(2)).join(",")
  for (const e of cj) {
    if (e.type === "pcb_cutout" && e.pcb_panel_id && e.shape === "rect" && e.center) {
      const turned = Math.abs((((e.rotation ?? 0) % 180) + 180) % 180 - 90) < 1
      if (!turned && Math.abs((((e.rotation ?? 0) % 180) + 180) % 180) > 1) continue
      const r = box(e.center, turned ? e.height : e.width, turned ? e.width : e.height)
      const acrossX = r.x1 - r.x0 < r.y1 - r.y0 // the slot's width runs along x
      for (const b of boards) {
        if (r.x0 >= b.x1 - eps || r.x1 <= b.x0 + eps || r.y0 >= b.y1 - eps || r.y1 <= b.y0 + eps) continue
        if (acrossX) (b.x0 + b.x1 > r.x0 + r.x1 ? (r.x1 = Math.min(r.x1, b.x0)) : (r.x0 = Math.max(r.x0, b.x1)))
        else (b.y0 + b.y1 > r.y0 + r.y1 ? (r.y1 = Math.min(r.y1, b.y0)) : (r.y0 = Math.max(r.y0, b.y1)))
      }
      r.x0 = Math.max(r.x0, sheet.x0); r.x1 = Math.min(r.x1, sheet.x1); r.y0 = Math.max(r.y0, sheet.y0); r.y1 = Math.min(r.y1, sheet.y1)
      const w = r.x1 - r.x0, h = r.y1 - r.y0, k = "c" + key(r.x0, r.x1, r.y0, r.y1)
      if (w < thinnest || h < thinnest || seen.has(k)) { drop.add(e); continue }
      seen.add(k)
      e.center = { x: (r.x0 + r.x1) / 2, y: (r.y0 + r.y1) / 2 }
      e.width = turned ? h : w
      e.height = turned ? w : h
      if (typeof e.corner_radius === "number") e.corner_radius = Math.min(e.corner_radius, Math.min(w, h) / 2)
    } else if (e.type === "pcb_hole" && String(e.pcb_hole_id ?? "").includes("mouse_bite")) {
      const k = "h" + key(e.x, e.y)
      const inside = e.x > sheet.x0 + eps && e.x < sheet.x1 - eps && e.y > sheet.y0 + eps && e.y < sheet.y1 - eps
      if (!inside || seen.has(k)) drop.add(e)
      seen.add(k)
    }
  }
  if (drop.size) cj.splice(0, cj.length, ...cj.filter((e) => !drop.has(e)))
}

/** One circuit per board (its own parts and nothing of the other boards), or the circuit as it is. */
function perBoard(cj: any[]): { name?: string; circuitJson: any[] }[] {
  const boards = cj.filter((e) => e.type === "pcb_board")
  if (boards.length < 2) return [{ circuitJson: cj }]
  if (!boards.every((b) => b.board_name)) linkBoards(cj)
  // Anything in a board's subcircuit is that board's, its source traces included: left in, they
  // would be reported as unrouted on every other board.
  const parent = new Map<string, string>()
  for (const g of cj) if (g.type === "source_group" && g.subcircuit_id) parent.set(g.subcircuit_id, g.parent_subcircuit_id)
  const boardBySub = new Map<string, string>(boards.filter((b) => b.subcircuit_id).map((b) => [b.subcircuit_id, b.pcb_board_id]))
  const boardOf = (e: any): string | undefined => {
    if (e.pcb_board_id) return e.pcb_board_id
    for (let sub = e.subcircuit_id, n = 0; sub && n < 50; sub = parent.get(sub), n++) {
      const id = boardBySub.get(sub)
      if (id) return id
    }
  }
  return boards.map((b) => ({
    name: b.board_name,
    circuitJson: cj.filter((e) => {
      if (e.type === "pcb_board") return e === b
      if (e.type === "pcb_panel") return false
      const id = boardOf(e)
      return !id || id === b.pcb_board_id
    }),
  }))
}

async function compile(job: Extract<Job, { kind: "compile" }>) {
  const first = await compileOnce(job, wantsSeveralBoards(job.files))
  const cj: any[] = (first as any).circuitJson ?? []
  // The placement checks measure every part against the first board, and their errors stop the
  // autorouter: with several boards they are left to the DRC job, which checks a board at a time.
  const several = cj.filter((e) => e.type === "pcb_board").length > 1
  if (several && !wantsSeveralBoards(job.files) && cj.some((e) => e.type === "pcb_placement_error")) {
    const again = await compileOnce(job, true)
    return { ...again, ms: (first as any).ms + ((again as any).ms ?? 0) }
  }
  return first
}

async function compileOnce(job: Extract<Job, { kind: "compile" }>, severalBoards: boolean) {
  const t0 = performance.now()
  const runner = new CircuitRunner({ disableCdnLoading: true } as any)
  try {
    await runner.setDisableCdnLoading(true)
    // Compile never touches the network: no parts engine, stock checks or cloud routing.
    await runner.setPlatformConfig({
      partsEngineDisabled: true,
      checkAvailability: false,
      useCloudAutorouter: false,
      routingDisabled: job.autoroute === false,
      ...(severalBoards ? { placementDrcChecksDisabled: true } : {}),
    } as any)
    // A file with circuit.add(...) is a script entry; otherwise the entry exports a component.
    const src = job.files[job.entry] ?? ""
    if (/circuit\.add\(/.test(src)) await runner.executeWithFsMap({ fsMap: job.files, entrypoint: job.entry })
    else await runner.executeWithFsMap({ fsMap: job.files, mainComponentPath: job.entry })
    await runner.renderUntilSettled()
    if (cancelled.has(job.id)) return { cancelled: true }
    const circuitJson = await runner.getCircuitJson()
    linkBoards(circuitJson as any[], job.files)
    tidyPanel(circuitJson as any[])
    const errors = circuitJson
      .filter((e: any) => typeof e.type === "string" && e.type.endsWith("_error"))
      .map((e: any) => ({ type: e.type, message: e.message ?? e.type }))
    return { circuitJson, errors, ms: Math.round(performance.now() - t0) }
  } catch (err: any) {
    return {
      circuitJson: [],
      errors: [{ type: "compile_error", message: String(err?.message ?? err), ...errorLocation(err) }],
      ms: Math.round(performance.now() - t0),
    }
  } finally {
    runner.kill().catch(() => {})
  }
}

async function drc(job: Extract<Job, { kind: "drc" }>) {
  const t0 = performance.now()
  const found: any[] = []
  for (const b of perBoard(job.circuitJson)) {
    for (const v of (await runAllChecks(b.circuitJson as any)) as any[]) {
      found.push(b.name && v.message && String(v.type).startsWith("pcb_") ? { ...v, message: `${b.name}: ${v.message}` } : v)
    }
  }
  const existing = job.circuitJson.filter(
    (e: any) => typeof e.type === "string" && e.type.startsWith("pcb_") && (e.type.endsWith("_error") || e.type.endsWith("_warning")),
  )
  const all = [...existing, ...found]
  const seen = new Set<string>()
  const violations = all
    .filter((v: any) => {
      const key = `${v.type}:${v.message}`
      if (seen.has(key)) return false
      seen.add(key)
      return true
    })
    .map((v: any) => ({
      type: v.type,
      severity: String(v.type).endsWith("_warning") || v.warning_type ? "warning" : "error",
      message: v.message ?? v.type,
      elementIds: Object.entries(v)
        .filter(([k, val]) => k.endsWith("_ids") && Array.isArray(val))
        .flatMap(([, val]) => val as string[])
        .concat(
          Object.entries(v)
            .filter(([k, val]) => k.endsWith("_id") && typeof val === "string" && !k.endsWith("error_id") && !k.endsWith("warning_id"))
            .map(([, val]) => val as string),
        ),
      x: v.center?.x ?? v.pcb_center?.x,
      y: v.center?.y ?? v.pcb_center?.y,
    }))
  return { violations, ms: Math.round(performance.now() - t0) }
}

function b64(text: string): string {
  const bytes = new TextEncoder().encode(text)
  let bin = ""
  for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(bin)
}

async function exportFab(job: Extract<Job, { kind: "export" }>) {
  const files: Record<string, string> = {}
  // A panel is made as one piece; boards that are not panelised each get their own folder.
  const panel = job.circuitJson.some((e: any) => e.type === "pcb_panel")
  const parts = panel ? [{ name: undefined, circuitJson: job.circuitJson }] : perBoard(job.circuitJson)
  for (const part of parts) {
    const dir = part.name ? `${part.name.replace(/[^\w.-]+/g, "_")}/` : ""
    const one = await exportOne(part.circuitJson, new Set(job.formats))
    for (const [name, content] of Object.entries(one)) files[dir + name] = content
  }
  return { files }
}

async function exportOne(cj: any, want: Set<string>) {
  const files: Record<string, string> = {}
  if (want.has("gerber")) {
    const gerbers = convertCircuitJsonToGerberFiles(cj)
    for (const [name, content] of Object.entries(gerbers)) { if (name.includes("drill")) continue; files[`gerber/${name.endsWith(".gbr") ? name : name + ".gbr"}`] = b64(String(content)) }
  }
  if (want.has("drill")) {
    const plated = convertSoupToExcellonDrillCommands({ circuitJson: cj, is_plated: true } as any)
    const npth = convertSoupToExcellonDrillCommands({ circuitJson: cj, is_plated: false } as any)
    files["gerber/drill_PTH.drl"] = b64(stringifyExcellonDrill(plated))
    files["gerber/drill_NPTH.drl"] = b64(stringifyExcellonDrill(npth))
  }
  if (want.has("bom")) {
    const rows = await convertCircuitJsonToBomRows({ circuitJson: cj } as any)
    files["bom.csv"] = b64(convertBomRowsToCsv(rows))
  }
  if (want.has("pnp")) {
    files["pick_and_place.csv"] = b64(convertCircuitJsonToPickAndPlaceCsv(cj))
  }
  return files
}

async function runJob(job: Job): Promise<any> {
  switch (job.kind) {
    case "compile":
      return compile(job)
    case "drc":
      return drc(job)
    case "export":
      return exportFab(job)
    case "easyeda":
      // A raw EasyEDA part (fetched by the host, which has no CORS limits) → a tscircuit
      // component module with the real footprint, pin labels and supplier part number.
      return { tsx: await convertRawEasyToTsx({ rawEasy: job.raw }) }
    case "cancel":
      cancelled.add(job.target)
      return { ack: true }
    case "version":
      return { tscircuit: TSCIRCUIT_VERSION }
  }
}

declare const TSCIRCUIT_VERSION: string

async function run(jobJson: string): Promise<string> {
  let job: Job
  try {
    job = JSON.parse(jobJson)
  } catch (e: any) {
    return JSON.stringify({ id: null, ok: false, error: String(e) })
  }
  let reply: any
  try {
    reply = { id: job.id, ok: true, result: await runJob(job) }
  } catch (e: any) {
    reply = { id: job.id, ok: false, error: String(e?.stack ?? e) }
  }
  const text = JSON.stringify(reply)
  const wk = (globalThis as any).webkit?.messageHandlers?.engine
  if (wk) wk.postMessage(text)
  return text
}

;(globalThis as any).TraceworksEngine = { run }
const ready = (globalThis as any).webkit?.messageHandlers?.engineReady
if (ready) ready.postMessage("ready")
