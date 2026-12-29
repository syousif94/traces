import { TYPE_C_31_M_12 } from "./imports/TYPE_C_31_M_12"
import { SS14 } from "./imports/SS14"

/** A USB 2.0 Type-C receptacle as a sink: 5.1k on each CC pin, both D+/D- pairs tied, VBUS
 *  through a Schottky diode onto the shared 5 V rail (so either port can power the board). */
export const UsbC = (props: { name: string; diode: string; ccA: string; ccB: string; dp: string; dm: string; pcbX: number; pcbY: number }) => (
  <>
    <TYPE_C_31_M_12 name={props.name} pcbX={props.pcbX} pcbY={props.pcbY} />
    <SS14 name={props.diode} pcbX={props.pcbX} pcbY={props.pcbY + 9} />
    <resistor name={props.ccA} resistance="5.1k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C25905"] }} pcbX={props.pcbX - 2} pcbY={props.pcbY + 5.5} cadModel={{ objUrl: "models/r0402.obj" }} />
    <resistor name={props.ccB} resistance="5.1k" footprint="0402" supplierPartNumbers={{ jlcpcb: ["C25905"] }} pcbX={props.pcbX + 2} pcbY={props.pcbY + 5.5} cadModel={{ objUrl: "models/r0402.obj" }} />

    <trace from={`.${props.name} > .VBUS1`} to={`net.${props.name}_VBUS`} />
    <trace from={`.${props.name} > .VBUS2`} to={`net.${props.name}_VBUS`} />
    <trace from={`.${props.diode} > .anode`} to={`net.${props.name}_VBUS`} />
    <trace from={`.${props.diode} > .cathode`} to="net.V5" />
    <trace from={`.${props.name} > .GND1`} to="net.GND" />
    <trace from={`.${props.name} > .GND2`} to="net.GND" />
    {/* Shell */}
    <trace from={`.${props.name} > .EH1`} to="net.GND" />
    <trace from={`.${props.name} > .EH2`} to="net.GND" />
    <trace from={`.${props.name} > .EH3`} to="net.GND" />
    <trace from={`.${props.name} > .EH4`} to="net.GND" />
    <trace from={`.${props.name} > .CC1`} to={`.${props.ccA} > .pin1`} />
    <trace from={`.${props.ccA} > .pin2`} to="net.GND" />
    <trace from={`.${props.name} > .CC2`} to={`.${props.ccB} > .pin1`} />
    <trace from={`.${props.ccB} > .pin2`} to="net.GND" />
    <trace from={`.${props.name} > .DP1`} to={`net.${props.dp}`} />
    <trace from={`.${props.name} > .DP2`} to={`net.${props.dp}`} />
    <trace from={`.${props.name} > .DN1`} to={`net.${props.dm}`} />
    <trace from={`.${props.name} > .DN2`} to={`net.${props.dm}`} />
  </>
)
