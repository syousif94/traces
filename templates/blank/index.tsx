import { boardW, boardH } from "./vars"
import manualEdits from "./manual-edits.json"

export default () => (
  <board width={`${boardW}mm`} height={`${boardH}mm`} manualEdits={manualEdits}>
  </board>
)
