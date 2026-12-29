import { ESP32_S3_WROOM_1_N8R8 } from "./imports/ESP32_S3_WROOM_1_N8R8"
import { TS_1187A_B_A_B } from "./imports/TS_1187A_B_A_B"
import { UsbC } from "./usb"
import { Power } from "./power"
import { Uart } from "./uart"
import { boardW, boardH } from "./vars"
import manualEdits from "./manual-edits.json"

/**
 * ESP32-S3 dev board: ESP32-S3-WROOM-1-N8R8 module, two USB-C ports (J1 to the S3's native
 * USB on IO19/IO20, J2 through a CH340C to UART0), either one powering the board through an
 * AMS1117-3.3, BOOT and RESET buttons and a power LED. Every IC is a real JLCPCB part.
 */
export default () => (
  <board width={`${boardW}mm`} height={`${boardH}mm`} manualEdits={manualEdits}>
    {/* Antenna at the top edge, clear of copper. */}
    <ESP32_S3_WROOM_1_N8R8 name="U1" pcbX={0} pcbY={13} />
    <capacitor name="C3" capacitance="100nF" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C1525"] }} pcbX={-13} pcbY={20} cadModel={{ objUrl: "models/c0402.obj" }} />
    <capacitor name="C4" capacitance="10uF" footprint="0603" supplierPartNumbers={{ jlcpcb: ["C19702"] }} pcbX={-13} pcbY={17} cadModel={{ objUrl: "models/c0603.obj" }} />
    <trace from=".U1 > .pin2" to="net.V3_3" />
    <trace from=".U1 > .GND1" to="net.GND" />
    <trace from=".U1 > .GND2" to="net.GND" />
    <trace from=".U1 > .GND3" to="net.GND" />
    <trace from=".C3 > .pin1" to="net.V3_3" />
    <trace from=".C3 > .pin2" to="net.GND" />
    <trace from=".C4 > .pin1" to="net.V3_3" />
    <trace from=".C4 > .pin2" to="net.GND" />

    {/* EN: RC power-on reset and the RESET button. */}
    <resistor name="R3" resistance="10k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C25744"] }} pcbX={-13} pcbY={8} cadModel={{ objUrl: "models/r0402.obj" }} />
    <capacitor name="C6" capacitance="1uF" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C52923"] }} pcbX={-13} pcbY={5.5} cadModel={{ objUrl: "models/c0402.obj" }} />
    <TS_1187A_B_A_B name="SW2" pcbX={12} pcbY={-2} />
    <trace from=".U1 > .EN" to="net.EN" />
    <trace from=".R3 > .pin1" to="net.V3_3" />
    <trace from=".R3 > .pin2" to="net.EN" />
    <trace from=".C6 > .pin1" to="net.EN" />
    <trace from=".C6 > .pin2" to="net.GND" />
    <trace from=".SW2 > .A" to="net.EN" />
    <trace from=".SW2 > .C" to="net.GND" />
    <trace from=".SW2 > .B" to="net.EN" />
    <trace from=".SW2 > .D" to="net.GND" />

    {/* IO0: strapping pull-up and the BOOT button. */}
    <resistor name="R4" resistance="10k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C25744"] }} pcbX={13} pcbY={8} cadModel={{ objUrl: "models/r0402.obj" }} />
    <TS_1187A_B_A_B name="SW1" pcbX={-11} pcbY={-2} />
    <trace from=".U1 > .IO0" to="net.IO0" />
    <trace from=".R4 > .pin1" to="net.V3_3" />
    <trace from=".R4 > .pin2" to="net.IO0" />
    <trace from=".SW1 > .A" to="net.IO0" />
    <trace from=".SW1 > .C" to="net.GND" />
    <trace from=".SW1 > .B" to="net.IO0" />
    <trace from=".SW1 > .D" to="net.GND" />

    {/* Native USB (J1) and UART0 (J2 via the CH340C). */}
    <trace from=".U1 > .IO20" to="net.USB_DP" />
    <trace from=".U1 > .IO19" to="net.USB_DM" />
    <trace from=".U1 > .TXD0" to="net.U0TXD" />
    <trace from=".U1 > .RXD0" to="net.U0RXD" />

    <UsbC name="J1" diode="D1" ccA="R1" ccB="R2" dp="USB_DP" dm="USB_DM" pcbX={-9} pcbY={-25.2} />
    <UsbC name="J2" diode="D2" ccA="R8" ccB="R9" dp="UART_DP" dm="UART_DM" pcbX={9} pcbY={-25.2} />
    <Power />
    <Uart />
  </board>
)
