import { AMS1117_3_3 } from "./imports/AMS1117_3_3"

/** 5 V (either USB-C port) → 3.3 V, 1 A LDO, with a power LED. */
export const Power = () => (
  <>
    <AMS1117_3_3 name="U2" pcbX={-8} pcbY={-10} />
    <capacitor name="C1" capacitance="10uF" footprint="0603" supplierPartNumbers={{ jlcpcb: ["C19702"] }} pcbX={-14.5} pcbY={-10} pcbRotation={90} cadModel={{ objUrl: "models/c0603.obj" }} />
    <capacitor name="C2" capacitance="22uF" footprint="0805" supplierPartNumbers={{ jlcpcb: ["C45783"] }} pcbX={-1.5} pcbY={-10} pcbRotation={90} cadModel={{ objUrl: "models/c0805.obj" }} />
    <led name="LED1" color="green" footprint="0603" supplierPartNumbers={{ jlcpcb: ["C72043"] }} pcbX={-4.5} pcbY={-2} cadModel={{ objUrl: "models/led0603.obj" }} />
    <resistor name="R5" resistance="1k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C11702"] }} pcbX={-4.5} pcbY={-4.5} cadModel={{ objUrl: "models/r0402.obj" }} />

    <trace from=".U2 > .VIN" to="net.V5" />
    <trace from=".U2 > .VOUT1" to="net.V3_3" />
    <trace from=".U2 > .VOUT2" to="net.V3_3" />
    <trace from=".U2 > .GND" to="net.GND" />
    <trace from=".C1 > .pin1" to="net.V5" />
    <trace from=".C1 > .pin2" to="net.GND" />
    <trace from=".C2 > .pin1" to="net.V3_3" />
    <trace from=".C2 > .pin2" to="net.GND" />
    <trace from=".R5 > .pin1" to="net.V3_3" />
    <trace from=".R5 > .pin2" to=".LED1 > .anode" />
    <trace from=".LED1 > .cathode" to="net.GND" />
  </>
)
