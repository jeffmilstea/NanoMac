# `macqd700-soc-companion` Development Handoff & Tracking Log

**Branch**: `feature/macqd700-soc-companion` (`https://github.com/jeffmilstea/NanoMac`)  
**Companion Hardware**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, PCB v3923, onboard BL616 USB Host MCU)  
**Host System**: Altera Arria V GX Starter Kit (`macqd700-soc`, branch `feature/arria5-port`, Milestone 11A standalone CFI-flash baseline `0x27937722`)  
**Last Updated**: 2026-12-04

---

## 1. Current Milestone Status

### v1.0 — SD SPI Storage + USB HID Keyboard/Mouse (COMPLETE & VERIFIED ON SILICON)
- **Raw-LBA SD SPI Emulator (`src/companion/sd_spi_emulator.sv`, `src/misc/sd_card.v`, `src/misc/sd_rw.v`, `src/tang/nano20k/companion_top.sv`)**:
  - Supports `CMD0`, `CMD8`, `CMD9` (4 GiB SDHC CSDv2), `CMD12` (clean stop + stuff byte, zero byte leakage), `CMD17`, `CMD18` (multi-block prefetch + 60 ns `CS_N` turnaround), `CMD24`, `CMD55`/`ACMD41`, `CMD58`, `CMD59` + CRC16-CCITT.
  - Physical MicroSD hot-swap self-reset (`sd_rw.v` timeout auto-reinit + `CMD0` soft-reinit).
  - Verified in Verilator ([sd_spi_emulator_tb.sv](file:///Users/Jeff/workspace/NanoMac/sim/sd_spi_emulator_tb.sv), [sd_hotswap_tb.sv](file:///Users/Jeff/workspace/NanoMac/sim/sd_hotswap_tb.sv)) and on Arria V silicon (cold-boots System 7.5.3 to Finder from CFI Flash + SD LBA 0 ROM + LBA 8192+ SCSI HDD).
- **USB HID -> ADB UART (`src/companion/hid.v`, `src/companion/hid_uart_tx.sv`, `src/companion/usb_to_adb_keymap.sv`)**:
  - 115,200 8-N-1, 3-byte contiguous packets (`0.00 us` inter-byte gap):
    - `0x01`: Keyboard `[0x01, {break, adb_code}, 0x00]`
    - `0x02`/`0x82`: Mouse motion `[btn ? 0x82 : 0x02, dx, dy]` (atomic button+motion, tracks drag state)
    - `0x03`: Standalone mouse button `[0x03, btn, 0x00]` when `dx == 0 && dy == 0`
  - Verified in Verilator ([hid_uart_tb.sv](file:///Users/Jeff/workspace/NanoMac/sim/hid_uart_tb.sv)) and on live System 7.5.3 Finder (cursor, click, menu hold, window drag, keyboard).
- **v1.0 Bitstream**: `src/impl/pnr/companion.fs` (Logic 13%, Regs 10%, BSRAM 3/46, `0.000 ns` TNS).

---

## 2. Next Milestone: `macqd700-companion` v1.5 (Tang Nano 20K)

**Spec Documents**:
- Requirements: [companion_v1_5_requirements.md](file:///Users/Jeff/workspace/NanoMac/companion_v1_5_requirements.md)
- Wire Protocol Contract (Lockstep w/ Arria V): [companion_v1_5_protocol.md](file:///Users/Jeff/workspace/NanoMac/companion_v1_5_protocol.md)

**Architectural Invariants (DO NOT BREAK)**:
1. Keep existing `J2` harness (`sd_sck/mosi/miso/cs_n` on Pins `27/28/25/26`, `host_uart_tx` on Pin `29`) 100% backward-compatible.
2. **Electrical Safety**: Arria V P0033 (`J2`/`JP2`) is **2.5 V LVCMOS**; Tang Nano 20K is **3.3 V LVCMOS**. Every Companion -> Arria V line requires a 3.3 V <-> 2.5 V level shifter (`SN74AXC4T774`/`TXU0204`, required for 4–6 MHz `JP2` SPI) or >=220R series resistor (UART only).
3. Future **v2** (standalone Ai-Thinker BL616 board, no Tang Nano 20K) is deferred; **v1.5** stays on the proven Tang Nano 20K rig.

### v1.5 Feature Roadmap & Checklist
- [ ] **Phase 0 — Pinout & Physical Link**: Assign Tang Nano 20K GPIO pins in `src/tang/nano20k/companion.cst` for `J2 Pin 2` (`host_uart_rx` from Arria `uart_tx`) and `JP2` Companion SPI (`comp_sck`, `comp_mosi`, `comp_miso`, `comp_ss2`, `comp_ss3`, `comp_ss4`, `comp_ready`, `comp_rst_n`).
- [ ] **Phase 1 (P1) — Persistent PRAM (`LBA 2048`) & RTC Sideband (`comp_ss4`) + Event UART RX (`J2 Pin 2`)**:
  - Implement `host_uart_rx` decoder (`0x10` `user_pb`, `0x11` `pram_dirty`, `0x12` heartbeat) and `JP2` SPI Mode 0 master (`4–6 MHz`).
  - Arbitrate MicroSD backend (`sd_card.v`) between host `sd_spi_emulator` and companion `LBA 2048` PRAM record (512 B, `"PRAM"` magic, v1, 256 B XPRAM, `last_mac_epoch_sec`, IEEE CRC-32).
  - Cold-boot load (`PRAM_WRITE` + `RTC_SET_SEC`), debounced 1–2 s dirty flush (`PRAM_READ` + `RTC_GET_SEC` -> `LBA 2048` -> `PRAM_DIRTY_CLR`), and `PRAM_ZAP` / `SYS_CTRL`.
- [ ] **Phase 2 (P0) — USB-to-Ethernet L2 Frame Bridge (`comp_ss3`) + NTP Sync**:
  - Bring up USB-Ethernet (CDC-ECM / RNDIS / ASIX) + lwIP DHCP/NTP on BL616 alongside USB HID keyboard/mouse.
  - Bridge 14..1514 B payload-only L2 frames (no 4 B FCS) over Gowin BRAM FIFOs + `comp_ss3` (`ETH_STATUS`, `ETH_TX_POP`, `ETH_RX_PUSH`, `ETH_SET_MAC`) gated by `comp_ready`.
  - Push NTP `mac_sec = unix_sec + 2082844800 + tz_offset_sec` via `comp_ss4` `RTC_SET_SEC`.
- [ ] **Phase 3 (P2) — MacNano-Style OSD Overlay (`comp_ss2`)**:
  - Intercept USB `F12` (suppress ADB) and Arria `uart_tx` `[0x10, state, 0x01]` (S5 `user_pb[0]`) to toggle `256x128` 1bpp OSD via `OSD_CTRL`, `OSD_ROW_WRITE`, `OSD_CLEAR`.
  - While OSD active, route `Up`/`Down`/`Left`/`Right`/`Enter`/`Esc` to local menu (status, NMI `SYS_CTRL 0x01`, Warm/Hard Reset `0x02`/`0x03`, PRAM Zap `0x07`).
- [ ] **Phase 4 (P3, Optional) — Hardware ADB Port**:
  - Open-drain 5 V Apple ADB (mini-DIN-4 via BSS138 MOSFET shifter) alongside USB HID.

---

## 3. Build & Verification Quick Reference
- **HID Testbench**: `verilator --binary --timing -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-LATCH -Wno-CASEINCOMPLETE -Mdir /tmp/obj_hid_uart sim/hid_uart_tb.sv src/companion/hid.v src/companion/macplus_keymap.v src/companion/usb_to_adb_keymap.sv src/companion/hid_uart_tx.sv && /tmp/obj_hid_uart/Vhid_uart_tb`
- **SD SPI Testbench**: `verilator --binary --timing -Wno-MULTIDRIVEN -Wno-ZERODLY -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-LATCH -Wno-CASEINCOMPLETE -Mdir /tmp/obj_sd_spi sim/sd_spi_emulator_tb.sv src/companion/sd_spi_emulator.sv src/companion/companion_sector_ram.sv && /tmp/obj_sd_spi/Vsd_spi_emulator_tb`
- **SD Hot-Swap Testbench**: `verilator --binary --timing -Wno-MULTIDRIVEN -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-LATCH -Wno-CASEINCOMPLETE -Wno-BLKSEQ -Mdir /tmp/obj_sd_hotswap sim/sd_hotswap_tb.sv src/companion/sd_spi_emulator.sv src/companion/companion_sector_ram.sv src/misc/sd_card.v src/misc/sd_rw.v src/misc/sdcmd_ctrl.v && /tmp/obj_sd_hotswap/Vsd_hotswap_tb`
- **Synthesize & PnR**: `bash src/build.sh companion`
- **Flash SPI**: `bash scripts/flash_board.sh src/impl/pnr/companion.fs -f`
