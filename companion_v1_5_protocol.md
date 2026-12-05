# `macqd700-soc` ↔ `macqd700-companion` v1.5 Wire Protocol Specification

**Status**: Draft v1.0 (Lockstep Contract)  
**Host**: Altera Arria V GX Starter Kit (`macqd700-soc`, branch `feature/arria5-port`)  
**Companion**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7` + BL616 USB Host MCU, `macqd700-companion` v1.5)  
**Date**: 2026-12-04  

---

## 1. Physical & Electrical Contract

### 1.1 Electrical Safety Invariant (MANDATORY)
- Arria V HSMC Port A (`J13`) → Terasic P0033 (`J2` / `JP2`) operates strictly at **2.5 V LVCMOS**.
- Tang Nano 20K GPIO operates at **3.3 V LVCMOS**.
- **Every Companion → Arria V line** MUST pass through either:
  - A **3.3 V ↔ 2.5 V bidirectional/unidirectional level shifter** (`SN74AXC4T774` or `TXU0204`) — **required** for `JP2` Companion SPI (4–6 MHz), OR
  - A **$\ge 220\ \Omega$ series current-limiting resistor** — acceptable only for 115,200-baud UART (`J2`).

### 1.2 Header Pinout & Backward Compatibility
All v1 `J2` signals remain **100% unchanged and backward-compatible**.

| Header | Signal (`quartus.tcl`) | Arria V Pin | Direction | Role |
|---|---|---|---|---|
| **J2 Pin 1** | `uart_rx` | `PIN_C2` | Comp → Arria | **v1 HID UART** (115,200 8-N-1, USB KB/Mouse → ADB) — *unchanged* |
| **J2 Pin 2** | `uart_tx` | `PIN_C7` | Arria → Comp | **v1.5 Event UART** (115,200 8-N-1, `user_pb`, `pram_dirty`, telemetry) |
| **J2 Pins 3–6** | `sd_sck/mosi/miso/cs_n` | `C1/B6/B8/A6` | Arria Master | **v1 Raw-LBA SD SPI** (ROM @ LBA 0, SCSI @ LBA 8192+) — *unchanged* |
| **JP2 Pin 1** | `comp_sck` | `PIN_AP2` | Comp → Arria | **v1.5 Companion SPI Clock** (Mode 0, 4–6 MHz) |
| **JP2 Pin 2** | `comp_mosi` | `PIN_AH13` | Comp → Arria | **v1.5 Companion SPI MOSI** |
| **JP2 Pin 3** | `comp_miso` | `PIN_AN3` | Arria → Comp | **v1.5 Companion SPI MISO** |
| **JP2 Pin 4** | `comp_ss2` | `PIN_AJ13` | Comp → Arria | **CS#2 (active-low): OSD Overlay** (`osd_overlay.v`) |
| **JP2 Pin 5** | `comp_ss3` | `PIN_AD6` | Comp → Arria | **CS#3 (active-low): SONIC L2 Ethernet** (`q700_eth_sonic` bridge) |
| **JP2 Pin 6** | `comp_ss4` | `PIN_AG12` | Comp → Arria | **CS#4 (active-low): PRAM & RTC Sideband** (`u_rtc`) |
| **JP2 Pin 7** | `comp_ready` | `PIN_AE6` | Arria → Comp | **Attention / IRQ** (active-high: `sonic_tx_ready \| pram_dirty \| pb_pending`) |
| **JP2 Pin 8** | `comp_rst_n` | `PIN_AH12` | Comp → Arria | **Companion Ready / Reset#** (weak pull-up on Arria V) |

### 1.3 SPI Bus Parameters (`JP2`)
- **Master**: Tang Nano 20K (Gowin FPGA / BL616).
- **Slave**: Arria V (`core_clk` = **40 MHz** SPI sampling domain; `pb_clk` = **20 MHz** RTC/peripheral domain).
- **Mode**: **SPI Mode 0** (`CPOL = 0`, `CPHA = 0`), **MSB-first**.
- **Clock**: **4–6 MHz** nominal (**6 MHz max** — guarantees $\ge 6.6\times$ oversampling in the 40 MHz `core_clk` domain; 6 MHz transfers a 1,514-byte Ethernet frame in ~2.0 ms).
- **Framing**: Every transaction begins on the falling edge of its dedicated chip-select (`comp_ss2`, `comp_ss3`, or `comp_ss4`) and terminates on the rising edge. Only one CS# may be asserted at a time.
- **Attention Line (`comp_ready`, `PIN_AE6`)**: Active-high, gated by `pll_locked & ddr_cal_done`: asserts whenever `sonic_tx_ready | pram_dirty | pb_pending` is high. The companion may use this as an interrupt/wakeup rather than busy-polling.

---

## 2. `J2` Bidirectional UART Framing (115,200 baud, 8-N-1)

### 2.1 `uart_rx` (Companion → Arria V, Existing v1 — Unchanged)
3-byte packet `[EVENT_TYPE, DATA0, DATA1]` with 1 ms idle resynchronization timeout (see `rtl/board/companion_uart_hid.v`):
- `0x01`: Keyboard event (`DATA0` = Mac ADB keycode, bit 7 = release; `DATA1` = `0x00`)
- `0x02`: Mouse motion, button UP (`DATA0` = signed `dX`, `DATA1` = signed `dY`)
- `0x82`: Mouse motion, button DOWN (`DATA0` = signed `dX`, `DATA1` = signed `dY`)
- `0x03`: Mouse button state (`DATA0` = `1` pressed / `0` released, `DATA1` = `0x00`)

### 2.2 `uart_tx` (Arria V → Companion, New in v1.5)
Dedicated to the Arria V → Companion asynchronous event stream on Arria V (replaces legacy SCC TX routing on `PIN_C7`). Mirrors the exact 3-byte packet format `[EVENT_TYPE, DATA0, DATA1]` with 1 ms idle resync:

| `EVENT_TYPE` | Meaning | `DATA0` | `DATA1` |
|---|---|---|---|
| `0x10` | **User Pushbutton Edge** | Active-high debounced `user_pb[2:0]` state (`bit 0` = **S5 OSD toggle** — repurposed from NMI, `bit 1` = S6 Warm CPU Reset, `bit 2` = S7 Hard Reset) | Rising-edge press mask (`bits [2:0]`) |
| `0x11` | **PRAM Dirty Advisory** | `0x01` (Mac OS modified PRAM/XPRAM) | `0x00` |
| `0x12` | **Status Heartbeat** (1 Hz, optional) | `{boot_rom_loaded, dafb_video_active, sonic_rx_en, pram_dirty, 4'b0}` | Active DAFB resolution code |

---

## 3. Channel `comp_ss3`: SONIC Layer-2 Ethernet Bridge

### 3.1 Architectural Contract with `q700_sonic_tx.sv` & `q700_sonic_rx.sv`
- **Payload-Only Layer-2 Frames (NO 4-Byte Wire FCS)**:
  - **TX (`q700_sonic_tx` → Companion)**: `q700_sonic_tx` streams 14..1514 byte raw Ethernet II / 802.3 frames **without FCS** on `sonic_mac_tx_t*`. Arria V buffers the frame in a 2 KiB M10K TX FIFO and raises `tx_frame_ready` (and `comp_ready`). Once the companion reads the frame via `ETH_TX_POP` and deasserts `comp_ss3`, Arria V pulses `sonic_mac_tx_cpl_valid` to complete the SONIC TX descriptor.
  - **RX (Companion → `q700_sonic_rx`)**: Companion sends 14..1514 byte raw L2 frames **without FCS** via `ETH_RX_PUSH` (matching USB-Ethernet CDC-ECM/RNDIS/ASIX, which already omit FCS). `q700_sonic_rx` performs CAM/broadcast/multicast filtering and **recomputes & appends the 4-byte Ethernet CRC-32 FCS** before DMA-ing into Mac RAM.
- **Local Loopback (`RCR_LB != 0`)**: Handled **100% inside Arria V**. When `sonic_loopback = (rx_dbg_rcr & 16'h0600) != 0`, TX frames loop directly into `sonic_mac_rx_*` and immediately pulse `sonic_mac_tx_cpl_valid` without touching `JP2` SPI. This satisfies EtherTalk / MacTCP / Open Transport init self-tests with zero companion latency.
- **Receiver Disabled Drain (`sonic_rx_drain = !rx_enable_core`)**: Frames pushed while the SONIC receiver is disabled are silently drained on Arria V so the first `CR_RXEN` never inherits stale frames.

### 3.2 `comp_ss3` Command Set

| Cmd | Name | MOSI Sequence | MISO Sequence | Notes |
|---|---|---|---|---|
| `0x01` | `ETH_STATUS` | `0x01`, `0x00`×4 | `0x00`, `FLAGS`, `TX_LEN[15:8]`, `TX_LEN[7:0]`, `RX_FREE` | `FLAGS`: b0=`tx_ready`, b1=`rx_space`, b2=`rx_en`, b3=`loopback`, b4=`tx_ovf`, b5=`rx_ovf`. `RX_FREE` = free 256B blocks in RX FIFO (`0..8`). |
| `0x02` | `ETH_TX_POP` | `0x02`, `0x00`×(3+N) | `0x00`, `0x00` (dummy), `LEN[15:8]`, `LEN[7:0]`, `DATA[0..N-1]` | Reads oldest TX frame (`N = LEN`, 14..1514). If `LEN == 0`, no frame pending. Rising `comp_ss3` after `N` bytes commits pop & pulses `tx_cpl_valid`. |
| `0x03` | `ETH_RX_PUSH` | `0x03`, `LEN[15:8]`, `LEN[7:0]`, `DATA[0..N-1]` | `0x00`×(3+N) | Pushes 1 L2 frame (14..1514 bytes, no FCS) into Arria V RX FIFO. Rising `comp_ss3` commits `tlast=1, tuser=0` (truncated frame aborts with `tuser=1`). |
| `0x04` | `ETH_SET_MAC` | `0x04`, `MAC[0..5]` | `0x00`×7 | Optional: overrides default Apple OUI PROM (`00:05:02:00:00:00`) before Mac OS probes `0x5000_8000`. |

---

## 4. Channel `comp_ss4`: Persistent PRAM (`LBA 2048`) & NTP RTC

### 4.1 Raw MicroSD Sector `LBA 2048` Format (512 Bytes, Little-Endian)
Stored in the unused gap (`LBA 2048..8191`) between Boot ROM (`LBA 0..2047`) and SCSI HDD (`LBA 8192+`):

| Offset | Size | Field | Value / Description |
|---|---|---|---|
| `0..3` | 4 B | `magic` | `0x4D415250` (`"PRAM"`, little-endian) |
| `4..7` | 4 B | `version` | `1` (`0x00000001`) |
| `8..263` | 256 B | `xpram[0..255]` | Full 256-byte Mac Quadra 700 XPRAM image |
| `264..267` | 4 B | `last_mac_epoch_sec` | Seconds since `1904-01-01 00:00:00` (offline fallback) |
| `268..271` | 4 B | `crc32` | Standard IEEE 802.3 CRC-32 over bytes `0..267` |
| `272..511` | 240 B | `reserved` | Zero-filled (`0x00`) |

### 4.2 `comp_ss4` Command Set (Wired to `rtl/mac/rtc.v` Sideband)

| Cmd | Name | MOSI Sequence | MISO Sequence | Notes |
|---|---|---|---|---|
| `0x01` | `RTC_STATUS` | `0x01`, `0x00` | `0x00`, `FLAGS` | `FLAGS`: b0=`pram_dirty`, b1=`cpu_in_reset`, b2=`boot_rom_loaded`. |
| `0x02` | `PRAM_WRITE` | `0x02`, `ADDR`, `DATA[0..K-1]` | `0x00`×(2+K) | Auto-incrementing write via `pram_ext_we` (1..256 bytes, wraps at 255). **Does NOT set `pram_dirty`.** Works while CPU is in reset. |
| `0x03` | `PRAM_READ` | `0x03`, `ADDR`, `0x00`×(1+K) | `0x00`, `0x00`, `0x00` (dummy), `DATA[0..K-1]` | Auto-incrementing read via `pram_ext_rdata` (1..256 bytes). |
| `0x04` | `RTC_SET_SEC` | `0x04`, `SEC[31:24]`, `SEC[23:16]`, `SEC[15:8]`, `SEC[7:0]` | `0x00`×5 | Latches 32-bit Mac epoch seconds and pulses `sec_ext_we` (big-endian on wire). |
| `0x05` | `RTC_GET_SEC` | `0x05`, `0x00`×5 | `0x00`, `0x00` (dummy), `SEC[31:24]`, `SEC[23:16]`, `SEC[15:8]`, `SEC[7:0]` | Snapshots live `sec_ext_rdata[31:0]`. |
| `0x06` | `PRAM_DIRTY_CLR` | `0x06` | `0x00` | Pulses `pram_dirty_clr` after companion writes `LBA 2048`. Concurrent 68k PRAM write wins over clear. |
| `0x07` | `PRAM_ZAP` | `0x07`, `0xA5` | `0x00`, `0x00` | Pulses `pram_clear` (Cmd-Opt-P-R recovery). Ignored unless confirm byte is `0xA5`. |
| `0x08` | `SYS_CTRL` | `0x08`, `0xA5`, `ACTION` | `0x00`×3 | OSD system controls (ignored unless confirm byte is `0xA5`): `ACTION=0x01` pulse NMI (Programmer's Switch / MacsBug), `0x02` Warm CPU Reset, `0x03` Full SoC Reset. |

### 4.3 Companion Lifecycle Sequence
1. **Cold Power-On**: Companion reads MicroSD `LBA 2048`. If `magic == "PRAM"` and `crc32` passes, companion issues `PRAM_WRITE` (256 bytes) + `RTC_SET_SEC` (`last_mac_epoch_sec`) during early ROM preload (before 68040 reset release).
2. **Warm Restart (`Special -> Restart`)**: `u_rtc.seconds`, `pram`, and `pram_dirty` survive warm `rst` (`por_rst` only resets on cold power-on). No companion reload required.
3. **Dirty Flush**: On `uart_tx` event `0x11` or `RTC_STATUS.pram_dirty == 1`, companion debounces 1–2 s, issues `PRAM_READ` (256 bytes) + `RTC_GET_SEC`, writes `LBA 2048` with updated CRC-32, then issues `PRAM_DIRTY_CLR`.
4. **NTP Sync**: Once BL616 acquires DHCP + NTP UTC `unix_sec`, companion computes `mac_sec = unix_sec + 2082844800 + tz_offset_sec` and issues `RTC_SET_SEC`.

---

## 5. Channel `comp_ss2`: MacNano-Style OSD Overlay (`osd_overlay.v`)

### 5.1 Framebuffer Geometry & Compositing
- **Native Bitmap**: `256 × 128` 1bpp (**4,096 bytes = 1 M10K block** on Arria V), displayed centered at `2×` scale (`512 × 256` pixels) inside the `832 × 624` active Mac area on `1280 × 720` HDMI.
- **Compositing**: Inside `video_top_arria5.v` (`px_clk` domain), when `osd_enable == 1` and `(x, y)` is inside the OSD box:
  - Foreground pixel (`bit == 1`): solid white (`#F8F8F8`).
  - Background pixel (`bit == 0`): 50% dimmed Mac video (`{r[7:1], g[7:1], b[7:1]}`) when `alpha_dim == 1`, or opaque dark slate (`#141820`) when `alpha_dim == 0`.

### 5.2 `comp_ss2` Command Set

| Cmd | Name | MOSI Sequence | MISO Sequence | Notes |
|---|---|---|---|---|
| `0x01` | `OSD_CTRL` | `0x01`, `CTRL` | `0x00`, `0x00` | `CTRL`: b0=`osd_enable`, b1=`alpha_dim`, b[3:2]=`scale` (`00`=1×, `01`=2×). |
| `0x02` | `OSD_ROW_WRITE` | `0x02`, `ROW[6:0]`, `BYTES[0..31]` | `0x00`×34 | Writes 1 full 256-pixel row (32 bytes, MSB-first = leftmost pixel) to dual-port M10K. |
| `0x03` | `OSD_CLEAR` | `0x03` | `0x00` | Clears all 128 rows to `0x00` (4,096 `core_clk` cycles ≈ 102 µs). |

### 5.3 Input Hijack & Toggle Contract
- **Toggle Sources**:
  1. USB Keyboard **`F12`**: Intercepted by companion (never sent to `uart_rx` / ADB).
  2. Arria V **`user_pb[0]` (S5)**: Explicitly repurposed from hardware NMI to OSD toggle; Arria V sends `[0x10, state, 0x01]` over `uart_tx` (NMI / Programmer's Switch is instead exposed inside the OSD menu via `comp_ss4` `0x08 SYS_CTRL` `ACTION=0x01`).
- While OSD is active, companion routes `Up` / `Down` / `Left` / `Right` / `Enter` / `Esc` to its local OSD menu and suppresses ADB forwarding.
