Side Question: Can you provide clear instructions in a self-contained .MD I can give to the macqd700-soc-companion Agent to implement CMD9 on the Tang Nano 20K?

Here is a complete, self-contained specification and implementation guide formatted in Markdown that you can pass directly to the `macqd700-soc-companion` Agent:

***

# Feature Specification: Implement `CMD9` (SEND_CSD) in SD SPI Emulator

**Target**: `macqd700-soc-companion` (Gowin Tang Nano 20K SD SPI emulator)  
**Host**: Altera Arria V GX running `macqd700-soc` (`boot_fsm.v` & `sd_ctrl.v`)  
**Interface**: SPI Mode 0 (`CPOL=0, CPHA=0`, MSB first)  

---

## 1. Problem Statement & Motivation

During host cold-boot initialization, `macqd700-soc` (`rtl/soc/boot_fsm.v`) issues `CMD9` (`SEND_CSD`) following `CMD58` (`READ_OCR`) to dynamically detect the SD card's physical capacity and configure the SCSI virtual target's reported disk size (`scsi_disk_num_lbas`).

The current Tang Nano 20K companion SPI SD emulator handles `CMD0`, `CMD8`, `CMD55+ACMD41`, `CMD58`, `CMD18`, `CMD12`, and `CMD24`, but does not implement `CMD9`. When `CMD9` is received:
1. The companion either rejects the command or leaves the data bus silent.
2. The host's `ST_CSD_TOK_WAIT` state clocks up to `500,000` cycles of `0xFF` waiting for the `0xFE` start-of-data token before timing out.
3. This prolonged polling desynchronizes the companion's command parser right before the critical `CMD18` ROM bulk preload.

Implementing `CMD9` enables zero-delay capacity negotiation and seamless compliance with standard SD SPI bootloaders.

---

## 2. SPI Protocol Specification for `CMD9`

### 2.1 Request Frame (Host $\rightarrow$ Companion)
* **Command Byte**: `0x49` (0x40 | 9)
* **Argument**: `0x00000000` (4 bytes, all 0)
* **CRC7 + Stop**: `0xAF` (CRC7 of 0x49 0x00 0x00 0x00 0x00 is 0x57, shifted with bit 0 = 1 $\rightarrow$ `0xAF`)

### 2.2 Response Sequence (Companion $\rightarrow$ Host)
The companion must respond with a standard SD SPI data-block read transaction:
1. **R1 Status Byte**: `0x00` (Ready / No error).
2. **Inter-Token Gap**: 1 to 2 idle bytes (`0xFF`).
3. **Start Block Token**: `0xFE` (1 byte).
4. **CSD Register Payload**: `16 bytes` (CSD Version 2.0 / SDHC format, see below).
5. **CRC16**: `2 bytes` (dummy `0x00, 0x00` or valid CRC16-CCITT).

```
Host MOSI:  [ 0x49 ] [ 0x00 ] [ 0x00 ] [ 0x00 ] [ 0x00 ] [ 0xAF ] [ 0xFF ] [ 0xFF ] ...
Comp MISO:  [ 0xFF ] [ 0xFF ] [ 0xFF ] [ 0xFF ] [ 0xFF ] [ 0xFF ] [ 0x00 ] [ 0xFF ] [ 0xFE ] [ CSD Byte 0..15 ] [ CRC0 ] [ CRC1 ]
```

---

## 3. CSD Register Payload Definition (CSD Version 2.0 / SDHC)

The host `boot_fsm.v` decodes SDHC geometry using the 22-bit `C_SIZE` field across CSD bytes 7, 8, and 9:
$$\text{Total Sectors} = (C\_SIZE + 1) \times 1024$$

To report a clean **4 GiB** capacity (or match the default 512 MB – 32 GB range), use standard CSD Version 2.0 fields:

| Byte Index | Field / Bit Mapping | Recommended Value | Description |
|:---:|:---|:---:|:---|
| **0** | `CSD_STRUCTURE[1:0]`, `[5:0] reserved` | `0x40` | `2'b01` = CSD Version 2.0 (SDHC/SDXC) |
| **1** | `TAAC` | `0x0E` | Data read access time (1.0 ms) |
| **2** | `NSAC` | `0x00` | 0 clock cycles |
| **3** | `TRAN_SPEED` | `0x32` | Max transfer speed (25 MHz) |
| **4** | `CCC[11:4]` | `0x5B` | Card command classes |
| **5** | `CCC[3:0]`, `READ_BL_LEN[3:0]` | `0x59` | Max read block length = 512 bytes (`9`) |
| **6** | `READ_BL_PARTIAL`, flags | `0x00` | Partial blocks disallowed |
| **7** | `[7:6] reserved`, `C_SIZE[21:16]` | `0x00` | Upper 6 bits of `C_SIZE` |
| **8** | `C_SIZE[15:8]` | `0x1F` | Middle 8 bits of `C_SIZE` |
| **9** | `C_SIZE[7:0]` | `0xFF` | Lower 8 bits of `C_SIZE` (`0x001FFF` = 8191 $\rightarrow$ 4 GiB) |
| **10** | `ERASE_BLK_EN`, `SECTOR_SIZE[6:0]` | `0x7F` | Sector erase size = 64 KiB |
| **11** | `WP_GRP_SIZE[6:0]` | `0x80` | Write protect group size |
| **12** | `R2W_FACTOR[2:0]`, `WRITE_BL_LEN` | `0x0A` | Write block length = 512 bytes |
| **13** | `WRITE_BL_PARTIAL`, reserved | `0x40` | |
| **14** | `FILE_FORMAT`, flags | `0x00` | Hard disk-like partition table |
| **15** | `CRC7[6:0]`, `ALWAYS_1` | `0x01` | CRC7 + stop bit (`1`) |

*(Note: For 4 GiB, $C\_SIZE = 8191 = \text{0x001FFF}$, yielding $(8191 + 1) \times 1024 = 8,388,608\text{ sectors} = 4.29\text{ GB}$).*

---

## 4. Reference Verilog FSM Implementation Guide

In your SPI SD emulator command dispatcher (e.g. `sd_spi_emulator.v` or `sd_protocol_fsm.v`):

### 4.1 State Definitions
Add states for sending the CSD payload:
```verilog
localparam S_RESP_R1      = 4'd2;
localparam S_CSD_TOKEN    = 4'd6;
localparam S_CSD_DATA     = 4'd7;
localparam S_CSD_CRC      = 4'd8;
```

### 4.2 Command Decode Case
In the command decoding block when receiving opcode `CMD9` (`cmd_in == 6'd9` or `cmd_byte == 8'h49`):
```verilog
6'd9: begin // CMD9: SEND_CSD
    r1_resp <= 8'h00;       // Success / Ready
    csd_byte_idx <= 4'd0;
    next_state <= S_CSD_TOKEN;
end
```

### 4.3 Output Generation Logic
Stream the CSD block out over MISO:
```verilog
reg [7:0] csd_rom [0:15];
initial begin
    csd_rom[0]  = 8'h40;
    csd_rom[1]  = 8'h0E;
    csd_rom[2]  = 8'h00;
    csd_rom[3]  = 8'h32;
    csd_rom[4]  = 8'h5B;
    csd_rom[5]  = 8'h59;
    csd_rom[6]  = 8'h00;
    csd_rom[7]  = 8'h00;
    csd_rom[8]  = 8'h1F; // C_SIZE = 0x001FFF (4 GiB)
    csd_rom[9]  = 8'hFF;
    csd_rom[10] = 8'h7F;
    csd_rom[11] = 8'h80;
    csd_rom[12] = 8'h0A;
    csd_rom[13] = 8'h40;
    csd_rom[14] = 8'h00;
    csd_rom[15] = 8'h01;
end

always @(posedge clk or posedge rst) begin
    if (rst) begin
        // reset logic
    end else begin
        case (state)
            S_RESP_R1: begin
                tx_byte <= 8'h00; // R1
                state <= S_CSD_TOKEN;
            end
            S_CSD_TOKEN: begin
                tx_byte <= 8'hFE; // Start Block Token
                csd_byte_idx <= 4'd0;
                state <= S_CSD_DATA;
            end
            S_CSD_DATA: begin
                tx_byte <= csd_rom[csd_byte_idx];
                if (csd_byte_idx == 4'd15)
                    state <= S_CSD_CRC;
                else
                    csd_byte_idx <= csd_byte_idx + 4'd1;
            end
            S_CSD_CRC: begin
                tx_byte <= 8'h00; // 2 dummy CRC16 bytes
                if (crc_cnt == 1'b1)
                    state <= S_IDLE;
                else
                    crc_cnt <= crc_cnt + 1'b1;
            end
        endcase
    end
end
```

---

## 5. Verification Checklist

1. **Testbench update (`sim/sd_spi_emulator_tb.sv`)**:
   - Issue `CMD9` after `CMD58`.
   - Assert that R1 is `0x00`.
   - Assert that token `0xFE` appears within 1–8 clock bytes.
   - Verify that 16 consecutive CSD bytes match `csd_rom[0..15]`.
   - Verify 2 bytes of trailing CRC before MISO returns to idle (`0xFF`).
2. **Host Integration**:
   - Verify that `macqd700-soc` completes `ST_CSD_TOK_WAIT` immediately without waiting for `TOKEN_TIMEOUT`.
   - Verify `card_num_lbas` in `fpga_top_peripherals.vh` populates with `8,388,608` ($4\text{ GiB}$) sectors.