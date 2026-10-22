# Tang Nano 20K Companion for macqd700-soc (Bring-Up Guide)

**Board Target**: Gowin Tang Nano 20K (GW2AR-LV18QN88C8/I7, PCB revision v3923)  
**Host Target**: Altera Arria V GX Starter Kit running `macqd700-soc` via Terasic P0033 (THDB-HTG)  
**Bitstream**: `src/impl/pnr/companion.fs` (SPI Flash) / `src/impl/pnr/companion.bin` (SRAM)

---

## 1. Physical Wiring Harness (Terasic P0033 Header J2)

The Terasic P0033 (THDB-HTG) daughtercard connects to the Arria V Starter Kit via:
* **Connector `J1`** (bottom of daughtercard): 180-pin HSTC/HSMC connector mating directly to Arria V **`J13` (HSMC Port A)**.
* **Headers `J2`, `J3`, `J4`** (top of daughtercard): Three 40-pin (2×20, 0.1") GPIO expansion headers.

All connections (power, ground, storage SPI, and input UART) connect to Header **`J2`** (referred to as `GPIO_0` / `JP1` in DE-series literature, defined in **Table 3.1** of the THDB-HTG User Manual):

| P0033 Header **J2** Pin | Signal Name | Direction (re: Arria) | Tang Nano 20K Pin | Tang Net | Connection & Protection |
|:---:|:---|:---:|:---:|:---|:---|
| **Pin 11** | `+5.0V` (`VCC5`) | Power Out | **`5V`** | `VCC5` | **Direct jumper** (powers board & supplies USB VBUS) |
| **Pin 12 / 30**| `GND` | Ground | **`GND`** | `GND` | **Direct jumper** (common reference ground) |
| **Pin 3** | `sd_sck` | Output (2.5V) | **Pin 27** | `host_sd_sck` | **Direct jumper** ($V_{IH} \ge 2.0\text{V}$) |
| **Pin 4** | `sd_mosi` | Output (2.5V) | **Pin 28** | `host_sd_mosi` | **Direct jumper** |
| **Pin 6** | `sd_cs_n` | Output (2.5V) | **Pin 26** | `host_sd_cs_n` | **Direct jumper** |
| **Pin 5** | `sd_miso` | Input (2.5V WPU) | **Pin 25** | `host_sd_miso` | **In-line $220\ \Omega$ series resistor** |
| **Pin 1** | `uart_rx` | Input (2.5V WPU) | **Pin 29** | `host_uart_tx` | **In-line $220\ \Omega$ series resistor** |

*(Pin 29 on J2 also provides regulated +3.3V, but +5V on Pin 11 is required to ensure downstream USB VBUS power for attached keyboard and mouse).*

### Visual Pinout of Header J2 (40-Pin Header on P0033)

```
                     P0033 Header J2 (Top View)
       (Odd Pin Row)                       (Even Pin Row)
   Pin 1  [uart_rx / Input]             Pin 2  [nc / uart_tx]
   Pin 3  [sd_sck / Output]            Pin 4  [sd_mosi / Output]
   Pin 5  [sd_miso / Input]             Pin 6  [sd_cs_n / Output]
   Pin 7  [nc]                          Pin 8  [nc]
   Pin 9  [nc]                          Pin 10 [nc]
   Pin 11 [+5.0V Power Out]             Pin 12 [GND]
     ...                                  ...
   Pin 29 [+3.3V Power Out]             Pin 30 [GND]
```

### Electrical Voltage Levels & Why Series Resistors Are Required

1. **Arria V I/O Voltage**: HSMC Port A (Banks 3 & 7) on the Arria V Starter Kit is powered by **$VCCIO = 2.5\text{ V}$**.
2. **Tang Nano I/O Voltage**: Tang Nano 20K GPIOs operate at **$3.3\text{ V}$ LVCMOS**.
3. **`DRIVE=8` vs. Output Voltage**: The `DRIVE=8` directive in `companion.cst` sets the driver output current capacity (8 mA), **not** the logic voltage rail. The Gowin outputs still drive to ~3.3 V.
4. **Tang Nano $\rightarrow$ Arria V Outputs (`Pin 25` / `Pin 29`)**:
   - Applying 3.3 V to an Arria V 2.5 V input pin forward-biases the FPGA's internal upper ESD clamp diode ($3.3\text{ V} - 2.5\text{ V} = 0.8\text{ V}$).
   - Inserting an in-line **$220\ \Omega$** series resistor ($100\ \Omega$ to $330\ \Omega$ range) limits this clamp diode current to $< 4\text{ mA}$, preventing overvoltage stress while ensuring clean digital signal integrity.
5. **Arria V $\rightarrow$ Tang Nano Inputs (`Pin 26`, `Pin 27`, `Pin 28`)**:
   - Arria V outputs drive 2.5 V.
   - The Tang Nano GW2AR-18 LVCMOS33 inputs require a minimum high threshold of $V_{IH,\text{min}} = 2.0\text{ V}$.
   - Because $2.5\text{ V} \ge 2.0\text{ V}$, direct wire connections without resistors or translators are completely safe and within specification.

---

## 2. Onboard Diagnostic LEDs & Visual Indicators

| LED | Indicator | Meaning |
|:---:|:---|:---|
| **LED 0** | Power / Reset | Solid ON when unreset and running |
| **LED 1** | SPI Host Active | ON when Arria V asserts `sd_cs_n` (active low) |
| **LED 2** | Sector Read | Blinks/ON during physical SD card sector read |
| **LED 3** | Sector Write | Blinks/ON during physical SD card sector write |
| **LED 4** | HID Activity | **150ms bright pulse** on every keypress, release, mouse move, or click |
| **LED 5** | Heartbeat | Toggles at ~1.6 Hz indicating 27 MHz system clock is running |
| **WS2812**| Multi-Color Status | • **Calm Cyan (`0x001008`)**: Idle & bridge ready<br>• **Bright Amber (`0x201800`)**: Keyboard event received<br>• **Bright Violet/Blue (`0x001025`)**: Mouse event received |

---

## 3. Tang Nano 20K v3923 BL616 Firmware Flashing

Tang Nano 20K revision **v3923** rerouted the BL616 MCU's SPI pins compared to older v3921 boards (using BL616 `GPIO 27` for MOSI and `GPIO 30` for MISO instead of `GPIO 3` and `GPIO 2`). Flashing standard older firmware results in non-functional USB peripherals.

From the latest [MiSTle-Dev/FPGA-Companion Releases](https://github.com/MiSTle-Dev/FPGA-Companion/releases) (v1.4.23+ / v1.4.29):
1. **Hold the "BOOT" button on the Tang Nano 20K while plugging into PC USB-C** to enter BL616 ISP bootloader mode.
2. In **BouffaloLab DevCube** (BLDevCube, BL616 tab):
   - Set **UART / Port** to the Tang Nano's COM/tty port.
   - Address **`0x00000`**: `bl616_fpga_partner_nano20k_v3923.bin` (or `bl616_fpga_partner_nano20k.bin`)
   - Address **`0x40000`**: `fpga_companion_nano20k_v3923.bin` *(CRITICAL: Must be the `v3923` binary!)*
   *(Alternatively, load `flash_nano20k_v3923.ini` which sets these automatically).*
3. Set **Chip Erase** to `False` (programmed section erase).
4. Click **Create & Download**.

---

## 4. Standalone USB HID Diagnostic (Before Connecting to Arria)

Once the BL616 firmware and FPGA bitstream are programmed:
1. **Power & USB Setup (VBUS Requirement)**:
   - When the Tang Nano 20K operates in USB host mode, downstream USB devices require 5V VBUS. On revision v3923, USB-C input power alone does not back-feed VBUS to host peripherals.
   - Supply **5V DC directly to the Tang Nano `5V` pin** and connect **`GND`** (e.g., from P0033 Header J2 Pin 11/12 or an external 5V bench supply).
   - Plug the USB keyboard and mouse into the USB-C port via an OTG adapter or powered USB hub.
2. **Visual Verification (Zero Extra Wires)**:
   - Observe **LED 5 blinking** at ~1.6 Hz and **WS2812 glowing Cyan**.
   - Tap any key on the keyboard: **LED 4 pulses bright for 150ms** and **WS2812 flashes Amber**.
   - Move or click the mouse: **LED 4 pulses** and **WS2812 flashes Violet/Blue**.
3. **Serial Terminal Verification (Optional)**:
   - Connect a 3.3V USB-UART adapter: `RX` -> Tang Nano **Pin 29** (`host_uart_tx`), `GND` -> Tang Nano **GND**.
   - Run the included diagnostic tool:
     ```bash
     python3 ./scripts/test_hid_uart.py
     ```
   - Shows decoded live keystrokes (ADB key name + make/break) and relative mouse movement coordinates.

---

## 5. Flashing the Tang Nano 20K Bitstream

To program into permanent SPI Flash on the Tang Nano 20K:
```bash
./scripts/flash_board.sh src/impl/pnr/companion.fs -f
```

To load temporarily into SRAM for rapid iteration:
```bash
./scripts/flash_board.sh src/impl/pnr/companion.fs -m
```

---

## 6. Verification Status

Both self-checking simulation suites pass with zero warnings or mismatches:
1. `sim/sd_spi_emulator_tb.sv`:
   - `CMD0` reset $\rightarrow$ `0x01`
   - `CMD8` condition check $\rightarrow$ `0x01`, `0x00 0x00 0x01 0xAA` echo
   - `CMD55` + `ACMD41` $\rightarrow$ `0x00`
   - `CMD58` OCR $\rightarrow$ `0x00`, `0xC0 0xFF 0x80 0x00` (SDHC bit 30 set)
   - `CMD18` bulk read (LBA 0 preload) $\rightarrow$ `0xFE` tokens, 512 bytes/sector, sequential auto-advance
   - `CMD12` stop transmission $\rightarrow$ busy release
   - `CMD24` single-block write $\rightarrow$ `0xFE` reception, `0x05` token, busy assertion and release
2. `sim/hid_uart_tb.sv`:
   - USB keyboard scancodes $\rightarrow$ Apple Desktop Bus (ADB) keycodes
   - Mouse button press/release $\rightarrow$ `[0x02, state, 0x00]`
   - Mouse relative motion $\rightarrow$ `[0x03, dx, dy]`
