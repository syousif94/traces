import { CH340C } from "./imports/CH340C"

/** USB-UART bridge on the second port, with the usual two-transistor auto-program circuit:
 *  DTR/RTS pull EN and IO0 so flashing over UART needs no buttons. */
export const Uart = () => (
  <>
    <CH340C name="U3" pcbX={8} pcbY={-10} />
    <capacitor name="C5" capacitance="100nF" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C1525"] }} pcbX={14.5} pcbY={-10} pcbRotation={90} cadModel={{ objUrl: "models/c0402.obj" }} />
    <transistor name="Q1" type="npn" footprint="sot23" manufacturerPartNumber="MMBT3904" supplierPartNumbers={{ jlcpcb: ["C20526"] }} pcbX={-0.5} pcbY={-1.5} cadModel={{ objUrl: "models/sot23.obj" }} />
    <transistor name="Q2" type="npn" footprint="sot23" manufacturerPartNumber="MMBT3904" supplierPartNumbers={{ jlcpcb: ["C20526"] }} pcbX={5.5} pcbY={-1.5} cadModel={{ objUrl: "models/sot23.obj" }} />
    <resistor name="R6" resistance="10k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C25744"] }} pcbX={-0.5} pcbY={-4.5} cadModel={{ objUrl: "models/r0402.obj" }} />
    <resistor name="R7" resistance="10k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C25744"] }} pcbX={5.5} pcbY={-4.5} cadModel={{ objUrl: "models/r0402.obj" }} />

    <trace from=".U3 > .VCC" to="net.V3_3" />
    <trace from=".U3 > .V3" to="net.V3_3" />
    <trace from=".U3 > .GND" to="net.GND" />
    <trace from=".C5 > .pin1" to="net.V3_3" />
    <trace from=".C5 > .pin2" to="net.GND" />
    <trace from=".U3 > .D_POS" to="net.UART_DP" />
    <trace from=".U3 > .D_NEG" to="net.UART_DM" />
    <trace from=".U3 > .TXD" to="net.U0RXD" />
    <trace from=".U3 > .RXD" to="net.U0TXD" />
    <trace from=".U3 > .N_DTR" to="net.DTR" />
    <trace from=".U3 > .N_RTS" to="net.RTS" />

    <trace from="net.DTR" to=".R6 > .pin1" />
    <trace from=".R6 > .pin2" to=".Q1 > .base" />
    <trace from=".Q1 > .emitter" to="net.RTS" />
    <trace from=".Q1 > .collector" to="net.EN" />
    <trace from="net.RTS" to=".R7 > .pin1" />
    <trace from=".R7 > .pin2" to=".Q2 > .base" />
    <trace from=".Q2 > .emitter" to="net.DTR" />
    <trace from=".Q2 > .collector" to="net.IO0" />
  </>
)
