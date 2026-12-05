# Requirements: `macqd700-soc-companion` Gateware Fixes (Tang Nano 20K)

**Target Repo / Branch**: Private `NanoMac` fork, branch `feature/macqd700-soc-companion`  
**Target Hardware**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, PCB v3923)  
**Host System**: Altera Arria V GX Starter Kit (`macqd700-soc`, branch `feature/arria5-port`)  
**Date**: 2026-11-26 *(Updated 2026-11-29 with `8256x19` multi-block corruption, `CMD12` R1 data-leakage, and `CMD18(32) -> CMD12 -> 60 ns -> CMD18(2)` back-to-back race evidence)*

---

## 1. Executive Summary

Hardware bring-up on the Arria V GX Starter Kit identified **three critical/high-priority fixes** for the Tang Nano 20K SD SPI emulator (`sd_spi_emulator.sv` + `sd_card.v` / `sd_rw.v`):

1. **[P0 — Blocker] Fix `CMD18` Multi-Block Read `sector_dpram` Race & `CMD12` Abort/Flush**:
   - **Intra-`CMD18` race**: During multi-block `CMD18` reads, `sd_spi_emulator.sv` emits `0xFE` and streams `sector_dpram` before `sd_rw.v` finishes writing Sector $N$ — causing both ~1/2048 stale-sector duplicates during 1 MiB ROM preload (`boot_fsm.v`) and **5/5 non-deterministic CRC32 corruptions** on dense 19-sector SCSI reads (`8256 cnt=19`, Apple SCSI driver `.ASYC00`), even when all 19 individual sectors (`cnt=1`) match 100%.
   - **`CMD12` data leakage & back-to-back `CMD12 -> 60 ns -> CMD18` race**:
     - On 7/19 single-block `CMD18(cnt=1)+CMD12` reads, `CMD12` returned non-zero `R1` values (`0x24, 0x30, 0x2D, 0x13, 0x42, 0x4A, 0x5A`) — data bytes leaking onto MISO during `CMD12` R1 polling instead of the SD-spec stuff byte + `R1 = 0x00`.
     - When `macqd700-soc`'s `vhdd_readahead` issues `CMD18(8288, cnt=2)` only **~60–100 ns** (`CS_N` high) after `CMD18(8194, cnt=32) + CMD12` (whose final sector `8225` is all `0x00`), bytes `0x00..0xA8` (169 bytes) of Sector `8288` return **`0x00`** (stale `sector_dpram` from Sector `8225`) followed **unshifted and bit-exact** by bytes `0xA9..0x1FF`! The exact same sequence passes **4/4** when JTAG polling inserts multi-ms `CS_N=1` gaps between `CMD12` and `CMD18`.
2. **[P1 — High] Genuine CRC16-CCITT on `CMD17`/`CMD18` Read Blocks + `CMD59` Support**:
   - Replace dummy `0x00, 0x00` trailing CRC bytes with real CRC16-CCITT (`0x1021`) and respond `R1 = 0x00` to `CMD59` (`CRC_ON_OFF`).
   - `macqd700-soc`'s `boot_fsm.v` **already sends `CMD59` during init** and automatically propagates `sd_crc_enabled = 1` to both ROM preload and runtime `u_sd_ctrl_scsi` with **zero Arria V rebuild** — turning any future SPI/buffer glitch into an immediate detected retry instead of silent Mac OS corruption.
3. **[P1 — High] Port SD Card Hot-Swap Self-Reset on SPI Read**:
   - Removing and reinserting the MicroSD card currently wedges the companion until the physical reset button is pressed. Port the upstream `FPGA-Companion` self-reset / auto-reinit mechanism so hot-swapping the MicroSD card recovers automatically on the next SPI read.

---

## 2. Requirement 1 (P0): Fix `CMD18` `sector_dpram` Race & Clean `CMD12` Abort/Flush

### 2.1 Hardware Evidence (Proven on Arria V Silicon)

#### A. 1 MiB ROM Preload (`boot_fsm.v`, single `CMD18` LBA 0, 2048 blocks)
- **Boot A**: Sector 27 (`0x003600`) received a **bit-exact 512-byte duplicate of Sector 26 (`0x003400`)** in both High ROM and Low RAM mirror (`HI == LO`), while Sectors 0, 25–26, 28–32, 64, 128, 256, 512, 1024, 2047 were 100% exact.
- **Boot B (Run 1)**: 81/81 checked sectors (0..63 + sampled up to 2047) were 100% exact.
- **Boot C (Run 2)**: Full 2048-sector scan found **2047/2048 exact** and **1 mismatch at Sector 1232 (`0x09A000`)**, which received a **bit-exact duplicate of Sector 1231** (`HI == LO`), while Sectors 1233..2047 remained exact and aligned.

#### B. Dense Multi-Block `CMD18` (`8256 cnt=19`) vs Individual `cnt=1` Reads (2026-11-29)
Tested directly against the Tang Nano 20K using standalone `arria5_sd_provision.sof` (both `READ_PIPELINE=0` and `READ_PIPELINE=1`, `CTRL_GO_VERIFY` hardware CRC32, 12.5 MHz SPI):
- **Individual sectors `8256..8274` (`cnt=1`)**: **19/19 MATCHED `files/HD0.hda` (100%)** — proving the physical MicroSD image is bit-for-bit intact.
- **`CMD12` R1 byte leakage on `cnt=1`**: On **7 of 19** single-sector `CMD18(cnt=1)+CMD12` runs (`8257, 8265, 8267, 8268, 8270, 8271, 8273`), `CMD12` returned non-zero `R1` values (`0x24, 0x30, 0x2D, 0x13, 0x42, 0x4A, 0x5A`, `err_cause=1`) even though the 512-byte sector CRC32 matched — showing data bytes leaking onto MISO during `CMD12` R1 polling.
- **Multi-block `CMD18` `8256 cnt=19`**: Failed **5/5 consecutive runs with 5 DIFFERENT non-deterministic CRCs** (`0xE1463EA8`, `0x8FA89F19`, `0xEACB1245`, `0x5F286293` on `READ_PIPELINE=0`; `0xE46282C8` on `READ_PIPELINE=1`; expected `0x22EE85E8`), all reporting `R1 = 0x00` and no error (`boot_sd_crc_enabled = 0`).

#### C. Back-to-Back `CMD18(32) -> CMD12 -> ~60 ns CS_N High -> CMD18(2)` Deterministic Zero Prefix (2026-11-29)
- On live `macqd700-soc` (`0x258B79AD`), `u_vhdd_readahead` launches a 32-block prefetch `CMD18(8194, cnt=32)` whose tail sectors (`8197..8225`) are 100% `0x00`, leaving `sector_dpram[0..511] == 0x00` on the Tang Nano 20K.
- Immediately after `CMD12` finishes, `u_vhdd_readahead` (`R_WAIT -> R_SERVE`) releases `CS_N` for only **~60–100 ns** (`3–5` `core_clk` cycles at 100 MHz) and launches `CMD18(8288, cnt=2)` (HFS Boot Blocks, `LBA 0x60`).
- Across multiple cold boots, bytes `0x00..0xA8` (169 bytes, including `'LK'` `0x4C4B`) of Sector `8288` return **`0x00`**, followed **unshifted and bit-exact** by bytes `0xA9..0x1FF` (`0x76 0x62 0x10 0x20 ... 0xDA`) and all 512 bytes of Sector `8289` (`0xDA`).
- When the exact same `8194x32 -> 8288x2` sequence is replayed via JTAG (`arria5_sd_provision_rp1.sof`, which inserts **tens of milliseconds** of `CS_N=1` idle time between `CMD12` and `CMD18`), `8288x2` matches `files/HD0.hda` **4/4 (`0x0483DE36`, `R1=0x00`)**.
- All host-side Verilator full-stack testbenches (`tb-vhdd-readahead` 1167/1167, `tb-scsi-sd-perf-core100` 25/25, `Vrepro_tx9` `diffs=0`, `tb-pb-scsi` 18/18) pass with zero diffs.

### 2.2 Root Cause
In `macqd700-soc-companion`, `sd_spi_emulator.sv` and `sd_card.v` / `sd_rw.v` share a single 512-byte dual-port BRAM (`sector_dpram`). Three related handshake hazards exist across the `sd_sck` (up to 25 MHz) $\leftrightarrow$ 27 MHz `clk` boundary:
1. **Stale `rd_done` / `sector_ready` level on `CMD18` auto-advance**: `sd_spi_emulator.sv` increments `lba`, asserts `sector_rd_req`, and checks `sector_rd_done`/`sector_ready` before `sd_card.v` sees the new request and deasserts `done` — causing `sd_spi_emulator.sv` to emit `0xFE` and stream `sector_dpram` **while `sd_rw.v` is still overwriting it** (producing either a full stale duplicate of Sector $N-1$ or a mid-sector tear with non-deterministic CRC as seen on `8256x19`).
2. **Unsafe CDC between `sd_sck` and Tang Nano 27 MHz `clk`**: Multi-bit or un-synchronized pulse/level crossings between the host SPI clock and the 27 MHz system clock.
3. **Unclean `CMD12` / `CS_N` abort leaving an in-flight prefetch or stale `sector_ready` active**:
   - When `CMD12` arrives while `sd_spi_emulator.sv` has already auto-advanced / started prefetching sector $N+1$:
     - Streaming bytes from sector $N+1$ leak onto MISO during `CMD12` R1 polling (causing the `0x24/0x30/0x2D/...` `R1` errors on `cnt=1`).
     - If a new `CMD18` arrives **60 ns** after `CMD12` (before the aborted `sd_rw.v` prefetch completes or clears `sector_ready`), the stale completion/ready flag lets `sd_spi_emulator.sv` stream `sector_dpram[0..0xA8]` (still `0x00` from Sector `8225`) while `sd_rw.v` is mid-fill on Sector `8288`, catching up at byte `0xA9`!

### 2.3 Exact Arria V Host Wire Protocol (`rtl/board/sd_ctrl.v` Reference)
*(Included so companion development on the Gowin machine has the exact host timing contract without needing `macqd700-soc` RTL open.)*
- **SPI Mode**: Mode 0 (`CPOL=0, CPHA=0`), MSB-first. SCK = 200 kHz during init, **12.5 MHz** fast, up to **25 MHz** HS.
- **`CMD18` block read**: Host sends 1 dummy `0xFF` byte (`S_CMD_PRE_S`) $\rightarrow$ 6-byte `CMD18` $\rightarrow$ polls up to 16 bytes for `R1 == 0x00` $\rightarrow$ polls byte-by-byte for `0xFE` (**`TOKEN_TIMEOUT` = 500,000 SPI bytes, ~10 s**) $\rightarrow$ clocks 512 data bytes + 2 CRC16 bytes. For block $N+1$, host immediately loops back to polling for `0xFE` (may pause SCK between bytes/blocks via `rd_ready` back-pressure — always legal in SPI).
- **`CMD12` stop sequence**: After the final block's 2 CRC16 bytes, host sends **1 dummy `0xFF` byte (`S_CMD_PRE_S`)** $\rightarrow$ 6-byte `CMD12` (`0x4C 0x00 0x00 0x00 0x00 0x61`) $\rightarrow$ **1 stuff byte** (explicitly discarded by host) $\rightarrow$ polls up to 16 bytes for `R1` (first byte with bit 7 == `0`; expects `0x00`) $\rightarrow$ waits for MISO != `0x00` (busy release) $\rightarrow$ raises `CS_N = 1`.
- **Minimum inter-command `CS_N` high time**: As short as **60 ns** (`3–5` 100 MHz cycles) between `CMD12` completion and the next `CMD18`'s `CS_N = 0` + dummy `0xFF` byte!
- **Wait-state tolerance**: Returning `0xFF` on MISO during `0xFE` token polling while `sd_rw.v` finishes an aborted prefetch and reads the newly requested LBA is **100% legal and strongly preferred** over ever streaming `sector_dpram` early.

### 2.4 Required Fix
1. **Strict Toggle-Synchronized Handshake Per Sector (Never Reuse Level `done`/`ready`)**:
   - Use a glitch-free **toggle-request (`rd_req_tog`) / toggle-acknowledge (`rd_ack_tog`)** handshake with 2-FF synchronizers in both clock domains between `sd_spi_emulator.sv` and `sd_card.v`.
   - **Invariant**: At most ONE sector read may ever be in flight (`rd_req_tog != rd_ack_tog`). The `sd_card.v` backend only sees a new request when `rd_req_tog_sync != rd_ack_tog`, latches the already-stable `lba`, writes all 512 bytes into `sector_dpram`, and **only after byte 511 is written** toggles `rd_ack_tog <= rd_req_tog_sync`.
   - On `CMD18` sector $N-1$ completion (after the 2 CRC16 bytes are sent):
     1. Increment `lba <= lba + 32'd1` **first** (stable before toggling).
     2. Toggle `rd_req_tog` **only if** the host has not sent `CMD12` and `rd_req_tog == rd_ack_tog_sync`. *(Even better: do **not** auto-prefetch sector $N+1$ until after the 1st dummy/poll byte following the 2 CRC bytes proves the host is NOT sending `CMD12`, OR if auto-prefetching, strictly wait for `rd_ack_tog_sync == rd_req_tog` before starting any new request!)*
     3. Drive MISO = `0xFF` unconditionally until `rd_ack_tog_sync == rd_req_tog`.
     4. Only **after** `rd_ack_tog_sync == rd_req_tog`, emit `0xFE` and stream `sector_dpram[0..511]` + 2 CRC16 bytes.
2. **Clean `CMD12` (`STOP_TRANSMISSION`) & `CS_N` Rising-Edge Handling**:
   - When `CMD12` (`0x4C`) is received during `CMD18`:
     1. Immediately exit the `CMD18` streaming state (never leak `sector_dpram` bytes onto MISO!).
     2. Transmit **1 stuff byte** (`0xFF` or don't-care), then **`R1 = 0x00`**, then `0xFF` idle.
     3. **Serialize any in-flight backend read**: If `sd_rw.v` was mid-read on a speculative sector $N+1$ when `CMD12` arrived (`rd_req_tog != rd_ack_tog_sync`), **do NOT drop or desync the toggle pair** and **do NOT let that old completion satisfy the next `CMD18`**! Instead, let `sd_rw.v` finish (or cleanly abort and toggle `rd_ack_tog` to catch up), and have the next `CMD18` wait (driving MISO = `0xFF`) until `rd_req_tog == rd_ack_tog_sync` **before** latching the new LBA and toggling `rd_req_tog` for the new sector!
   - On `CS_N` rising edge: reset the SPI bit/byte/command FSM cleanly so a subsequent `CS_N = 0` arriving **60 ns later** always starts in command-idle, while preserving toggle-handshake serialization with `sd_rw.v`.
3. **Same Clean Handshake for `CMD17`, `CMD24`, `CMD25`**:
   - Ensure `CMD17` (single-block read) and `CMD24`/`CMD25` (writes) use the exact same CDC-safe toggle handshake so runtime SCSI traffic cannot hit a symmetric race.

### 2.5 Verification Criteria
Add the following mandatory tests to `sim/sd_spi_emulator_tb.sv`:
1. **2048-Sector `CMD18` Stress Test**:
   - Issue `CMD18` for **>= 2048 sectors** where each sector $S$ has a unique, verifiable payload (e.g., `{S[15:0], byte_idx[15:0]}`).
   - Sweep randomized/variable backend `sd_rw` latencies (0-cycle, 1-cycle, and long multi-ms delays) and asynchronous `sd_sck` (12.5 MHz / 25 MHz) vs 27 MHz `clk` phase relationships.
   - Assert **0 duplicated or mismatched bytes** across all 2048 sectors, clean `CMD12` (`R1 == 0x00`), and valid CRC16-CCITT on every block.
2. **19-Sector Dense `CMD18` + 19× `CMD18(cnt=1) + CMD12` Test**:
   - Replicate `8256 cnt=19` (dense non-zero payloads) and 19 sequential `CMD18(cnt=1) + CMD12` reads.
   - Assert **0 byte mismatches** and **`R1 == 0x00` on 19/19 `CMD12` commands** (zero leaked data bytes).
3. **Back-to-Back `CMD18(32) -> CMD12 -> 60 ns CS_N High -> CMD18(2)` Stress Test**:
   - Fill sectors `0..31` with `0x00` (matching `8194..8225`), terminate with `CMD12` (including forcing `CMD12` to land mid-prefetch of sector 32!), deassert `CS_N` for **60 ns** (3 cycles @ 50 MHz / 2 cycles @ 27 MHz), and immediately issue `CMD18(2)` for non-zero sectors (`0x4C, 0x4B, ...`).
   - Sweep `sd_rw` latency across the `CMD12` boundary and assert **bytes `0x00..0x1FF` of both blocks in `CMD18(2)` are 100% exact** (zero `0x00` prefix).
4. **Arria V Silicon Acceptance Gate (after flashing Tang Nano 20K)**:
   - On `arria5_sd_provision.sof`: `8256 cnt=19` returns `0x22EE85E8` **3/3** (`R1=0x00`), `8256..8274` (`cnt=1`) match **19/19 with `R1=0x00`**, and `8194x32 -> 8288x2` matches **4/4 (`0x0483DE36`, `R1=0x00`)**.
   - On untouched `output_files/arria5_starter_kit.sof` (`0x258B79AD`): `boot_sd_crc_enabled == 1`, `boot_rom_loaded == 1`, `boot_error == 0`, and SCSI `LBA 0x60` (`8288`) returns intact `'LK'` (`0x4C 0x4B`).

---

## 3. Requirement 2 (P1 — High): Genuine CRC16-CCITT on Read Blocks + `CMD59`

### 3.1 Motivation
Currently, `sd_spi_emulator.sv` transmits dummy `0x00, 0x00` CRC16 bytes after each 512-byte read block, and `macqd700-soc`'s `boot_fsm.v` leaves `boot_sd_crc_enabled = 0`. Because CRC checking is off, transient SPI bit flips and `sector_dpram` races go silently undetected.

`macqd700-soc`'s `boot_fsm.v` **already issues `CMD59` (`CRC_ON_OFF`, arg `0x00000001`) during init** and automatically wires `sd_crc_enabled = 1` into BOTH ROM preload (`boot_fsm`) and runtime SCSI (`u_sd_ctrl_scsi`) if the card replies `R1 = 0x00` — enabling full end-to-end hardware CRC-16 verification with **zero Arria V rebuild**.

### 3.2 Specification (Must Match `macqd700-soc` `rtl/board/sd_ctrl.v`)
- **Polynomial**: CRC16-CCITT (`x^16 + x^12 + x^5 + 1`, hex `0x1021`), initial value `16'h0000`, non-reflected, MSB-first.
- **Computation**: Reset `crc16 <= 16'h0000` at the `0xFE` start token; update running CRC16 over all 512 data bytes as they are streamed from `sector_dpram` on MISO (for both `CMD17` and `CMD18`).
- **Transmission**: Transmit `crc16[15:8]` as CRC byte 0 and `crc16[7:0]` as CRC byte 1 immediately after byte 511.
- **`CMD59` (`0x7B`, `CRC_ON_OFF`)**: Respond with **`R1 = 0x00`** (note: `boot_fsm.v` sends `0x7B 0x00 0x00 0x00 0x01 0x83`; always transmitting valid CRC16 on read blocks regardless of `arg[0]` is spec-compliant and safe).
- **Note on `CMD9` (`SEND_CSD`)**: `boot_fsm.v` does not CRC16-check the 16-byte CSD block, only `CMD17`/`CMD18` 512-byte data blocks, though computing CRC16-CCITT on `CMD9` as well is clean practice.

---

## 4. Requirement 3 (P1 — High): SD Card Hot-Swap Self-Reset on SPI Read

### 4.1 Problem Statement
On the Tang Nano 20K, physically removing the MicroSD card (e.g., to update `420dbff3_patched_fixed.rom` or `HD0.hda` on a host PC) and reinserting it leaves the newly inserted card in its uninitialized power-on state, while `sd_card.v` / `sd_rw.v` still assumes the card is initialized. Subsequent SPI reads from the Arria V hang or fail until the user presses the physical reset button on the Tang Nano 20K.

### 4.2 Reference Behavior (Upstream `FPGA-Companion`)
Upstream `FPGA-Companion` implements a **"self-reset" on SPI read** (and/or card-reinit on timeout/error) so that removing and reinserting the MicroSD card recovers automatically without manual intervention.

### 4.3 Required Implementation
Port the upstream `FPGA-Companion` self-reset mechanism to `macqd700-soc-companion`, covering both recovery triggers:

1. **Backend Timeout / Error Auto-Reinit (`sd_card.v` / `sd_rw.v`)**:
   - When a physical MicroSD read (or write) request from `sd_spi_emulator.sv` fails to receive a valid card response or data token within a bounded timeout (e.g., ~100–250 ms) — or detects a card error/idle state — automatically assert an internal soft-reset to `sd_rw.v`.
   - Re-run the full physical MicroSD initialization sequence (power-up clocks, `CMD0`, `CMD8`, `ACMD41`, etc.) until the newly inserted card reaches `READY`.
   - Once `READY`, **automatically retry the pending sector read** (do not drop the request or return stale `sector_dpram` data!).
   - While re-initialization is in progress, `sd_spi_emulator.sv` continues returning `0xFF` (busy/wait) on MISO; the Arria V host's 10 s watchdog easily absorbs a ~200–500 ms physical card re-init.
2. **Host `CMD0` Clean Resync (`sd_spi_emulator.sv`)**:
   - Whenever the Arria V host sends `CMD0` (which happens on every `pgm_arria5.sh` reprogram or `boot_fsm` reset), immediately abort any in-flight `CMD18`/`CMD25` state in `sd_spi_emulator.sv` and return `R1 = 0x01`.
   - If the backend `sd_rw.v` is not currently initialized (or errored on the last transaction), kick physical SD re-initialization immediately so the card is ready by the time `ACMD41` completes.
   - *(Optional safeguard)*: Keep `R1 = 0x01` (still initializing) on `ACMD41` until the physical MicroSD card is actually `READY`, matching real SD card behavior (`boot_fsm.v` polls `ACMD41` up to `ACMD41_MAX = 1000` times).

### 4.4 Verification Criteria
- **Simulation**: In `sim/sd_spi_emulator_tb.sv`, simulate a card disconnect/reconnect (card stops responding mid-read, then responds to `CMD0`/`ACMD41` after reset) and verify `sd_rw.v` self-resets, re-initializes, and completes the pending sector read with exact data.
- **Bench Test**: With Tang Nano 20K powered via Arria V Header J2:
  1. Boot Arria V once (`boot_rom_loaded = 1`).
  2. Physically eject the MicroSD card from the Tang Nano 20K, wait 2 s, and reinsert it (do **not** press the Tang Nano reset button).
  3. Reprogram Arria V (`bash tools/pgm_arria5.sh`).
  4. Verify `boot_rom_loaded = 1`, `boot_error = 0`, `boot_sd_crc_enabled = 1`, and **2048/2048 ROM sectors bit-exact**.

---

## 5. Non-Regression Invariants (Must Preserve)

All existing interfaces documented in `docs/macqd700_companion_release_notes.md` and `docs/companion_interface_spec.md` must remain intact:
- **`CMD0` / `CMD8` / `CMD55`+`ACMD41` / `CMD58` (SDHC bit 30 set) / `CMD9` (4 GiB CSD v2.0)** init sequence.
- **Direct Hardware Raw LBA Access (Drive 0)**: `direct_enable = (drive == 3'd0) || (direct_start[drive] != 32'd0)`, LBA offset `0` (ROM at LBA 0..2047, SCSI HDD at LBA 8192+).
- **USB HID -> ADB UART Stream**: 115,200 baud 8N1 on Tang Nano Pin 29 -> Arria V Header J2 Pin 1 (`uart_rx`).
- **Physical Pinout (Header J2)**: SCK=Pin 27, MOSI=Pin 28, CS_N=Pin 26, MISO=Pin 25, UART_TX=Pin 29.
- **Diagnostic LEDs & WS2812 RGB**: Preserve LED 0–5 and WS2812 status indicators (optional: blink an error/re-init pattern on LED 2 during hot-swap self-reset).
