// Writes app/Shared/Resources/symbols.json: the outlines of tscircuit's schematic symbols, for the
// app's schematic renderer. Symbol space: y up, as in circuit-json. Run after updating schematic-symbols.
//   { name: { c: [x, y] centre, p: open lines, b: closed outlines (bodies), f: solid shapes, o: [x, y, r] circles } }
import { symbols } from "schematic-symbols"

type Pt = [number, number]
const r = (v: number) => Math.round(v * 1e4) / 1e4 + 0
const same = (a: Pt, b: Pt) => Math.hypot(a[0] - b[0], a[1] - b[1]) < 0.002

/** Join lines that meet end to end (and only with each other), so a triangle drawn as three lines is one outline. */
function stitch(lines: Pt[][]): Pt[][] {
  const out = lines.map((l) => [...l])
  const ends = (p: Pt) => out.reduce((n, l) => n + (same(l[0], p) ? 1 : 0) + (same(l.at(-1)!, p) ? 1 : 0), 0)
  for (let again = true; again; ) {
    again = false
    search: for (let i = 0; i < out.length; i++)
      for (let j = i + 1; j < out.length; j++)
        for (const [ri, rj] of [[0, 0], [0, 1], [1, 0], [1, 1]]) {
          const a = ri ? [...out[i]].reverse() : out[i]
          const b = rj ? [...out[j]].reverse() : out[j]
          if (!same(a.at(-1)!, b[0]) || ends(b[0]) !== 2) continue
          out[i] = [...a, ...b.slice(1)]
          out.splice(j, 1)
          again = true
          break search
        }
  }
  return out
}

const result: Record<string, unknown> = {}
for (const [name, s] of Object.entries(symbols) as [string, any][]) {
  const lines: Pt[][] = [], f: Pt[][] = [], o: number[][] = []
  for (const p of s.primitives) {
    if (p.type === "circle") o.push([r(p.x), r(p.y), r(p.radius)])
    if (p.type === "box") lines.push([[p.x - p.width / 2, p.y - p.height / 2], [p.x + p.width / 2, p.y - p.height / 2], [p.x + p.width / 2, p.y + p.height / 2], [p.x - p.width / 2, p.y + p.height / 2], [p.x - p.width / 2, p.y - p.height / 2]])
    if (p.type !== "path" || p.points.length < 2) continue
    const pts = p.points.map((q: any) => [r(q.x), r(q.y)] as Pt)
    ;(p.fill ? f : lines).push(pts)
  }
  const joined = stitch(lines)
  const closed = (l: Pt[]) => l.length > 3 && same(l[0], l.at(-1)!)
  const flat = (ls: Pt[][]) => ls.map((l) => l.flat())
  result[name] = { c: [r(s.center.x), r(s.center.y)], p: flat(joined.filter((l) => !closed(l))), b: flat(joined.filter(closed)), f: flat(f), o }
}
await Bun.write(new URL("../app/Shared/Resources/symbols.json", import.meta.url), JSON.stringify(result))
console.log(`${Object.keys(result).length} symbols`)
