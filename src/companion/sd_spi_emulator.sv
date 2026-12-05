/*
    sd_spi_emulator.sv

    SPI Mode 0 SD Card Emulator for Tang Nano 20K.
    Interfaces with the Altera Arria V host over Header J2 (sd_sck, sd_mosi, sd_miso, sd_cs_n)
    and mediates sector storage through a dual-port RAM buffer connected to
    the Tang Nano's physical MicroSD controller.

    Protocol matches Arria V macqd700-soc specification:
      - SPI Mode 0 (CPOL=0, CPHA=0, MSB first)
      - Phase A: CMD0, CMD8, CMD55+ACMD41, CMD58, CMD6, CMD9, CMD59
      - Phase A Bulk Preload: CMD18 at LBA 0 (2048 blocks = 1 MiB boot ROM)
      - Phase B SCSI Storage: CMD17/18 reads, CMD24/25 writes, CMD12 stop
      - Genuine CRC16-CCITT (0x1021, init 0x0000) on CMD17/CMD18/CMD9 blocks
      - Strict toggle-request / toggle-acknowledge CDC handshake (never reset on CS_N)
*/

module sd_spi_emulator (
    // System clock & reset
    input  logic        clk_sys,
    input  logic        rst_n,

    // Host SPI Interface (Arria V side)
    input  logic        sd_sck,
    input  logic        sd_mosi,
    input  logic        sd_cs_n,
    output logic        sd_miso,

    // Backend Physical Card Status
    input  logic        card_ready,   // Physical SD card initialized & ready

    // Host CMD0 notification pulse (clk_sys domain) for hot-swap resync
    output logic        cmd0_pulse,

    // Backend Sector Read Interface (clk_sys domain)
    output logic        sector_rd_req,
    output logic [31:0] sector_rd_lba,
    input  logic        sector_rd_done,

    // Backend Sector Write Interface (clk_sys domain)
    output logic        sector_wr_req,
    output logic [31:0] sector_wr_lba,
    input  logic        sector_wr_done,

    // RAM Buffer Interface to Emulator (B-side, sd_sck domain)
    output logic [8:0]  ram_addr,
    output logic [7:0]  ram_din,
    output logic        ram_we,
    input  logic [7:0]  ram_dout
);

// =========================================================================
// CRC16-CCITT (x^16 + x^12 + x^5 + 1, poly 0x1021, init 0x0000, MSB-first)
// =========================================================================
function automatic logic [15:0] crc16_ccitt_byte(input logic [15:0] crc, input logic [7:0] d);
    logic [15:0] c;
    c = crc;
    for (int i = 7; i >= 0; i--) begin
        if (c[15] ^ d[i])
            c = {c[14:0], 1'b0} ^ 16'h1021;
        else
            c = {c[14:0], 1'b0};
    end
    return c;
endfunction

// =========================================================================
// Persistent CDC Toggle Handshake Signals (ONLY reset on rst_n, NEVER sd_cs_n)
// =========================================================================

// Read channel: sck -> sys request toggle, sys -> sck ack toggle
logic        sck_rd_req_tog;
logic [31:0] sck_rd_lba_hold;
logic [1:0]  sck_rd_ack_sync;

logic [1:0]  sys_rd_req_sync;
logic        sys_rd_ack_tog;
logic        sys_rd_active;

// Write channel: sck -> sys request toggle, sys -> sck ack toggle
logic        sck_wr_req_tog;
logic [31:0] sck_wr_lba_hold;
logic [1:0]  sck_wr_ack_sync;

logic [1:0]  sys_wr_req_sync;
logic        sys_wr_ack_tog;
logic        sys_wr_active;

// CMD0 resync channel: sck -> sys toggle
logic        sck_cmd0_tog;
logic [2:0]  sys_cmd0_sync;

// Physical card_ready synchronized to sd_sck domain (reset only on rst_n)
logic [1:0]  sck_card_ready_sync;
wire         sck_card_ready = sck_card_ready_sync[1];

// Persistent card idle flag (reset on rst_n or CMD0, cleared on ACMD41 when ready)
logic        is_card_idle;

// Busy flags in sd_sck domain:
// Invariant: at most ONE backend read or write can be in flight at any time.
wire sck_rd_busy = (sck_rd_req_tog != sck_rd_ack_sync[1]);
wire sck_wr_busy = (sck_wr_req_tog != sck_wr_ack_sync[1]);
wire sck_be_busy = sck_rd_busy || sck_wr_busy;

// =========================================================================
// clk_sys Domain: Synchronize Requests, Hold LBA, Return Toggle Ack
// =========================================================================
always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
        sys_rd_req_sync <= 2'b00;
        sys_rd_ack_tog  <= 1'b0;
        sys_rd_active   <= 1'b0;
        sector_rd_req   <= 1'b0;
        sector_rd_lba   <= 32'd0;

        sys_wr_req_sync <= 2'b00;
        sys_wr_ack_tog  <= 1'b0;
        sys_wr_active   <= 1'b0;
        sector_wr_req   <= 1'b0;
        sector_wr_lba   <= 32'd0;

        sys_cmd0_sync   <= 3'b000;
        cmd0_pulse      <= 1'b0;
    end else begin
        // 2-FF synchronizers for sck -> sys toggles
        sys_rd_req_sync <= {sys_rd_req_sync[0], sck_rd_req_tog};
        sys_wr_req_sync <= {sys_wr_req_sync[0], sck_wr_req_tog};
        sys_cmd0_sync   <= {sys_cmd0_sync[1:0], sck_cmd0_tog};

        // 1-cycle CMD0 notification pulse
        cmd0_pulse <= (sys_cmd0_sync[2] ^ sys_cmd0_sync[1]);

        // Read request state machine
        if (!sys_rd_active) begin
            if (sys_rd_req_sync[1] != sys_rd_ack_tog) begin
                // sck_rd_lba_hold was latched >= 1 sd_sck cycle before toggle
                sector_rd_lba <= sck_rd_lba_hold;
                sector_rd_req <= 1'b1;
                sys_rd_active <= 1'b1;
            end
        end else begin
            if (sector_rd_done) begin
                sector_rd_req  <= 1'b0;
                sys_rd_active  <= 1'b0;
                sys_rd_ack_tog <= sys_rd_req_sync[1];
            end
        end

        // Write request state machine
        if (!sys_wr_active) begin
            if (sys_wr_req_sync[1] != sys_wr_ack_tog) begin
                sector_wr_lba <= sck_wr_lba_hold;
                sector_wr_req <= 1'b1;
                sys_wr_active <= 1'b1;
            end
        end else begin
            if (sector_wr_done) begin
                sector_wr_req  <= 1'b0;
                sys_wr_active  <= 1'b0;
                sys_wr_ack_tog <= sys_wr_req_sync[1];
            end
        end
    end
end

// =========================================================================
// SPI Mode 0 State Machine Definitions
// =========================================================================
typedef enum logic [4:0] {
    ST_IDLE,
    ST_RECV_CMD,
    ST_CMD12_STUFF,
    ST_SEND_R1,
    ST_SEND_EXTRA,
    ST_CSD_GAP,
    ST_CSD_TOKEN,
    ST_CSD_DATA,
    ST_CSD_CRC1,
    ST_CSD_CRC2,
    ST_READ_POST_GAP,
    ST_READ_ISSUE,
    ST_READ_TRIGGER,
    ST_READ_WAIT_DATA,
    ST_READ_SEND_TOKEN,
    ST_READ_STREAM_DATA,
    ST_READ_SEND_CRC1,
    ST_READ_SEND_CRC2,
    ST_WRITE_WAIT_TOKEN,
    ST_WRITE_RECV_DATA,
    ST_WRITE_RECV_CRC1,
    ST_WRITE_RECV_CRC2,
    ST_WRITE_RESP_TOKEN,
    ST_WRITE_BUSY_WAIT
} spi_state_t;

spi_state_t state;

// CSD Version 2.0 (SDHC) ROM: 4 GiB capacity (C_SIZE = 8191 -> 8,388,608 sectors)
function automatic logic [7:0] get_csd_byte(input logic [3:0] idx);
    case (idx)
        4'd0:  get_csd_byte = 8'h40; // CSD_STRUCTURE = 01b (CSD v2.0 / SDHC)
        4'd1:  get_csd_byte = 8'h0E; // TAAC: 1.0 ms
        4'd2:  get_csd_byte = 8'h00; // NSAC: 0
        4'd3:  get_csd_byte = 8'h32; // TRAN_SPEED: 25 MHz
        4'd4:  get_csd_byte = 8'h5B; // CCC[11:4]
        4'd5:  get_csd_byte = 8'h59; // CCC[3:0], READ_BL_LEN = 9 (512 bytes)
        4'd6:  get_csd_byte = 8'h00; // READ_BL_PARTIAL = 0
        4'd7:  get_csd_byte = 8'h00; // C_SIZE[21:16]
        4'd8:  get_csd_byte = 8'h1F; // C_SIZE[15:8]
        4'd9:  get_csd_byte = 8'hFF; // C_SIZE[7:0] -> 0x001FFF (8191 -> 4 GiB)
        4'd10: get_csd_byte = 8'h7F; // ERASE_BLK_EN, SECTOR_SIZE = 64 KiB
        4'd11: get_csd_byte = 8'h80; // WP_GRP_SIZE
        4'd12: get_csd_byte = 8'h0A; // R2W_FACTOR, WRITE_BL_LEN = 9 (512 bytes)
        4'd13: get_csd_byte = 8'h40; // WRITE_BL_PARTIAL
        4'd14: get_csd_byte = 8'h00; // FILE_FORMAT
        4'd15: get_csd_byte = 8'h01; // CRC7[6:0], ALWAYS_1 = 1
    endcase
endfunction

logic [47:0] cmd_shift;
logic [5:0]  cmd_bit_cnt;
logic [5:0]  cmd_idx;
logic [31:0] cmd_arg;

logic [2:0]  bit_cnt;
logic [9:0]  byte_counter;
logic [3:0]  extra_len;
logic [3:0]  extra_idx;
logic [7:0]  extra_bytes [0:3];

logic [7:0]  tx_byte_next;
logic [7:0]  tx_shifter;
logic [7:0]  rx_shifter;

logic        app_cmd_flag;
logic        multi_block_read;
logic        multi_block_write;
logic        gap_byte_done;
logic [31:0] current_lba;
logic [15:0] crc16;
logic [8:0]  ram_wr_addr;

// RAM address mux: use registered write address when ram_we is asserted
assign ram_addr = ram_we ? ram_wr_addr : byte_counter[8:0];

// =========================================================================
// sd_sck Domain: Persistent CDC Registers (Reset ONLY on rst_n, NEVER sd_cs_n)
// =========================================================================
always_ff @(posedge sd_sck or negedge rst_n) begin
    if (!rst_n) begin
        sck_rd_req_tog      <= 1'b0;
        sck_rd_lba_hold     <= 32'd0;
        sck_rd_ack_sync     <= 2'b00;

        sck_wr_req_tog      <= 1'b0;
        sck_wr_lba_hold     <= 32'd0;
        sck_wr_ack_sync     <= 2'b00;

        sck_cmd0_tog        <= 1'b0;
        sck_card_ready_sync <= 2'b00;
        is_card_idle        <= 1'b1;
    end else begin
        // Synchronize backend ack toggles and card_ready into sd_sck domain
        sck_rd_ack_sync     <= {sck_rd_ack_sync[0], sys_rd_ack_tog};
        sck_wr_ack_sync     <= {sck_wr_ack_sync[0], sys_wr_ack_tog};
        sck_card_ready_sync <= {sck_card_ready_sync[0], card_ready};

        if (!sd_cs_n) begin
            // Stage 1 of read request: latch stable LBA when backend is idle
            if (state == ST_READ_ISSUE && !sck_be_busy && !(sd_mosi == 1'b0 && multi_block_read)) begin
                sck_rd_lba_hold <= current_lba;
            end

            // Stage 2 of read request: toggle request 1 sd_sck cycle after LBA latch
            if (state == ST_READ_TRIGGER && !(sd_mosi == 1'b0 && multi_block_read)) begin
                sck_rd_req_tog <= ~sck_rd_req_tog;
            end

            // Stage 1 of write request: latch stable LBA at end of CRC2
            if (state == ST_WRITE_RECV_CRC2 && bit_cnt == 3'd7) begin
                sck_wr_lba_hold <= current_lba;
            end

            // Stage 2 of write request: toggle request at end of data response token
            if (state == ST_WRITE_RESP_TOKEN && bit_cnt == 3'd7) begin
                sck_wr_req_tog <= ~sck_wr_req_tog;
            end

            // CMD0 / ACMD41 card idle state & CMD0 resync toggle
            if (state == ST_SEND_R1 && bit_cnt == 3'd7) begin
                if (cmd_idx == 6'd0) begin
                    is_card_idle <= 1'b1;
                    sck_cmd0_tog <= ~sck_cmd0_tog;
                end else if (cmd_idx == 6'd41 && app_cmd_flag && sck_card_ready) begin
                    is_card_idle <= 1'b0;
                end
            end
        end
    end
end

// =========================================================================
// Posedge sd_sck: SPI Protocol State Machine (Resets cleanly on sd_cs_n)
// =========================================================================
always_ff @(posedge sd_sck or posedge sd_cs_n) begin
    if (sd_cs_n) begin
        state             <= ST_IDLE;
        cmd_shift         <= 48'h0;
        cmd_bit_cnt       <= 6'd0;
        cmd_idx           <= 6'd0;
        cmd_arg           <= 32'd0;
        bit_cnt           <= 3'd0;
        byte_counter      <= 10'd0;
        extra_len         <= 4'd0;
        extra_idx         <= 4'd0;
        app_cmd_flag      <= 1'b0;
        multi_block_read  <= 1'b0;
        multi_block_write <= 1'b0;
        gap_byte_done     <= 1'b0;
        current_lba       <= 32'd0;
        crc16             <= 16'h0000;
        ram_we            <= 1'b0;
        ram_din           <= 8'h00;
        ram_wr_addr       <= 9'd0;
        rx_shifter        <= 8'h00;
        tx_byte_next      <= 8'hFF;
    end else begin
        ram_we <= 1'b0;

        case (state)
            ST_IDLE: begin
                bit_cnt      <= 3'd0;
                byte_counter <= 10'd0;
                tx_byte_next <= 8'hFF;
                if (sd_mosi == 1'b0) begin
                    cmd_shift   <= {47'h0, sd_mosi};
                    cmd_bit_cnt <= 6'd1;
                    state       <= ST_RECV_CMD;
                end
            end

            ST_RECV_CMD: begin
                cmd_shift <= {cmd_shift[46:0], sd_mosi};
                if (cmd_bit_cnt < 6'd47) begin
                    cmd_bit_cnt <= cmd_bit_cnt + 6'd1;
                end else begin
                    cmd_idx <= cmd_shift[44:39];
                    cmd_arg <= cmd_shift[38:7];
                    bit_cnt <= 3'd0;

                    if (cmd_shift[44:39] == 6'd12) begin
                        // CMD12 STOP_TRANSMISSION: immediately abort multi-block mode,
                        // emit 1 stuff byte (0xFF), then R1 = 0x00, then 0xFF idle.
                        multi_block_read  <= 1'b0;
                        multi_block_write <= 1'b0;
                        app_cmd_flag      <= 1'b0;
                        tx_byte_next      <= 8'hFF; // 1 stuff byte
                        state             <= ST_CMD12_STUFF;
                    end else begin
                        // Prepare R1 response
                        case (cmd_shift[44:39])
                            6'd0:    tx_byte_next <= 8'h01;
                            6'd8:    tx_byte_next <= 8'h01;
                            6'd55:   tx_byte_next <= is_card_idle ? 8'h01 : 8'h00;
                            6'd41:   tx_byte_next <= (app_cmd_flag && sck_card_ready) ? 8'h00 : 8'h01;
                            6'd59:   tx_byte_next <= 8'h00; // CRC_ON_OFF supported
                            default: tx_byte_next <= 8'h00;
                        endcase
                        state <= ST_SEND_R1;
                    end
                end
            end

            ST_CMD12_STUFF: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'h00; // R1 = 0x00
                    state        <= ST_SEND_R1;
                end
            end

            ST_SEND_R1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;

                    if (cmd_idx == 6'd0) begin
                        multi_block_read  <= 1'b0;
                        multi_block_write <= 1'b0;
                        app_cmd_flag      <= 1'b0;
                        tx_byte_next      <= 8'hFF;
                        state             <= ST_IDLE;
                    end else if (cmd_idx == 6'd8) begin
                        extra_bytes[0] <= 8'h00;
                        extra_bytes[1] <= 8'h00;
                        extra_bytes[2] <= 8'h01;
                        extra_bytes[3] <= 8'hAA;
                        extra_len      <= 4'd4;
                        extra_idx      <= 4'd1;
                        tx_byte_next   <= 8'h00;
                        app_cmd_flag   <= 1'b0;
                        state          <= ST_SEND_EXTRA;
                    end else if (cmd_idx == 6'd55) begin
                        app_cmd_flag <= 1'b1;
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end else if (cmd_idx == 6'd41) begin
                        app_cmd_flag <= 1'b0;
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end else if (cmd_idx == 6'd58) begin
                        extra_bytes[0] <= 8'hC0; // Power-up done + CCS (SDHC)
                        extra_bytes[1] <= 8'hFF;
                        extra_bytes[2] <= 8'h80;
                        extra_bytes[3] <= 8'h00;
                        extra_len      <= 4'd4;
                        extra_idx      <= 4'd1;
                        tx_byte_next   <= 8'hC0;
                        app_cmd_flag   <= 1'b0;
                        state          <= ST_SEND_EXTRA;
                    end else if (cmd_idx == 6'd59) begin
                        // CRC_ON_OFF: always transmit valid CRC16-CCITT on read blocks
                        app_cmd_flag <= 1'b0;
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end else if (cmd_idx == 6'd9) begin
                        app_cmd_flag <= 1'b0;
                        tx_byte_next <= 8'hFF; // 1 inter-token gap byte (0xFF)
                        state        <= ST_CSD_GAP;
                    end else if (cmd_idx == 6'd17 || cmd_idx == 6'd18) begin
                        current_lba      <= cmd_arg;
                        multi_block_read <= (cmd_idx == 6'd18);
                        app_cmd_flag     <= 1'b0;
                        tx_byte_next     <= 8'hFF;
                        state            <= ST_READ_ISSUE;
                    end else if (cmd_idx == 6'd24 || cmd_idx == 6'd25) begin
                        current_lba       <= cmd_arg;
                        multi_block_write <= (cmd_idx == 6'd25);
                        byte_counter      <= 10'd0;
                        app_cmd_flag      <= 1'b0;
                        tx_byte_next      <= 8'hFF;
                        state             <= ST_WRITE_WAIT_TOKEN;
                    end else if (cmd_idx == 6'd12) begin
                        // R1 = 0x00 just finished; return MISO to idle 0xFF (not busy)
                        multi_block_read  <= 1'b0;
                        multi_block_write <= 1'b0;
                        app_cmd_flag      <= 1'b0;
                        tx_byte_next      <= 8'hFF;
                        state             <= ST_IDLE;
                    end else begin
                        app_cmd_flag <= 1'b0;
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end
                end
            end

            ST_SEND_EXTRA: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    if (extra_idx < extra_len) begin
                        tx_byte_next <= extra_bytes[extra_idx[1:0]];
                        extra_idx    <= extra_idx + 4'd1;
                    end else begin
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end
                end
            end

            // -------------------------------------------------------------
            // CMD9 CSD Payload Flow (with genuine CRC16-CCITT)
            // -------------------------------------------------------------
            ST_CSD_GAP: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'hFE; // Start Data Token
                    state        <= ST_CSD_TOKEN;
                end
            end

            ST_CSD_TOKEN: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    byte_counter <= 10'd0;
                    tx_byte_next <= get_csd_byte(4'd0);
                    crc16        <= crc16_ccitt_byte(16'h0000, get_csd_byte(4'd0));
                    state        <= ST_CSD_DATA;
                end
            end

            ST_CSD_DATA: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    if (byte_counter < 10'd15) begin
                        tx_byte_next <= get_csd_byte(byte_counter[3:0] + 4'd1);
                        crc16        <= crc16_ccitt_byte(crc16, get_csd_byte(byte_counter[3:0] + 4'd1));
                        byte_counter <= byte_counter + 10'd1;
                    end else begin
                        tx_byte_next <= crc16[15:8]; // CRC byte 0
                        state        <= ST_CSD_CRC1;
                    end
                end
            end

            ST_CSD_CRC1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= crc16[7:0]; // CRC byte 1
                    state        <= ST_CSD_CRC2;
                end
            end

            ST_CSD_CRC2: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'hFF; // Return MISO to idle high
                    state        <= ST_IDLE;
                end
            end

            // -------------------------------------------------------------
            // Read Block Flow (Strict Serialized Toggle Handshake)
            // -------------------------------------------------------------
            // After CMD18 block N finishes CRC2, wait 1 full byte + bit 0 of
            // the next byte to see if host sends CMD12 (either immediately or
            // after 1 dummy 0xFF S_CMD_PRE_S byte) before starting prefetch.
            ST_READ_POST_GAP: begin
                tx_byte_next <= 8'hFF;
                if (sd_mosi == 1'b0) begin
                    cmd_shift   <= {47'h0, sd_mosi};
                    cmd_bit_cnt <= 6'd1;
                    bit_cnt     <= 3'd0;
                    state       <= ST_RECV_CMD;
                end else if (!gap_byte_done) begin
                    if (bit_cnt < 3'd7) begin
                        bit_cnt <= bit_cnt + 3'd1;
                    end else begin
                        bit_cnt       <= 3'd0;
                        gap_byte_done <= 1'b1;
                    end
                end else begin
                    // Byte 1 bit 0 was 1 (0xFF polling continues, not CMD12)
                    bit_cnt <= 3'd1;
                    state   <= ST_READ_ISSUE;
                end
            end

            // Wait until any previous backend read/write has completed
            // (!sck_be_busy), then latch sck_rd_lba_hold and move to trigger.
            ST_READ_ISSUE: begin
                tx_byte_next <= 8'hFF;
                if (sd_mosi == 1'b0 && multi_block_read) begin
                    cmd_shift   <= {47'h0, sd_mosi};
                    cmd_bit_cnt <= 6'd1;
                    bit_cnt     <= 3'd0;
                    state       <= ST_RECV_CMD;
                end else begin
                    bit_cnt <= bit_cnt + 3'd1;
                    if (!sck_be_busy) begin
                        state <= ST_READ_TRIGGER;
                    end
                end
            end

            // 1-cycle state: sck_rd_req_tog toggles on this posedge (after
            // sck_rd_lba_hold was latched on the previous posedge).
            ST_READ_TRIGGER: begin
                tx_byte_next <= 8'hFF;
                if (sd_mosi == 1'b0 && multi_block_read) begin
                    cmd_shift   <= {47'h0, sd_mosi};
                    cmd_bit_cnt <= 6'd1;
                    bit_cnt     <= 3'd0;
                    state       <= ST_RECV_CMD;
                end else begin
                    bit_cnt <= bit_cnt + 3'd1;
                    state   <= ST_READ_WAIT_DATA;
                end
            end

            // Drive 0xFF unconditionally until sck_rd_busy clears
            // (sck_rd_ack_sync[1] == sck_rd_req_tog), then emit 0xFE.
            ST_READ_WAIT_DATA: begin
                if (sd_mosi == 1'b0 && multi_block_read) begin
                    cmd_shift    <= {47'h0, sd_mosi};
                    cmd_bit_cnt  <= 6'd1;
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'hFF;
                    state        <= ST_RECV_CMD;
                end else if (bit_cnt < 3'd7) begin
                    bit_cnt      <= bit_cnt + 3'd1;
                    tx_byte_next <= 8'hFF;
                end else begin
                    bit_cnt <= 3'd0;
                    if (!sck_rd_busy) begin
                        tx_byte_next <= 8'hFE; // Data Start Token
                        byte_counter <= 10'd0;
                        crc16        <= 16'h0000;
                        state        <= ST_READ_SEND_TOKEN;
                    end else begin
                        tx_byte_next <= 8'hFF; // Polling wait
                    end
                end
            end

            ST_READ_SEND_TOKEN: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= ram_dout; // Byte 0 (address 0 already presented)
                    crc16        <= crc16_ccitt_byte(16'h0000, ram_dout);
                    byte_counter <= 10'd1;
                    state        <= ST_READ_STREAM_DATA;
                end
            end

            ST_READ_STREAM_DATA: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    if (byte_counter < 10'd512) begin
                        tx_byte_next <= ram_dout;
                        crc16        <= crc16_ccitt_byte(crc16, ram_dout);
                        byte_counter <= byte_counter + 10'd1;
                    end else begin
                        tx_byte_next <= crc16[15:8]; // CRC16-CCITT high byte
                        state        <= ST_READ_SEND_CRC1;
                    end
                end
            end

            ST_READ_SEND_CRC1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= crc16[7:0]; // CRC16-CCITT low byte
                    state        <= ST_READ_SEND_CRC2;
                end
            end

            ST_READ_SEND_CRC2: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'hFF;
                    if (multi_block_read) begin
                        current_lba   <= current_lba + 32'd1;
                        gap_byte_done <= 1'b0;
                        state         <= ST_READ_POST_GAP;
                    end else begin
                        state <= ST_IDLE;
                    end
                end
            end

            // -------------------------------------------------------------
            // Write Block Flow
            // -------------------------------------------------------------
            ST_WRITE_WAIT_TOKEN: begin
                rx_shifter <= {rx_shifter[6:0], sd_mosi};
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    if (({rx_shifter[6:0], sd_mosi} == 8'hFE && !multi_block_write) ||
                        ({rx_shifter[6:0], sd_mosi} == 8'hFC &&  multi_block_write) ||
                        ({rx_shifter[6:0], sd_mosi} == 8'hFE &&  multi_block_write)) begin
                        byte_counter <= 10'd0;
                        state        <= ST_WRITE_RECV_DATA;
                    end else if ({rx_shifter[6:0], sd_mosi} == 8'hFD && multi_block_write) begin
                        multi_block_write <= 1'b0;
                        tx_byte_next      <= 8'hFF;
                        state             <= ST_IDLE;
                    end
                end
            end

            ST_WRITE_RECV_DATA: begin
                rx_shifter <= {rx_shifter[6:0], sd_mosi};
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt     <= 3'd0;
                    ram_wr_addr <= byte_counter[8:0];
                    ram_din     <= {rx_shifter[6:0], sd_mosi};
                    ram_we      <= 1'b1;
                    if (byte_counter < 10'd511) begin
                        byte_counter <= byte_counter + 10'd1;
                    end else begin
                        state <= ST_WRITE_RECV_CRC1;
                    end
                end
            end

            ST_WRITE_RECV_CRC1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    state   <= ST_WRITE_RECV_CRC2;
                end
            end

            ST_WRITE_RECV_CRC2: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'h05; // 0b00000101: Data accepted token
                    state        <= ST_WRITE_RESP_TOKEN;
                end
            end

            ST_WRITE_RESP_TOKEN: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'h00; // Pull MISO low while writing
                    state        <= ST_WRITE_BUSY_WAIT;
                end
            end

            ST_WRITE_BUSY_WAIT: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    if (!sck_wr_busy) begin
                        tx_byte_next <= 8'hFF; // Release MISO high
                        if (multi_block_write) begin
                            current_lba  <= current_lba + 32'd1;
                            byte_counter <= 10'd0;
                            state        <= ST_WRITE_WAIT_TOKEN;
                        end else begin
                            state <= ST_IDLE;
                        end
                    end else begin
                        tx_byte_next <= 8'h00; // Keep busy
                    end
                end
            end

            default: begin
                state        <= ST_IDLE;
                tx_byte_next <= 8'hFF;
            end
        endcase
    end
end

// =========================================================================
// Negedge sd_sck: Shift out sd_miso (SPI Mode 0)
// =========================================================================
always_ff @(negedge sd_sck or posedge sd_cs_n) begin
    if (sd_cs_n) begin
        sd_miso    <= 1'b1;
        tx_shifter <= 8'hFF;
    end else begin
        if (bit_cnt == 3'd0) begin
            sd_miso    <= tx_byte_next[7];
            tx_shifter <= {tx_byte_next[6:0], 1'b1};
        end else begin
            sd_miso    <= tx_shifter[7];
            tx_shifter <= {tx_shifter[6:0], 1'b1};
        end
    end
end

endmodule
