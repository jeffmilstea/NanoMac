# Requirements: `macqd700-soc-companion` USB Mouse HID UART Fix (Tang Nano 20K)

**Target Repo / Branch**: Private `NanoMac` fork, branch `feature/macqd700-soc-companion`  
**Target Hardware**: Gowin Tang Nano 20K (`GW2AR-LV18QN88C8/I7`, PCB v3923, onboard BL616 USB HID host MCU)  
**Host System**: Altera Arria V GX Starter Kit (`macqd700-soc`, branch `feature/arria5-port`, untouched bitstream `0x258B79AD`)  
**Date**: 2026-11-29  

---

## 1. Executive Summary

### Status of Previous SD SPI Fixes (`companion_fix_requirements.md`)
- **SD SPI P0/P1/P2 fixes PASSED 100% on Arria V silicon**:
  - `8256 cnt=19`: **3/3 PASS** (`0x22EE85E8`, `R1 = 0x00`).
  - `8256..8274` (`cnt=1`): **19/19 PASS** (`R1 = 0x00`, zero `CMD12` byte leakage).
  - `8192x2 -> 8256x19 -> 8194x32 -> 8288x2`: **4/4 PASS** (`R1 = 0x00`).
  - **Mac OS System 7.5.3 cold-booted cleanly to Finder** on untouched Arria V bitstream `0x258B79AD` (`CurApName = 'Finder'`, HFS volume `'OpenRetroSCSI 7.5.3'` mounted, >2.14B instructions retired, `DBL_FAULT = 0`).
- **Note on `boot_sd_crc_enabled = 0` (NOT a companion bug)**: Arria V's `rtl/soc/boot_fsm.v` (`ST_OCR_WAIT`, lines 1338–1344) currently jumps directly from `CMD58` to `CMD18` with `sd_crc_enabled <= 1'b0`, skipping `CMD59`. No companion change is needed for `CMD59`.

### New Blocker — USB Mouse HID Protocol Tag Swap (P0)
- **Observed on Live Mac OS System 7.5.3 Finder**:
  - **USB Keyboard**: Works completely (can open/close windows, type text in a text window).
  - **USB Mouse**: Moving the mouse does **not** move the pointer and instead behaves as if the **mouse button is held down** (intermittently pulling down menu-bar menus). Rapidly **clicking the left mouse button** creeps the mouse pointer **slightly to the right (+X)**.
- **Root Cause (100% Confirmed)**:
  - The Tang Nano 20K companion firmware has event tags **`0x02`** and **`0x03`** **swapped** relative to the Arria V SoC UART decoder (`rtl/board/companion_uart_hid.v`) and canonical spec (`docs/companion_interface_spec.md`):
    - Companion currently sends `0x02` = Mouse Button `[0x02, btn, 0x00]` and `0x03` = Mouse Motion `[0x03, dX, dY]`.
    - Arria V `companion_uart_hid.v` expects `0x02`/`0x82` = Mouse Motion `[0x02/0x82, dX, dY]` and `0x03` = Mouse Button `[0x03, btn, 0x00]`.
- **Zero Arria V Rebuild Required**: Fixing the companion firmware to emit the canonical `0x02`/`0x82` (motion) and `0x03` (button) tags resolves the issue immediately against untouched Arria V bitstream `0x258B79AD`.

---

## 2. Root-Cause Proof & Exact Symptom Mapping

| Event Tag | Current Companion Firmware (`macqd700_companion_release_notes.md`) | Arria V RTL (`rtl/board/companion_uart_hid.v`) | Resulting Behavior in Mac OS 7.5.3 |
|:---:|:---|:---|:---|
| `0x01` | Keyboard `[0x01, adb_kc, 0x00]` | Keyboard `[0x01, adb_kc, 0x00]` | **Match** — keyboard works normally |
| **`0x02`** | **Mouse Button** `[0x02, btn (0/1), 0x00]` | **Mouse Motion (Btn UP)** `[0x02, dX, dY]` | Left-click `[0x02, 0x01, 0x00]` injects `dX = +1, dY = 0, btn = 0` → **cursor creeps right on each click** |
| **`0x03`** | **Mouse Motion** `[0x03, dX, dY]` | **Mouse Button** `[0x03, btn[0], 0x00]` | Motion `[0x03, dX, dY]` injects `btn = dX[0]` and discards `dX`/`dY` → **button latches down on odd `dX`, intermittently activating menus, zero cursor motion** |

---

## 3. Exact Arria V Host Wire Contract (`rtl/board/companion_uart_hid.v` & `rtl/mac/adb_mouse.v`)

*(Self-contained reference so companion development on the Gowin/BL616 machine has the exact host RTL behavior without needing `macqd700-soc` open.)*

### 3.1 Physical & UART Framing
- **Signal Path**: Tang Nano 20K Pin 29 → $220\ \Omega$ series resistor → Terasic P0033 Header `J2` Pin 1 (`PIN_C2`, `uart_rx`, 2.5 V LVCMOS bank).
- **UART Parameters**: **115,200 baud, 8-N-1** (1 start bit, 8 data bits LSB-first, no parity, 1 stop bit; ~86.8 µs/byte, ~260.4 µs per 3-byte packet).
- **Packet Length**: Fixed **3 bytes**: `[EVENT_TYPE, DATA0, DATA1]`.
- **Inter-Byte Framing Timeout**: **1.0 ms** (`CLK_HZ / 1000` cycles on `pb_clk`). If >1.0 ms of line idle occurs between Byte 0 and Byte 1 (or Byte 1 and Byte 2), the Arria V FSM resets back to `ST_WAIT_TYPE` and drops the partial packet.
  - **Requirement**: Transmit all 3 bytes of a packet back-to-back with `< 0.5 ms` inter-byte gap.
- **Unknown Header Bytes**: Any Byte 0 other than `0x01`, `0x02`, `0x82`, or `0x03` is silently discarded in `ST_WAIT_TYPE`.

### 3.2 Exact Packet Formats Expected by `companion_uart_hid.v`

#### 1. Keyboard Event — `EVENT_TYPE = 0x01` (Working — Do Not Change)
- **Bytes**: `[0x01, DATA0, 0x00]`
- `DATA0`: 8-bit Mac ADB keycode (`DATA0[6:0]` = 7-bit scancode, `DATA0[7]` = `0` for key press / make, `1` for key release / break).
- `DATA1`: `0x00` (padding; ignored by RTL, required to complete the 3-byte frame).

#### 2. Mouse Motion + Current Button State — `EVENT_TYPE = 0x02` or `0x82`
- **Bytes**: `[TYPE, dX, dY]`
  - **`TYPE = 0x02`**: Mouse motion while primary (left) button is **RELEASED (UP)**.
  - **`TYPE = 0x82`**: Mouse motion while primary (left) button is **PRESSED (DOWN)**.
  - **`DATA0` (`dX`)**: Signed 8-bit two's complement relative X delta (`-128` to `+127`).
    - Positive `+dX` = **right**; negative `-dX` = **left**.
  - **`DATA1` (`dY`)**: Signed 8-bit two's complement relative Y delta (`-128` to `+127`).
    - Positive `+dY` = **down**; negative `-dY` = **up** *(standard USB HID & Mac ADB Y-down convention)*.
- **CRITICAL RTL BEHAVIOR (`companion_uart_hid.v` lines 206–217)**:
  ```verilog
  ST_WAIT_MOUSE_DY: begin
      inj_btn_valid <= 1'b1;
      inj_btn_state <= saved_mouse_btn; // 0 for 0x02, 1 for 0x82!
      if (saved_data0 != 8'h00) begin
          inj_dx_valid <= 1'b1;
          inj_dx       <= $signed(saved_data0);
      end
      if (byte_data != 8'h00) begin
          inj_dy_valid <= 1'b1;
          inj_dy       <= $signed(byte_data);
      end
      state <= ST_WAIT_TYPE;
  end
  ```
  - **Because every `0x02` packet unconditionally drives `inj_btn_state <= 0` and every `0x82` packet unconditionally drives `inj_btn_state <= 1`**, the companion **MUST** set bit 7 (`0x82`) on motion packets whenever the primary mouse button is currently held down!
  - If the companion were to send `0x02` during a drag, `companion_uart_hid.v` would immediately release the mouse button on the first pixel of movement, breaking click-and-drag (dragging windows, selecting text, holding down menus).

#### 3. Mouse Button-Only Event — `EVENT_TYPE = 0x03`
- **Bytes**: `[0x03, DATA0, 0x00]`
- `DATA0`: `0x01` = primary button **PRESSED (DOWN)**; `0x00` = primary button **RELEASED (UP)** (RTL reads `DATA0[0]`).
- `DATA1`: `0x00` (padding; required to complete the 3-byte frame).
- **Use case**: Standalone click/release when `dX == 0 && dY == 0` (or emitted on any button state transition).

### 3.3 Downstream `adb_mouse.v` Accumulation & Saturation Details
- `adb_mouse.v` accumulates incoming `inj_dx` and `inj_dy` into signed saturating accumulators clamped to **[-64, +63]** (`sat_add` / `sat7`) until Mac OS polls ADB Register 0 (`OP_TALK_R0`), which returns:
  - `byte0 = {~button_pressed, sat7(acc_dy)}` (bit 7 = `0` when pressed, `1` when released)
  - `byte1 = {1'b1, sat7(acc_dx)}`
- `adb_mouse.v` asserts `dev_srq` whenever `event_pending == 1` (set on any `inj_btn_valid`, `inj_dx_valid`, or `inj_dy_valid`).
- **Implication for Companion**:
  - Do **not** spam `[0x02, 0x00, 0x00]` idle packets when the mouse is stationary and button state has not changed (every `0x02` sets `inj_btn_valid = 1`, which raises `dev_srq` unnecessarily). Only transmit when `dX != 0`, `dY != 0`, or `btn_state != prev_btn_state`.
  - If the USB mouse reports deltas wider than signed 8-bit (e.g., 12-bit or 16-bit HID reports), clamp `dX` and `dY` to `[-127, +127]` (or `[-63, +63]`) before casting to `int8_t` so fast flicks never wrap around in sign.

---

## 4. Required Changes in `macqd700-soc-companion`

1. **[P0 — Required] Fix UART Mouse Packet Tags & Button Bit-7 Encoding**:
   - Locate the UART HID packet transmitter in the companion firmware (BL616 MCU C code or FPGA UART bridge — wherever `0x01`, `0x02`, `0x03` are emitted).
   - Change the event tag constants to match `docs/companion_interface_spec.md` / `companion_uart_hid.v`:
     ```c
     #define HID_EV_KEY            0x01
     #define HID_EV_MOUSE_MOVE_UP  0x02
     #define HID_EV_MOUSE_MOVE_DN  0x82
     #define HID_EV_MOUSE_BTN      0x03
     ```
   - On each USB HID mouse report `(btn_left, dx, dy)` compared to `prev_btn_left`:
     - Clamp `dx` and `dy` to signed 8-bit `[-127, +127]` (no 8-bit wrap).
     - **Case A — Motion present (`dx != 0 || dy != 0`)**:
       Emit 3 bytes: `[btn_left ? 0x82 : 0x02, (uint8_t)(int8_t)dx, (uint8_t)(int8_t)dy]`.
       *(This atomically delivers both motion and the current button state — including simultaneous press+move or drag!)*
     - **Case B — Button transition only (`btn_left != prev_btn_left` and `dx == 0 && dy == 0`)**:
       Emit 3 bytes: `[0x03, btn_left ? 0x01 : 0x00, 0x00]`.
     - **Case C — No change (`btn_left == prev_btn_left && dx == 0 && dy == 0`)**:
       Emit nothing (avoid redundant ADB SRQ traffic).
     - Update `prev_btn_left = btn_left`.
   - Ensure all 3 bytes of each packet are queued/transmitted contiguously at 115,200 8-N-1 (`< 0.5 ms` inter-byte spacing).

2. **[P1 — Sanity Check] Verify USB HID Mouse Report Parsing**:
   - Confirm the USB HID host puts the mouse into **Boot Protocol** (`SET_PROTOCOL(0)`) or properly parses the HID Report Descriptor (stripping any 1-byte Report ID prefix if present on non-boot mice, and extracting signed `dX`/`dY` with Y-down positive).
   - Map primary button = USB HID button bit 0 (left button).

3. **[P2 — Hygiene] Update Companion Release Notes**:
   - Update `macqd700_companion_release_notes.md` Section 2.C so it documents `0x02`/`0x82` = Mouse Motion and `0x03` = Mouse Button (matching `docs/companion_interface_spec.md` and `companion_uart_hid.v`).

---

## 5. Verification & Acceptance Criteria

### 5.1 Bench UART Capture (On Companion Dev Machine, 115,200 8-N-1)
Verify the raw hex bytes emitted on Tang Nano Pin 29 (`uart_tx`) before flashing/connecting to Arria V:

| Physical USB Mouse Action | Expected 3-Byte UART Packet(s) |
|---|---|
| Move right (+5 px), button UP | `02 05 00` |
| Move left (-5 px), button UP | `02 FB 00` |
| Move down (+4 px), button UP | `02 00 04` |
| Move up (-4 px), button UP | `02 00 FC` |
| Left button press (stationary) | `03 01 00` |
| Left button release (stationary) | `03 00 00` |
| Drag (+5 X, -3 Y) with left button held | `82 05 FD` |
| Mouse stationary (no input) | *(no bytes transmitted)* |
| Press / Release `'A'` key (regression check) | `01 00 00` / `01 80 00` |

### 5.2 Live Arria V Acceptance Gate (Untouched `0x258B79AD`, Zero Arria V Rebuild)
Boot Mac OS System 7.5.3 Finder on `0x258B79AD` and confirm:
1. Smooth cursor movement in all 4 directions (`+X` right, `-X` left, `+Y` down, `-Y` up) with zero spurious clicks.
2. Single-click selects desktop icons; double-click opens `OpenRetroSCSI 7.5.3` volume window.
3. Click-and-hold on the menu bar keeps the menu open while moving down to select an item, and releases cleanly on button-up.
4. Click-and-drag moves a Finder window title bar smoothly without dropping the drag mid-move.
5. USB keyboard continues to work without regression.
