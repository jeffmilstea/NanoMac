# macqd700-soc-companion: Bitstream Release & Integration Notes

**Document Target**: `macqd700-soc` Host Agent (Altera Arria V GX Starter Kit)  
**Companion Target**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, PCB revision **v3923**)  
**Bitstream Build Timestamp**: `Sat Oct 3 14:46:35 2026`  
**Bitstream Artifacts**:
* SPI Flash: [`src/impl/pnr/companion.fs`](file:///Users/Jeff/workspace/NanoMac/src/impl/pnr/companion.fs) (7.26 MB)
* SRAM: [`src/impl/pnr/companion.bin`](file:///Users/Jeff/workspace/NanoMac/src/impl/pnr/companion.bin) (907 KB)

---

## 1. Executive Summary

The `macqd700-soc-companion` bitstream has been updated with two critical features required for cold boot and SCSI storage operation on the Arria V host:
1. **Full `CMD9` (`SEND_CSD`) Support**: The SD SPI emulator now responds to `CMD9` with valid CSD Version 2.0 (SDHC) registers reporting a **4 GiB** card geometry ($8,388,608$ sectors). The host's `ST_CSD_TOK_WAIT` state completes immediately with zero timeouts.
2. **Direct Hardware Raw LBA Access (Drive 0)**: The backend storage controller (`sd_card.v`) has been decoupled from the BL616 MCU's FAT32 filesystem mounting logic. Drive 0 is permanently enabled for direct raw LBA access with offset `0`. When the Arria V requests LBA 0 (ROM) or LBA 8192+ (SCSI disk), the Tang Nano reads the physical sectors directly from its onboard MicroSD slot into dual-port Block RAM in pure FPGA hardware.
3. **USB HID $\rightarrow$ ADB Packet Stream**: The companion continuously captures USB keyboard and mouse events via the onboard BL616 MCU, translates them to Apple Desktop Bus (ADB) scancodes, and streams 3-byte packets over UART (115200 8N1) into the Arria V's `adb_inject.v`.

---

## 2. Detailed Technical Changes

### A. `CMD9` (SEND_CSD) Implementation
* **Command Match**: Opcode `0x49` (`CMD9`), Argument `0x00000000`, CRC `0xAF`.
* **Response Sequence**:
  1. `R1` Status: `0x00` (Ready / No Error).
  2. Inter-Token Gap: 1 idle byte (`0xFF`).
  3. Start Block Token: `0xFE`.
  4. CSD Payload: 16 bytes (CSD Version 2.0 / SDHC).
  5. CRC16: 2 dummy bytes (`0x00, 0x00`).
  6. MISO returns to idle high (`0xFF`).
* **CSD Version 2.0 Register Payload**:
  | Byte Index | Field | Hex Value | Meaning |
  |:---:|:---|:---:|:---|
  | **0** | `CSD_STRUCTURE[1:0]` | `0x40` | CSD Version 2.0 (SDHC/SDXC) |
  | **1** | `TAAC` | `0x0E` | Data read access time (1.0 ms) |
  | **2** | `NSAC` | `0x00` | 0 clocks |
  | **3** | `TRAN_SPEED` | `0x32` | Max transfer speed (25 MHz) |
  | **4** | `CCC[11:4]` | `0x5B` | Command classes |
  | **5** | `CCC[3:0]`, `READ_BL_LEN` | `0x59` | Max read block length = 512 bytes (`9`) |
  | **6** | `READ_BL_PARTIAL` | `0x00` | Partial blocks disallowed |
  | **7** | `C_SIZE[21:16]` | `0x00` | Upper 6 bits of `C_SIZE` |
  | **8** | `C_SIZE[15:8]` | `0x1F` | Middle 8 bits of `C_SIZE` |
  | **9** | `C_SIZE[7:0]` | `0xFF` | Lower 8 bits of `C_SIZE` (`0x001FFF` = 8191) |
  | **10** | `ERASE_BLK_EN`, `SECTOR_SIZE` | `0x7F` | Sector erase size = 64 KiB |
  | **11** | `WP_GRP_SIZE` | `0x80` | Write protect group size |
  | **12** | `R2W_FACTOR`, `WRITE_BL_LEN`| `0x0A` | Write block length = 512 bytes |
  | **13** | `WRITE_BL_PARTIAL` | `0x40` | |
  | **14** | `FILE_FORMAT` | `0x00` | Hard disk-like partition table |
  | **15** | `CRC7[6:0]`, `ALWAYS_1` | `0x01` | Stop bit `1` |
* **Capacity Decoding by Host**:
  $$\text{Total Sectors} = (C\_SIZE + 1) \times 1024 = (8191 + 1) \times 1024 = \mathbf{8{,}388{,}608\text{ sectors}} = \mathbf{4\text{ GiB}}$$

---

### B. Direct Hardware Raw LBA SD Access
* **Problem Solved**: The backend `sd_card.v` module originally gated physical reads behind `direct_enable = (direct_start[drive] != 0)`. When unconfigured by the MCU, sector requests raised an MCU interrupt rather than reading from the card, causing infinite polling wait states on the host.
* **Resolution**:
  * `direct_enable` is now hardwired active for Drive 0:
    ```verilog
    wire direct_enable = (drive == 3'd0) || (direct_start[drive] != 32'd0);
    ```
  * `direct_start` registers initialize to `32'd0` on reset.
  * When `sd_spi_emulator.sv` asserts `sector_rd_req` for LBA $N$, `sd_card.v` and `sd_rw.v` read physical sector $N$ directly from the Tang Nano MicroSD slot and stream it into the dual-port sector buffer (`sector_dpram`).
* **MicroSD Card Layout Requirement (`dd`)**:
  The MicroSD card inserted into the Tang Nano **must be formatted with raw sectors** (no FAT32 filesystem):
  ```bash
  # 1. Quadra 700 Boot ROM (1 MiB) at LBA 0..2047:
  sudo dd if=420dbff3.rom of=/dev/rdiskN bs=512 count=2048 seek=0 conv=notrunc

  # 2. Virtual SCSI Hard Disk Image at LBA 8192+:
  sudo dd if=bootable-mac-disk.hda of=/dev/rdiskN bs=512 seek=8192 conv=notrunc
  ```

---

### C. USB HID $\rightarrow$ ADB Packet Stream Protocol
The companion streams ADB packets across **Tang Nano Pin 29 $\rightarrow 220\ \Omega \rightarrow$ P0033 Header J2 Pin 1** (`PIN_C2`, net `uart_rx` on Arria V) at **115,200 baud, 8N1** (all 3 bytes transmitted contiguously with $< 0.5\text{ ms}$ inter-byte gap):

1. **Keyboard Events** (3 bytes):
   * Byte 0: `0x01` (Keyboard Event Tag)
   * Byte 1: `[7:0]` Mac ADB keycode (`0x00`–`0x7F`, bit 7: `0` = Key Pressed / Make, `1` = Key Released / Break)
   * Byte 2: `0x00` (Padding / Terminator)
2. **Mouse Motion Events** (3 bytes — atomically carries current primary button state in bit 7):
   * Byte 0: `0x02` (Mouse Motion, left button UP / released) or `0x82` (Mouse Motion, left button DOWN / pressed)
   * Byte 1: Signed 8-bit relative X displacement ($\Delta X$: `+` right, `-` left)
   * Byte 2: Signed 8-bit relative Y displacement ($\Delta Y$: `+` down, `-` up)
   * *(Not emitted when $\Delta X = 0$ and $\Delta Y = 0$ to avoid redundant ADB SRQ traffic.)*
3. **Mouse Button-Only Events** (3 bytes — standalone transition when $\Delta X = 0$ and $\Delta Y = 0$):
   * Byte 0: `0x03` (Mouse Button Tag)
   * Byte 1: `[0:0]` Button state (`0x01` = Pressed / Down, `0x00` = Released / Up)
   * Byte 2: `0x00` (Padding)

---

## 3. Physical Wiring Reference (Single Harness on Header J2)

All connections on the Arria V side plug into **Header `J2`** (the first 40-pin 0.1" header on the top of the Terasic P0033 daughtercard, mated via bottom connector `J1` to Arria V `J13` / HSMC Port A):

| P0033 Header **J2** Pin | Signal Name | Arria V Ball | Direction (re: Arria) | Tang Nano 20K Pin | In-Line Protection |
|:---:|:---|:---:|:---:|:---:|:---|
| **Pin 11** | `+5.0V` (`VCC5`) | — | Power Out | **`5V`** | Direct connection (powers board & supplies USB VBUS) |
| **Pin 12 / 30**| `GND` | — | Ground | **`GND`** | Direct connection (common reference ground) |
| **Pin 3** | `sd_sck` | `PIN_C1` | Output (2.5V) | **Pin `27`** | Direct connection ($V_{IH} \ge 2.0\text{V}$) |
| **Pin 4** | `sd_mosi` | `PIN_B6` | Output (2.5V) | **Pin `28`** | Direct connection |
| **Pin 6** | `sd_cs_n` | `PIN_A6` | Output (2.5V) | **Pin `26`** | Direct connection |
| **Pin 5** | `sd_miso` | `PIN_B8` | Input (2.5V WPU) | **Pin `25`** | **$220\ \Omega$ series resistor** (protects Arria 2.5V bank) |
| **Pin 1** | `uart_rx` | `PIN_C2` | Input (2.5V WPU) | **Pin `29`** | **$220\ \Omega$ series resistor** (protects Arria 2.5V bank) |

*(Note: There is NO connection to Header J3 or JP2. All communication occurs over Header J2).*

---

## 4. Verification & Diagnostic Indicators

### A. Testbench Confirmation (`sim/sd_spi_emulator_tb.sv`)
* `CMD0` reset $\rightarrow$ `0x01`
* `CMD8` condition check $\rightarrow$ `0x01`, `0x00 0x00 0x01 0xAA` echo
* `CMD55` + `ACMD41` initialization $\rightarrow$ `0x00`
* `CMD58` OCR read $\rightarrow$ `0x00`, `0xC0 0xFF 0x80 0x00` (SDHC bit 30 set)
* `CMD9` CSD read $\rightarrow$ `0x00` R1, `0xFE` token, 16 CSD bytes ($4\text{ GiB}$ geometry), 2 CRC bytes (`0x00, 0x00`), MISO idle release (`0xFF`)
* `CMD18` bulk read (LBA 0 preload) $\rightarrow$ `0xFE` tokens, 512 bytes/sector, sequential auto-advance
* `CMD12` stop transmission $\rightarrow$ busy release
* `CMD24` single-block write $\rightarrow$ `0xFE` reception, `0x05` token, busy assertion and release

### B. Visual Diagnostic LEDs on Tang Nano 20K
* **LED 0**: Solid Amber (unreset and running).
* **LED 1**: Active when Arria V asserts `sd_cs_n` (active low).
* **LED 2**: Blinks during physical SD card sector reads.
* **LED 3**: Blinks during physical SD card sector writes.
* **LED 4**: 150 ms pulse on every keyboard stroke, release, or mouse movement.
* **LED 5**: Heartbeat blinking at ~1.6 Hz (confirms 27 MHz system clock is running).
* **WS2812 RGB LED**:
  * **Cyan (`0x001008`)**: Idle & bridge ready.
  * **Amber (`0x201800`)**: Keyboard event received.
  * **Violet/Blue (`0x001025`)**: Mouse event received.
