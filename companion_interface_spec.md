# Tang Nano 20K Companion Interface Specification
**Document**: `docs/companion_interface_spec.md`  
**Host Target**: Altera Arria V GX Starter Kit (`5AGXFB3H4F35C4N`) running `macqd700-soc`  
**Companion Target**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, v3923) running `macqd700-soc-companion`  
**Breakout Hardware**: Terasic P0033 (THDB-HTG) on HSMC Port A (J13)  
**Date**: September 2026  

---

## 1. System Overview

```
 +-------------------------------------+       +------------------------------------+
 |   Gowin Tang Nano 20K (v3923)       |       |  Altera Arria V GX Starter Kit     |
 |                                     |       |  (5AGXFB3H4F35C4N)                 |
 |  [MicroSD Slot]                     |       |                                    |
 |    - Boot ROM (1 MiB @ LBA 0)       |       |  [HSMC Port A / Terasic P0033]     |
 |    - SCSI HDD Image (LBA 2048+)     |       |    - Bank 3 & 7 VCCIO: 2.5 V       |
 |                                     |       |                                    |
 |  [USB HID Host Controller]          |       |  [JP1 Header: Storage Link]        |
 |    - USB Mouse                      | ----> |    - SPI Mode 0 (200 kHz -> 25 MHz)|
 |    - USB Keyboard                   |       |    - CMD0/8/41/58/18/17/24         |
 |                                     |       |                                    |
 |  [I/O Levels: 3.3V LVCMOS]          |       |  [JP2 Header: HID Packet Link]     |
 |    - Outputs must be level-shifted  | ----> |    - SPI or High-Speed UART        |
 |      or series-resistor limited     |       |    - Feeds adb_inject.v directly   |
 +-------------------------------------+       +------------------------------------+
```

---

## 2. Storage Subsystem (SD SPI Emulation)

### 2.1 Interface Protocol
`macqd700-soc` drives a physical SD SPI master in **SPI Mode 0** ($\text{CPOL}=0, \text{CPHA}=0$, MSB first).  
The Tang Nano 20K should act as an **SPI SD Card Emulator** listening on JP1 Pins 3–6.

### 2.2 Phased Boot & Operational Lifecycle
1. **Phase A: Power-On Initialization (Clock: 200 kHz)**
   - Host sends $\ge 80$ dummy clocks with `sd_cs_n = 1`.
   - Host asserts `sd_cs_n = 0` and sends `CMD0` (arg `0x00000000`, CRC `0x95`). Companion replies with `R1 = 0x01` (`IDLE_STATE`).
   - Host sends `CMD8` (arg `0x000001AA`, CRC `0x87`). Companion replies with `R1 = 0x01` followed by 4-byte echo `0x00 0x00 0x01 0xAA`.
   - Host polls `CMD55` + `ACMD41` (arg `0x40000000`, HCS set). Companion replies with `R1 = 0x00` when ready.
   - Host sends `CMD58` (`READ_OCR`). Companion returns `R1 = 0x00` and OCR word with bit 30 set (SDHC/SDXC block addressing).
   - Host issues `CMD6` (switch function) to negotiate High-Speed mode.
   - Host issues `CMD9` (`SEND_CSD`) to read sector geometry (non-fatal; fallback 512 MB).

2. **Phase A: Bulk ROM Preload (Clock: 25 MHz or 12.5 MHz)**
   - Host issues a single multi-block read: **`CMD18` at LBA 0** for **2048 blocks** ($2048 \times 512\text{ B} = 1\text{ MiB}$ of `420dbff3.rom`).
   - For every 512-byte sector:
     - Companion sends data start token **`0xFE`**.
     - Companion transmits 512 data bytes.
     - Companion transmits 2-byte CRC16 (ignored if CRC checking disabled, but 2 dummy bytes must be clocked).
   - After block 2047, Host issues `CMD12` (`STOP_TRANSMISSION`).
   - Companion drives MISO low (busy) while terminating, then releases MISO high (`0xFF`).
   - Host asserts `boot_rom_loaded` and releases the 68040 CPU from reset.

3. **Phase B: Runtime SCSI Virtual HDD (Clock: 25 MHz)**
   - Host SCSI target driver (`sd_ctrl.v`) takes ownership of the SPI bus.
   - **Reads**: `CMD17` (single block) or `CMD18` (multi-block). Companion waits for command, responds with R1 `0x00`, sends `0xFE` token, followed by 512 bytes + 2 CRC bytes.
   - **Writes**: `CMD24` (single block) or `CMD25` (multi-block). Host sends `0xFE` token + 512 data bytes + CRC16. Companion replies with data response token **`0x05`** (data accepted), pulls MISO low (`0x00`) while writing to storage, and releases MISO high (`0xFF`) when ready.

### 2.3 Token Polling & Timing Latency
- The host explicitly polls MISO byte-by-byte for `0xFE` tokens and busy release.
- Arbitrary read access latency and write busy wait states are fully supported.
- Host watchdog timeout is $>10^9$ clock cycles ($>10$ seconds), providing massive margin.

---

## 3. Electrical Voltages & Interconnect Constraints

### 3.1 Voltage Rails & Logic Standards
- **Starter Kit HSMC Port A (Banks 3 and 7)**: Powered by **`VCCIO_2.5V`** (**2.5 V LVCMOS**).
- **P0033 Header Signals**: All I/O pins operate at **2.5 V logic levels**.
- **Tang Nano 20K GPIOs**: Operate at **3.3 V LVCMOS**.

### 3.2 Directional Voltage Compatibility
1. **Arria V $\rightarrow$ Tang Nano (Arria Outputs)**:
   - $V_{OH} \approx 2.4\text{ V} - 2.5\text{ V}$.
   - Tang Nano GW2AR-18 LVCMOS33 inputs require $V_{IH,\text{min}} = 2.0\text{ V}$.
   - **Direct connection is safe and compliant** without level shifters ($2.5\text{ V} > 2.0\text{ V}$).
2. **Tang Nano $\rightarrow$ Arria V (Tang Nano Outputs)**:
   - Tang Nano drives $V_{OH} \approx 3.3\text{ V}$.
   - Arria V 2.5V bank recommended maximum input is **$2.85\text{ V}$**.
   - **Level shifting is required**:
     - *Preferred*: Level translator IC (TXS0108E, TXB0108, or 74LVC/ALVC transceivers powered by $V_{CCA}=2.5\text{ V}$ and $V_{CCB}=3.3\text{ V}$).
     - *Alternative*: Series resistors ($100\ \Omega$ to $330\ \Omega$) on all Tang Nano output lines to limit FPGA clamp diode current.

### 3.3 Power Supply Delivery
- **Pin 29 on JP1, JP2, JP3**: Regulated **+3.3 V DC rail** from the Arria V Starter Kit (LTC3855). Can power the Tang Nano 20K board directly.
- **Pin 11 on JP1, JP2, JP3**: **+5.0 V DC rail** (generated by switching regulator Q1 on P0033).
- **Pins 12 & 30 on JP1, JP2, JP3**: System Ground (**GND**).

---

## 4. Input & ADB Subsystem

### 4.1 Internal Architecture
`macqd700-soc` contains an internal instruction-accurate Apple 342S0440-B PIC microcontroller (`adb_pic_modem.v` + `pic16c5x.v`) executing at 783.36 kHz $\phi_2$. It communicates over an internal bit-level PHY (`adb_phy.v`) with emulated keyboard and mouse devices.

### 4.2 Why Physical 1-Wire ADB is Avoided
Driving a single-wire open-drain ADB line externally requires sub-microsecond edge timing ($16\ \mu\text{s}$ vs $32\ \mu\text{s}$ bit pulses) and causes bus contention with the internal PIC microcontroller.

### 4.3 Packetized HID Delivery (`adb_inject.v`)
The emulated keyboard and mouse provide direct synchronous injection ports:
- **Keyboard (`adb_keyboard.v`)**:
  - `inj_kc_valid`: 1-cycle active-high pulse.
  - `inj_kc_byte [7:0]`: Mac ADB keycode (bit 7: 0 = key press, 1 = key release).
- **Mouse (`adb_mouse.v`)**:
  - `inj_btn_valid`: 1-cycle pulse.
  - `inj_btn_state`: 1 = pressed, 0 = released.
  - `inj_dx_valid`, `inj_dx [7:0]`: Signed 8-bit relative X displacement.
  - `inj_dy_valid`, `inj_dy [7:0]`: Signed 8-bit relative Y displacement.

### 4.4 Transport Protocol
The Tang Nano should send HID events using one of two methods:
1. **SPI Packets on JP2 (`comp_*`)**:
   - Synchronous SPI slave interface using `comp_sck`, `comp_mosi`, `comp_ss3`.
   - 3-byte packets: `[EVENT_TYPE, DATA0, DATA1]`.
2. **Serial UART on JP1 (`uart_rx`)**:
   - Asynchronous serial link at 115200 or 921600 baud, 8N1.

---

## 5. Header Pinout Tables

### Header J2 (`GPIO_0` / Table 3.1) — MicroSD SPI & Serial Link
The first 40-pin header on top of the P0033 daughtercard (Connector J2 on P0033 schematic).

| Header J2 Pin | P0033 Net | Arria V Ball | Net Name in SoC | Dir (re: Arria V) | Logic Level | Description |
|:---:|:---|:---:|:---|:---:|:---:|:---|
| **Pin 1** | `HSMC_CLKIN_n2` | `PIN_C2` | `uart_rx` | Input (WPU) | 2.5 V | Serial Rx / HID Packet In |
| **Pin 2** | `HSMC_RX_n16` | `PIN_C7` | `uart_tx` | Output | 2.5 V | Serial Tx / Status Out |
| **Pin 3** | `HSMC_CLKIN_p2` | `PIN_C1` | `sd_sck` | Output | 2.5 V | MicroSD SPI SCK ($200\text{ kHz} \rightarrow 25\text{ MHz}$) |
| **Pin 4** | `HSMC_RX_p16` | `PIN_B6` | `sd_mosi` | Output | 2.5 V | MicroSD SPI MOSI |
| **Pin 5** | `HSMC_TX_n16` | `PIN_B8` | `sd_miso` | Input (WPU) | 2.5 V | MicroSD SPI MISO *(Level shift from 3.3V)* |
| **Pin 6** | `HSMC_RX_n15` | `PIN_A6` | `sd_cs_n` | Output | 2.5 V | MicroSD SPI Chip Select (Active Low) |
| Pin 7–10| *Various* | *Various* | *Unused* | Tri-state | 2.5 V | Available spare GPIOs |
| **Pin 11**| `VCC5` | — | **+5.0 V** | Power Out | +5.0 V | **Powers Tang Nano & supplies USB VBUS** |
| **Pin 12**| `GND` | — | **GND** | Ground | 0.0 V | Common Ground |
| Pin 13–28| *Various* | *Various* | *Unused* | Tri-state | 2.5 V | Available spare GPIOs |
| **Pin 29**| `VCC33` | — | **+3.3 V** | Power Out | +3.3 V | Alternative 3.3V power out |
| **Pin 30**| `GND` | — | **GND** | Ground | 0.0 V | Common Ground |

### Header J3 (`GPIO_1` / Table 3.2) — Companion Dock & Control Link
The second 40-pin header on top of the P0033 daughtercard (Connector J3 on P0033 schematic).

| JP2 Pin | P0033 Net | Arria V Ball | Net Name in SoC | Dir (re: Arria V) | Logic Level | Description |
|:---:|:---|:---:|:---|:---:|:---:|:---|
| **Pin 1** | `HSMC_CLKIN_n1` | `PIN_AP2` | `comp_sck` | Input | 2.5 V | Companion SPI SCK |
| **Pin 2** | `HSMC_RX_n7` | `PIN_AH13`| `comp_mosi` | Input | 2.5 V | Companion SPI MOSI *(Level shift from 3.3V)* |
| **Pin 3** | `HSMC_CLKIN_p1` | `PIN_AN3` | `comp_miso` | Output (WPU) | 2.5 V | Companion SPI MISO |
| **Pin 4** | `HSMC_RX_p7` | `PIN_AJ13`| `comp_ss2` | Input | 2.5 V | Companion Select 2 (OSD) |
| **Pin 5** | `HSMC_TX_n7` | `PIN_AD6` | `comp_ss3` | Input | 2.5 V | Companion Select 3 (Gamepad / HID) |
| **Pin 6** | `HSMC_RX_n6` | `PIN_AG12`| `comp_ss4` | Input | 2.5 V | Companion Select 4 (Aux Storage) |
| **Pin 7** | `HSMC_TX_p7` | `PIN_AE6` | `comp_ready` | Output | 2.5 V | FPGA Ready (High when PLL & DDR calibrated) |
| **Pin 8** | `HSMC_RX_p6` | `PIN_AH12`| `comp_rst_n` | Input (WPU) | 2.5 V | Companion Reset (Active Low) |
| **Pin 11**| `VCC5` | — | **+5.0 V** | Power Out | +5.0 V | Optional +5V supply |
| **Pin 12**| `GND` | — | **GND** | Ground | 0.0 V | Common Ground |
| **Pin 29**| `VCC33` | — | **+3.3 V** | Power Out | +3.3 V | **Can power Tang Nano 20K** |
| **Pin 30**| `GND` | — | **GND** | Ground | 0.0 V | Common Ground |
