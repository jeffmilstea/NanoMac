/*
    sd_spi_emulator.sv

    SPI Mode 0 SD Card Emulator for Tang Nano 20K.
    Interfaces with the Altera Arria V host over JP1 (sd_sck, sd_mosi, sd_miso, sd_cs_n)
    and mediates sector storage through a dual-port RAM buffer connected to
    the Tang Nano's physical MicroSD controller.

    Protocol matches Arria V macqd700-soc specification:
      - SPI Mode 0 (CPOL=0, CPHA=0, MSB first)
      - Phase A: CMD0, CMD8, CMD55+ACMD41, CMD58, CMD6, CMD9
      - Phase A Bulk Preload: CMD18 at LBA 0 (2048 blocks = 1 MiB boot ROM)
      - Phase B SCSI Storage: CMD17/18 reads, CMD24/25 writes, CMD12 stop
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

    // Backend Sector Read Interface (clk_sys domain)
    output logic        sector_rd_req,
    output logic [31:0] sector_rd_lba,
    input  logic        sector_rd_done,

    // Backend Sector Write Interface (clk_sys domain)
    output logic        sector_wr_req,
    output logic [31:0] sector_wr_lba,
    input  logic        sector_wr_done,

    // RAM Buffer Interface to Emulator (B-side)
    output logic [8:0]  ram_addr,
    output logic [7:0]  ram_din,
    output logic        ram_we,
    input  logic [7:0]  ram_dout
);

// =========================================================================
// CDC Handshake between sd_sck and clk_sys
// =========================================================================

// Read Request Handshake: sck -> sys
logic sck_rd_req_toggle;
logic [2:0] sys_rd_sync;
logic sys_rd_req_pending;

always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
        sys_rd_sync        <= 3'd0;
        sys_rd_req_pending <= 1'b0;
        sector_rd_req      <= 1'b0;
    end else begin
        sys_rd_sync <= {sys_rd_sync[1:0], sck_rd_req_toggle};
        if (sys_rd_sync[2] ^ sys_rd_sync[1]) begin
            sys_rd_req_pending <= 1'b1;
            sector_rd_req      <= 1'b1;
        end else if (sector_rd_done) begin
            sys_rd_req_pending <= 1'b0;
            sector_rd_req      <= 1'b0;
        end else begin
            sector_rd_req      <= sys_rd_req_pending;
        end
    end
end

// Read Done Handshake: sys -> sck
logic sys_rd_done_toggle;
logic sys_rd_done_d;
logic [2:0] sck_rd_done_sync;

always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
        sys_rd_done_toggle <= 1'b0;
        sys_rd_done_d      <= 1'b0;
    end else begin
        sys_rd_done_d <= sector_rd_done;
        if (sector_rd_done && !sys_rd_done_d) begin
            sys_rd_done_toggle <= ~sys_rd_done_toggle;
        end
    end
end

always_ff @(posedge sd_sck or posedge sd_cs_n) begin
    if (sd_cs_n) begin
        sck_rd_done_sync <= 3'd0;
    end else begin
        sck_rd_done_sync <= {sck_rd_done_sync[1:0], sys_rd_done_toggle};
    end
end

wire sck_sector_rd_ready = (sck_rd_done_sync[2] ^ sck_rd_done_sync[1]);

// Write Request Handshake: sck -> sys
logic sck_wr_req_toggle;
logic [2:0] sys_wr_sync;
logic sys_wr_req_pending;

always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
        sys_wr_sync        <= 3'd0;
        sys_wr_req_pending <= 1'b0;
        sector_wr_req      <= 1'b0;
    end else begin
        sys_wr_sync <= {sys_wr_sync[1:0], sck_wr_req_toggle};
        if (sys_wr_sync[2] ^ sys_wr_sync[1]) begin
            sys_wr_req_pending <= 1'b1;
            sector_wr_req      <= 1'b1;
        end else if (sector_wr_done) begin
            sys_wr_req_pending <= 1'b0;
            sector_wr_req      <= 1'b0;
        end else begin
            sector_wr_req      <= sys_wr_req_pending;
        end
    end
end

// Write Done Handshake: sys -> sck
logic sys_wr_done_toggle;
logic sys_wr_done_d;
logic [2:0] sck_wr_done_sync;

always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
        sys_wr_done_toggle <= 1'b0;
        sys_wr_done_d      <= 1'b0;
    end else begin
        sys_wr_done_d <= sector_wr_done;
        if (sector_wr_done && !sys_wr_done_d) begin
            sys_wr_done_toggle <= ~sys_wr_done_toggle;
        end
    end
end

always_ff @(posedge sd_sck or posedge sd_cs_n) begin
    if (sd_cs_n) begin
        sck_wr_done_sync <= 3'd0;
    end else begin
        sck_wr_done_sync <= {sck_wr_done_sync[1:0], sys_wr_done_toggle};
    end
end

wire sck_sector_wr_ready = (sck_wr_done_sync[2] ^ sck_wr_done_sync[1]);

// Sync card_ready to sck domain
logic [2:0] sck_card_ready_sync;
always_ff @(posedge sd_sck or posedge sd_cs_n) begin
    if (sd_cs_n) begin
        sck_card_ready_sync <= 3'd0;
    end else begin
        sck_card_ready_sync <= {sck_card_ready_sync[1:0], card_ready};
    end
end
wire sck_card_ready = sck_card_ready_sync[1];


// =========================================================================
// SPI Mode 0 State Machine
// =========================================================================

typedef enum logic [4:0] {
    ST_IDLE,
    ST_RECV_CMD,
    ST_SEND_R1,
    ST_SEND_EXTRA,
    ST_CSD_GAP,
    ST_CSD_TOKEN,
    ST_CSD_DATA,
    ST_CSD_CRC1,
    ST_CSD_CRC2,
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
    ST_WRITE_BUSY_WAIT,
    ST_CMD12_BUSY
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

logic is_card_idle;
logic app_cmd_flag;
logic multi_block_read;
logic multi_block_write;
logic [31:0] current_lba;
logic sector_read_ready_latched;

// RAM address connection
assign ram_addr = byte_counter[8:0];

// LBA output to clk_sys domain
assign sector_rd_lba = current_lba;
assign sector_wr_lba = current_lba;

// R1 calculation
logic [7:0] r1_val;
always_comb begin
    case (cmd_idx)
        6'd0:    r1_val = 8'h01; // IDLE
        6'd8:    r1_val = 8'h01;
        6'd55:   r1_val = is_card_idle ? 8'h01 : 8'h00;
        6'd41:   r1_val = (app_cmd_flag && sck_card_ready) ? 8'h00 : 8'h01;
        default: r1_val = 8'h00;
    endcase
end

// -------------------------------------------------------------------------
// Posedge sd_sck: Command receive, bit counting, state sequencing
// -------------------------------------------------------------------------
always_ff @(posedge sd_sck or posedge sd_cs_n) begin
    if (sd_cs_n) begin
        state                    <= ST_IDLE;
        cmd_shift                <= 48'h0;
        cmd_bit_cnt              <= 6'd0;
        cmd_idx                  <= 6'd0;
        cmd_arg                  <= 32'd0;
        bit_cnt                  <= 3'd0;
        byte_counter             <= 10'd0;
        extra_len                <= 4'd0;
        extra_idx                <= 4'd0;
        is_card_idle             <= 1'b1;
        app_cmd_flag             <= 1'b0;
        multi_block_read         <= 1'b0;
        multi_block_write        <= 1'b0;
        current_lba              <= 32'd0;
        sck_rd_req_toggle        <= 1'b0;
        sck_wr_req_toggle        <= 1'b0;
        sector_read_ready_latched<= 1'b0;
        ram_we                   <= 1'b0;
        ram_din                  <= 8'h00;
        rx_shifter               <= 8'h00;
        tx_byte_next             <= 8'hFF;
    end else begin
        ram_we <= 1'b0;

        if (sck_sector_rd_ready) begin
            sector_read_ready_latched <= 1'b1;
        end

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

                    // Prepare R1 response
                    case (cmd_shift[44:39])
                        6'd0:    tx_byte_next <= 8'h01;
                        6'd8:    tx_byte_next <= 8'h01;
                        6'd55:   tx_byte_next <= is_card_idle ? 8'h01 : 8'h00;
                        6'd41:   tx_byte_next <= (app_cmd_flag && sck_card_ready) ? 8'h00 : 8'h01;
                        default: tx_byte_next <= 8'h00;
                    endcase
                    state <= ST_SEND_R1;
                end
            end

            ST_SEND_R1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;

                    // Update flags based on completed command
                    if (cmd_idx == 6'd0) begin
                        is_card_idle <= 1'b1;
                        app_cmd_flag <= 1'b0;
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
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
                        if (app_cmd_flag && sck_card_ready) begin
                            is_card_idle <= 1'b0;
                        end
                        app_cmd_flag <= 1'b0;
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end else if (cmd_idx == 6'd58) begin
                        extra_bytes[0] <= 8'hC0;
                        extra_bytes[1] <= 8'hFF;
                        extra_bytes[2] <= 8'h80;
                        extra_bytes[3] <= 8'h00;
                        extra_len      <= 4'd4;
                        extra_idx      <= 4'd1;
                        tx_byte_next   <= 8'hC0;
                        app_cmd_flag   <= 1'b0;
                        state          <= ST_SEND_EXTRA;
                    end else if (cmd_idx == 6'd9) begin
                        app_cmd_flag   <= 1'b0;
                        tx_byte_next   <= 8'hFF; // 1 inter-token gap byte (0xFF)
                        state          <= ST_CSD_GAP;
                    end else if (cmd_idx == 6'd17 || cmd_idx == 6'd18) begin
                        current_lba               <= cmd_arg;
                        multi_block_read          <= (cmd_idx == 6'd18);
                        sck_rd_req_toggle         <= ~sck_rd_req_toggle;
                        sector_read_ready_latched <= 1'b0;
                        app_cmd_flag              <= 1'b0;
                        tx_byte_next              <= 8'hFF;
                        state                     <= ST_READ_WAIT_DATA;
                    end else if (cmd_idx == 6'd24 || cmd_idx == 6'd25) begin
                        current_lba       <= cmd_arg;
                        multi_block_write <= (cmd_idx == 6'd25);
                        byte_counter      <= 10'd0;
                        app_cmd_flag      <= 1'b0;
                        tx_byte_next      <= 8'hFF;
                        state             <= ST_WRITE_WAIT_TOKEN;
                    end else if (cmd_idx == 6'd12) begin
                        multi_block_read  <= 1'b0;
                        multi_block_write <= 1'b0;
                        byte_counter      <= 10'd0;
                        app_cmd_flag      <= 1'b0;
                        tx_byte_next      <= 8'h00; // Busy pulse
                        state             <= ST_CMD12_BUSY;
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
                        tx_byte_next <= extra_bytes[extra_idx];
                        extra_idx    <= extra_idx + 4'd1;
                    end else begin
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end
                end
            end

            // -------------------------------------------------------------
            // CMD9 CSD Payload Flow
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
                        byte_counter <= byte_counter + 10'd1;
                    end else begin
                        tx_byte_next <= 8'h00; // CRC byte 1
                        state        <= ST_CSD_CRC1;
                    end
                end
            end

            ST_CSD_CRC1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'h00; // CRC byte 2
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
            // Read Block Flow
            // -------------------------------------------------------------
            ST_READ_WAIT_DATA: begin
                // Check if CMD12 is aborting multi-block read
                if (sd_mosi == 1'b0 && multi_block_read) begin
                    cmd_shift   <= {47'h0, sd_mosi};
                    cmd_bit_cnt <= 6'd1;
                    state       <= ST_RECV_CMD;
                end else if (bit_cnt < 3'd7) begin
                    bit_cnt      <= bit_cnt + 3'd1;
                    tx_byte_next <= 8'hFF;
                end else begin
                    bit_cnt <= 3'd0;
                    if (sector_read_ready_latched) begin
                        sector_read_ready_latched <= 1'b0;
                        tx_byte_next              <= 8'hFE; // Data token
                        byte_counter              <= 10'd0;
                        state                     <= ST_READ_SEND_TOKEN;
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
                    tx_byte_next <= ram_dout;
                    byte_counter <= 10'd1; // Address 0 is already at ram_dout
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
                        byte_counter <= byte_counter + 10'd1;
                    end else begin
                        tx_byte_next <= 8'hFF; // CRC 1
                        state        <= ST_READ_SEND_CRC1;
                    end
                end
            end

            ST_READ_SEND_CRC1: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt      <= 3'd0;
                    tx_byte_next <= 8'hFF; // CRC 2
                    state        <= ST_READ_SEND_CRC2;
                end
            end

            ST_READ_SEND_CRC2: begin
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    if (multi_block_read) begin
                        current_lba               <= current_lba + 32'd1;
                        sck_rd_req_toggle         <= ~sck_rd_req_toggle;
                        sector_read_ready_latched <= 1'b0;
                        tx_byte_next              <= 8'hFF;
                        state                     <= ST_READ_WAIT_DATA;
                    end else begin
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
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
                    if ({rx_shifter[6:0], sd_mosi} == 8'hFE) begin
                        byte_counter <= 10'd0;
                        state        <= ST_WRITE_RECV_DATA;
                    end else if ({rx_shifter[6:0], sd_mosi} == 8'hFD && multi_block_write) begin
                        tx_byte_next <= 8'hFF;
                        state        <= ST_IDLE;
                    end
                end
            end

            ST_WRITE_RECV_DATA: begin
                rx_shifter <= {rx_shifter[6:0], sd_mosi};
                if (bit_cnt < 3'd7) begin
                    bit_cnt <= bit_cnt + 3'd1;
                end else begin
                    bit_cnt <= 3'd0;
                    ram_din <= {rx_shifter[6:0], sd_mosi};
                    ram_we  <= 1'b1;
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
                    bit_cnt           <= 3'd0;
                    sck_wr_req_toggle <= ~sck_wr_req_toggle;
                    tx_byte_next      <= 8'h00; // Pull MISO low while writing
                    state             <= ST_WRITE_BUSY_WAIT;
                end
            end

            ST_WRITE_BUSY_WAIT: begin
                if (sck_sector_wr_ready) begin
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

            ST_CMD12_BUSY: begin
                if (byte_counter < 10'd16) begin
                    byte_counter <= byte_counter + 10'd1;
                    tx_byte_next <= 8'h00;
                end else begin
                    tx_byte_next <= 8'hFF;
                    state        <= ST_IDLE;
                end
            end
        endcase
    end
end

// -------------------------------------------------------------------------
// Negedge sd_sck: Shift out sd_miso
// -------------------------------------------------------------------------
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
