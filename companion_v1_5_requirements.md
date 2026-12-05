# Requirements: `macqd700-soc-companion` v1.5 (Tang Nano 20K — Ethernet, Persistent PRAM/NTP, OSD & Hardware ADB)

**Target Repo / Branch**: Private `NanoMac` / `macqd700-soc-companion` fork, branch `feature/macqd700-soc-companion`  
**Target Hardware**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, PCB v3923, onboard BL616 USB Host MCU)  
**Host System**: Altera Arria V GX Starter Kit (`macqd700-soc`, branch `feature/arria5-port`, verified standalone CFI-flash baseline `0x27937722` / commit `7dda5ff`)  
**Date**: 2026-12-04  

---

## 1. Executive Summary & Architectural Decision (Why v1.5 on Tang Nano 20K)

The Arria V host (`macqd700-soc`) has reached **Milestone 11 Option A**: true zero-JTAG standalone power-on boot from onboard CFI Flash (`User Hardware 1` @ `0x01640000`, `SW4.3 = ON`) → SD Sector 0 ROM → native POST + audible 48 kHz HDMI startup chime → crisp **832×624 "Millions" (24bpp)** System 7.5.3 Finder with working USB keyboard/mouse and persistent SCSI read/write storage.

Rather than migrating immediately to a standalone BL616 dev board (deferred to a future v2), we are staying on the **already-wired, proven Tang Nano 20K v1 hardware rig** and extending it to **`macqd700-companion` v1.5** with four capabilities:

1. **P0 — USB-to-Ethernet Layer-2 Frame Bridge** (for Arria V `u_q700_eth_sonic` with `ETH_ENABLE=1`) + companion DHCP/NTP.
2. **P1 — Persistent PRAM + NTP Wall-Clock RTC Sync** (using raw SD sector **`LBA 2048`** in the unused gap between ROM and SCSI HDD — zero FAT32 rewrite required).
3. **P2 — MacNano-Style On-Screen Display (OSD) Overlay** rendered by the companion and composited onto Arria V's onboard HDMI 1.4a output, toggled via **`F12`** on the USB keyboard or an **Arria V User Pushbutton (`user_pb`)**.
4. **P3 (Optional) — Hardware ADB Port** for connecting genuine Apple ADB keyboards/mice.

> **Invariant — Keep Existing `J2` Harness Unbroken**:
> The working `J2` raw-sector SD SPI emulator (`sd_sck`, `sd_mosi`, `sd_miso`, `sd_cs_n`) and 115,200-baud ADB UART (`Pin 29 → J2 Pin 1 / uart_rx`) must remain 100% backward-compatible throughout v1.5 bring-up.

---

## 2. Electrical & Physical Link Contract (Arria V ↔ Tang Nano 20K)

### 2.1 CRITICAL Electrical Safety Rule
- Terasic P0033 (HSMC Port A, Headers `J2` / `JP2`) operates strictly at **2.5 V LVCMOS**.
- Tang Nano 20K GPIO outputs are **3.3 V LVCMOS**.
- **Every Tang Nano 20K → Arria V input line MUST use either:**
  - A **3.3 V ↔ 2.5 V level shifter** (recommended for $\ge 10\text{ MHz}$ Companion SPI, e.g., `SN74AXC4T774` or `TXU0204`), **or**
  - A **$\ge 220\ \Omega$ series current-limiting resistor** (acceptable for UART and low-speed control lines).

### 2.2 Existing + Planned Header Assignments (Already Pinned in `synth/arria5/quartus.tcl`)
| Channel | Purpose | Arria V Signals (`quartus.tcl`) | Direction | Notes |
|---|---|---|---|---|
| **Disk SPI (`J2` Pins 3–6)** | Raw-LBA SD emulator (ROM @ LBA 0, SCSI @ LBA 8192+) | `sd_sck`, `sd_mosi`, `sd_miso`, `sd_cs_n` | Arria V Master | **Keep untouched** (proven in v1) |
| **HID UART (`J2` Pins 1–2)** | USB HID → ADB packets (`uart_rx`) + optional Arria→Companion events (`uart_tx`) | `uart_rx` (`PIN_C2`), `uart_tx` (`PIN_C7`) | Bidirectional | `uart_rx` active in v1; `uart_tx` available for `user_pb` / status |
| **Companion SPI (`JP2`)** | High-speed sideband: **Ethernet L2 frames**, **PRAM/RTC sync**, **OSD bitmap/commands** | `comp_sck` (`PIN_AP2`), `comp_mosi` (`PIN_AH13`), `comp_miso` (`PIN_AN3`), `comp_ss*` (incl. `comp_ss2` `PIN_AJ13` reserved for OSD) | Companion Master (or Arria Master — finalize in protocol header) | Level-shift 3.3 V ↔ 2.5 V |

---

## 3. Feature Specifications

### 3.1 Feature 1 (P0): USB-to-Ethernet Layer-2 Bridge (`SONIC ETH_ENABLE`)
- **Topology**: USB hub plugged into Tang Nano 20K USB-C Host port carrying **USB Keyboard + USB Mouse + USB-Ethernet adapter** (CDC-ECM / RNDIS / ASIX supported by upstream `FPGA-Companion` BL616 USB stack).
- **Host Side (`macqd700-soc`)**:
  - Enabling `ETH_ENABLE=1` activates `u_q700_eth_sonic` (Quadra 700 DP83932 SONIC MAC, `.PACKET_ENGINE(1)`), exposing a clean **Layer-2 TX/RX packet FIFO/stream** + MAC address PROM (`08:00:07:xx:xx:xx` or companion-supplied MAC).
- **Companion Side (`macqd700-companion` v1.5)**:
  1. Bring up USB-Ethernet in the BL616 USB host stack alongside USB HID keyboard/mouse.
  2. Maintain a local lwIP stack on the BL616 (DHCP client) for **NTP** and optional companion diagnostics, while bridging raw Layer-2 Ethernet frames (60–1518 bytes, excluding FCS or with FCS clearly specified in the shared header) to/from the Arria V SONIC stream over the Gowin FPGA FIFO + `JP2` SPI link.
  3. Support promiscuous or MAC-filtered RX forwarding so Mac OS **AppleTalk**, **MacTCP**, and **Open Transport** see native Quadra 700 Built-in Ethernet.
- **Verification Gate**:
  - Mac OS Network / TCP/IP CDEV detects Built-in Ethernet, receives DHCP or static IP, responds to `ping` from LAN, and passes sustained TX/RX without FIFO overrun or dropping USB keyboard/mouse packets.

### 3.2 Feature 2 (P1): Persistent PRAM (Raw Sector `LBA 2048`) & NTP Wall-Clock RTC
- **SD Card Raw-Sector Map (Zero FAT32 Rewrite Required)**:
  - `LBA 0 .. 2047` (1 MiB): Quadra 700 Boot ROM (`420dbff3_patched_fixed.rom`) — *unchanged*.
  - **`LBA 2048` (512 bytes)**: **Persistent PRAM + Last Timestamp Record** (inside the 3 MiB unused gap `LBA 2048 .. 8191`).
  - `LBA 8192+`: Virtual SCSI Hard Disk (`bootable-mac-disk.hda`) — *unchanged*.
- **`LBA 2048` Record Format (512 bytes, little-endian header)**:
  - Bytes `0..3`: Magic `0x4D415250` (`"PRAM"`).
  - Bytes `4..7`: Format version (`1`).
  - Bytes `8..263`: **256-byte Mac XPRAM** (`pram[0..255]`).
  - Bytes `264..267`: **32-bit `last_mac_epoch_sec`** (seconds since `1904-01-01 00:00:00`, fallback when offline).
  - Bytes `268..271`: **CRC-32** over bytes `0..267`.
  - Bytes `272..511`: Reserved (`0x00`).
- **Companion Lifecycle**:
  1. **Cold Boot Load**: Read `LBA 2048` from MicroSD. If magic + CRC-32 are valid, push the 256-byte XPRAM and `last_mac_epoch_sec` to Arria V `u_rtc` over the sideband link (ideally before 68040 reset release, or during early ROM preload).
  2. **Dirty Flush**: Whenever Arria V `u_rtc` flags `pram_dirty = 1` (Mac OS wrote to PRAM via VIA1 RTC serial port), debounce ~1–2 s, read back the 256-byte XPRAM + current `seconds`, recompute CRC-32, and write `LBA 2048` back to MicroSD.
  3. **NTP Sync**: Once USB-Ethernet acquires DHCP + NTP UTC time, compute `mac_sec = unix_sec + 2082844800` (applying configured timezone offset if desired) and push `mac_sec` into Arria V `u_rtc.seconds` over the sideband link.
- **Verification Gate**:
  - Enable 32-Bit Addressing + change Monitor depth / Sound volume / Date & Time → full power-cycle → Mac OS boots directly into 32-Bit mode with saved settings and real current wall-clock time.

### 3.3 Feature 3 (P2): MacNano-Style OSD Overlay on Arria V HDMI
- **Architecture**: Arria V continues to drive its onboard **HDMI 1.4a** output (`832×624 @ 24bpp` centered in `1280×720` + 48 kHz stereo audio). The companion renders **only** the OSD bitmap (e.g., `256×64` or `320×128` 1bpp/2bpp, ~2–4 KB) and pushes row/tile updates + `OSD_ON`/`OSD_OFF` commands over the Companion SPI (`comp_ss2`) to a small compositor inside `video_top_arria5.v`.
- **Toggle & Input Hijack Behavior**:
  1. **`F12` on USB Keyboard**: Companion intercepts USB HID `F12` (does **not** forward to ADB), toggles OSD on/off, and while OSD is open routes `Up`/`Down`/`Left`/`Right`/`Enter`/`Esc` to the OSD menu instead of ADB.
  2. **Arria V User Pushbutton (`user_pb[0..2]`)**: Arria V sends a button-toggle event to the companion (via `uart_tx` or SPI status flag) so the companion opens/closes the exact same OSD menu.
- **Initial OSD Menu Content**:
  - System status (Ethernet link/IP, NTP sync state, PRAM saved state, SD activity).
  - Quick controls (Monitor sense / resolution selection across restart, Soft/Hard Reset, optional debug toggles).

### 3.4 Feature 4 (P3, Optional): Hardware ADB Port
- Expose a genuine **open-drain 5 V Apple ADB** bus (mini-DIN-4) via a MOSFET level shifter (`BSS138`, 5 V ↔ 3.3 V on a spare Tang Nano 20K GPIO or 5 V ↔ 2.5 V on a spare Arria V P0033 pin into `rtl/mac/adb.v`) so real vintage Apple ADB keyboards/mice work alongside USB HID.

---

## 4. Before/After Disk Profiling Baseline (Recommended Before v1.5 Changes)
Before modifying the SD/companion stack, capture a quick v1 baseline on System 7.5.3 Finder:
- Cold boot time (power-on → Finder desktop ready).
- Mac OS disk benchmark (**Speedometer 4.02** / **SCSI Evaluator**) or timed Finder copy of a multi-MB folder on `HD0`.
- Re-run after adding `LBA 2048` PRAM flush and USB-Ethernet traffic to confirm zero regression in SCSI throughput or HID latency.

---

## 5. Coordination Order Between `macqd700-soc` and `macqd700-companion` v1.5
1. **Arria V Host (`macqd700-soc`, Milestone 11 Options B + C)**:
   - Strip sticky `SCSI_TRACE_ENABLE=1` in `synth/arria5/quartus.tcl` to reclaim ALM headroom.
   - Enable `ETH_ENABLE=1` (`u_q700_eth_sonic`) and verify in Verilator.
   - Restrict `rtl/mac/rtc.v` `seconds` reset to POR-only and add the lightweight 256B XPRAM + 32-bit `seconds` + `pram_dirty` sideband interface.
   - Lock down a single shared `docs/companion_v1_5_protocol.md` (exact SPI framing for Ethernet + PRAM/RTC + OSD).
2. **Companion (`macqd700-companion` v1.5, Tang Nano 20K)**:
   - Implement USB-Ethernet + NTP + `LBA 2048` PRAM persistence + `JP2` SPI bridge against the locked protocol doc.
   - Bring up OSD menu rendering (`F12` + Arria `user_pb` toggle) once Arria V `osd_overlay.v` is wired into `video_top_arria5.v`.
