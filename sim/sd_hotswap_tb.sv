/*
    sd_hotswap_tb.sv

    End-to-end Verilator testbench for SD Card Hot-Swap Self-Reset:
      Host SPI Master -> sd_spi_emulator -> companion_sector_ram
                      -> BE_* FSM (matching companion_top.sv)
                      -> sd_card.v -> sd_rw.v -> sdcmd_ctrl.v
                      -> Behavioral 4-bit SDHCv2 Physical MicroSD Model

    Tests:
      1. Cold boot: physical SD card initializes (CMD0..CMD16->READY),
         host runs SPI init + CMD59 + CMD17(LBA 5) and verifies 512 bytes + CRC16.
      2. Runtime Hot-Swap during SPI Read (no host CMD0):
         - Physical MicroSD card is ejected & reinserted (loses init state,
           ignores CMD17 until re-initialized via CMD0..CMD16).
         - Host issues SPI CMD17(LBA 7).
         - Verifies sd_rw.v detects CMD17 timeouts, self-resets to CMD0,
           re-initializes the newly inserted card, automatically retries LBA 7,
           and delivers 512/512 exact bytes + valid CRC16-CCITT!
      3. Idle Hot-Swap + Host CMD0 Resync (Arria V reprogram scenario):
         - Physical MicroSD card is ejected & reinserted while idle.
         - Host sends CMD0 -> cmd0_pulse kicks sd_rw.v soft-reinit.
         - Host polls ACMD41 (sees 0x01 while re-initializing, then 0x00 when READY).
         - Host issues CMD18(LBA 10, cnt=2) + CMD12 -> 100% exact + valid CRC16!
*/

`timescale 1ns/1ps

module sd_hotswap_tb;

    logic clk_sys;
    logic rst_n;

    // Host SPI signals
    logic sd_sck;
    logic sd_mosi;
    logic sd_cs_n;
    logic sd_miso;

    // Physical SD signals (VERILATOR split inout)
    logic       phys_sdclk;
    logic       phys_sdcmd_out;
    logic       phys_sdcmd_in;
    logic [3:0] phys_sddat_out;
    logic [3:0] phys_sddat_in;

    // Emulator <-> Backend signals
    logic        emu_cmd0_pulse;
    logic        emu_sector_rd_req;
    logic [31:0] emu_sector_rd_lba;
    logic        emu_sector_rd_done;
    logic        emu_sector_wr_req;
    logic [31:0] emu_sector_wr_lba;
    logic        emu_sector_wr_done;

    logic [8:0]  emu_ram_addr;
    logic [7:0]  emu_ram_din;
    logic        emu_ram_we;
    logic [7:0]  emu_ram_dout;

    logic [8:0]  sdc_addr;
    logic [7:0]  sdc_data_read;
    logic [7:0]  sdc_data_write;
    logic        sdc_data_read_en;
    logic        sdc_busy;
    logic        sdc_done;
    logic        sdc_card_ready;
    logic        sdc_reinit;
    logic        sdc_rd;
    logic        sdc_wr;
    logic [31:0] be_lba;

    // 27 MHz clk_sys
    initial clk_sys = 1'b0;
    always #18.518 clk_sys = ~clk_sys;

    // -------------------------------------------------------------------------
    // DUT: sd_card + sd_rw + sdcmd_ctrl + companion_sector_ram + sd_spi_emulator
    // -------------------------------------------------------------------------
    sd_card #(
        .CLK_DIV(3'd1),
        .SIMULATE(1)
    ) u_sd_card (
        .clk          (clk_sys),
        .rstn         (rst_n),
        .sdclk        (phys_sdclk),
        .sdcmd        (phys_sdcmd_out),
        .sdcmd_in     (phys_sdcmd_in),
        .sddat        (phys_sddat_out),
        .sddat_in     (phys_sddat_in),

        .data_strobe  (1'b0),
        .data_start   (1'b0),
        .data_in      (8'h00),
        .data_out     (),
        .irq          (),
        .iack         (1'b0),
        .image_size   (),
        .image_mounted(),

        .rstart       ({7'b0, sdc_rd}),
        .wstart       ({7'b0, sdc_wr}),
        .rsector      (be_lba),
        .rsrc         (),
        .inbyte       (sdc_data_write),
        .rbusy        (sdc_busy),
        .rdone        (sdc_done),

        .outen        (sdc_data_read_en),
        .outaddr      (sdc_addr),
        .outbyte      (sdc_data_read),

        .card_ready   (sdc_card_ready),
        .reinit       (sdc_reinit)
    );

    companion_sector_ram u_sector_ram (
        .clka  (clk_sys),
        .wea   (sdc_data_read_en),
        .addra (sdc_addr),
        .dina  (sdc_data_read),
        .douta (sdc_data_write),

        .clkb  (sd_sck),
        .web   (emu_ram_we),
        .addrb (emu_ram_addr),
        .dinb  (emu_ram_din),
        .doutb (emu_ram_dout)
    );

    // Exact BE_* coordinator FSM from companion_top.sv
    typedef enum logic [2:0] {
        BE_IDLE,
        BE_RD_START,
        BE_READING,
        BE_RD_WAIT_CLR,
        BE_WR_START,
        BE_WRITING,
        BE_WR_WAIT_CLR
    } be_state_t;

    be_state_t be_state;

    always_ff @(posedge clk_sys or negedge rst_n) begin
        if (!rst_n) begin
            be_state           <= BE_IDLE;
            be_lba             <= 32'd0;
            sdc_rd             <= 1'b0;
            sdc_wr             <= 1'b0;
            sdc_reinit         <= 1'b0;
            emu_sector_rd_done <= 1'b0;
            emu_sector_wr_done <= 1'b0;
        end else begin
            sdc_reinit         <= 1'b0;
            emu_sector_rd_done <= 1'b0;
            emu_sector_wr_done <= 1'b0;

            case (be_state)
                BE_IDLE: begin
                    sdc_rd <= 1'b0;
                    sdc_wr <= 1'b0;
                    if (emu_cmd0_pulse) begin
                        sdc_reinit <= 1'b1;
                    end else if (emu_sector_rd_req) begin
                        be_lba   <= emu_sector_rd_lba;
                        sdc_rd   <= 1'b1;
                        be_state <= BE_RD_START;
                    end else if (emu_sector_wr_req) begin
                        be_lba   <= emu_sector_wr_lba;
                        sdc_wr   <= 1'b1;
                        be_state <= BE_WR_START;
                    end
                end
                BE_RD_START: begin
                    if (sdc_done) begin
                        sdc_rd             <= 1'b0;
                        emu_sector_rd_done <= 1'b1;
                        be_state           <= BE_RD_WAIT_CLR;
                    end else if (sdc_busy) begin
                        sdc_rd   <= 1'b0;
                        be_state <= BE_READING;
                    end else begin
                        sdc_rd <= 1'b1;
                    end
                end
                BE_READING: begin
                    sdc_rd <= 1'b0;
                    if (sdc_done) begin
                        emu_sector_rd_done <= 1'b1;
                        be_state           <= BE_RD_WAIT_CLR;
                    end
                end
                BE_RD_WAIT_CLR: begin
                    sdc_rd <= 1'b0;
                    if (!emu_sector_rd_req) be_state <= BE_IDLE;
                end
                BE_WR_START: begin
                    if (sdc_done) begin
                        sdc_wr             <= 1'b0;
                        emu_sector_wr_done <= 1'b1;
                        be_state           <= BE_WR_WAIT_CLR;
                    end else if (sdc_busy) begin
                        sdc_wr   <= 1'b0;
                        be_state <= BE_WRITING;
                    end else begin
                        sdc_wr <= 1'b1;
                    end
                end
                BE_WRITING: begin
                    sdc_wr <= 1'b0;
                    if (sdc_done) begin
                        emu_sector_wr_done <= 1'b1;
                        be_state           <= BE_WR_WAIT_CLR;
                    end
                end
                BE_WR_WAIT_CLR: begin
                    sdc_wr <= 1'b0;
                    if (!emu_sector_wr_req) be_state <= BE_IDLE;
                end
                default: be_state <= BE_IDLE;
            endcase
        end
    end

    sd_spi_emulator u_emu (
        .clk_sys        (clk_sys),
        .rst_n          (rst_n),
        .sd_sck         (sd_sck),
        .sd_mosi        (sd_mosi),
        .sd_cs_n        (sd_cs_n),
        .sd_miso        (sd_miso),
        .card_ready     (sdc_card_ready),
        .cmd0_pulse     (emu_cmd0_pulse),
        .sector_rd_req  (emu_sector_rd_req),
        .sector_rd_lba  (emu_sector_rd_lba),
        .sector_rd_done (emu_sector_rd_done),
        .sector_wr_req  (emu_sector_wr_req),
        .sector_wr_lba  (emu_sector_wr_lba),
        .sector_wr_done (emu_sector_wr_done),
        .ram_addr       (emu_ram_addr),
        .ram_din        (emu_ram_din),
        .ram_we         (emu_ram_we),
        .ram_dout       (emu_ram_dout)
    );

    // -------------------------------------------------------------------------
    // Behavioral 4-bit SDHCv2 Physical MicroSD Card Model (supports hot-swap!)
    // -------------------------------------------------------------------------
    logic        card_ejected   = 1'b0;
    logic        card_inited    = 1'b0;
    logic        card_app_cmd   = 1'b0;
    int          card_reinit_cnt = 0;

    // Command receiver & response sender on phys_sdclk
    logic [47:0] sd_cmd_rx;
    int          sd_cmd_bit   = 0;
    logic        sd_cmd_in_rx = 1'b0;

    logic [47:0] sd_resp_tx;
    int          sd_resp_bits = 0;
    int          sd_resp_wait = 0;

    // 4-bit DAT block sender
    logic        sd_dat_active = 1'b0;
    int          sd_dat_phase  = 0; // 0: wait, 1: start, 2: 1024 nibbles, 3: 16 CRC nibbles, 4: stop
    int          sd_dat_cnt    = 0;
    logic [31:0] sd_dat_lba    = 32'd0;

    function automatic logic [7:0] phys_sector_byte(input logic [31:0] lba, input int idx);
        return (lba[7:0] ^ idx[7:0]) + 8'h33;
    endfunction

    task automatic simulate_card_hotswap();
        $display("  [MODEL] >>> Simulating MicroSD physical EJECT & REINSERT <<<");
        card_inited   = 1'b0;
        card_app_cmd  = 1'b0;
        sd_cmd_in_rx  = 1'b0;
        sd_resp_bits  = 0;
        sd_dat_active = 1'b0;
    endtask

    always @(posedge phys_sdclk or negedge rst_n) begin
        if (!rst_n) begin
            sd_cmd_in_rx <= 1'b0;
            sd_cmd_bit   <= 0;
            sd_cmd_rx    <= 48'hFFFFFFFFFFFF;
            card_inited  <= 1'b0;
            card_app_cmd <= 1'b0;
            sd_resp_bits <= 0;
            sd_resp_wait <= 0;
            sd_dat_active <= 1'b0;
        end else if (card_ejected) begin
            sd_cmd_in_rx  <= 1'b0;
            sd_resp_bits  <= 0;
            sd_dat_active <= 1'b0;
        end else if (sd_resp_bits == 0) begin
            if (!sd_cmd_in_rx) begin
                if (phys_sdcmd_out == 1'b0) begin
                    sd_cmd_in_rx <= 1'b1;
                    sd_cmd_rx    <= {47'h0, 1'b0};
                    sd_cmd_bit   <= 1;
                end
            end else begin
                logic [47:0] full_cmd;
                full_cmd  = {sd_cmd_rx[46:0], phys_sdcmd_out};
                sd_cmd_rx <= full_cmd;
                if (sd_cmd_bit < 47) begin
                    sd_cmd_bit <= sd_cmd_bit + 1;
                end else begin
                    logic [5:0]  c_idx;
                    logic [31:0] c_arg;
                    sd_cmd_in_rx <= 1'b0;
                    sd_cmd_bit   <= 0;
                    c_idx = full_cmd[45:40];
                    c_arg = full_cmd[39:8];

                    case (c_idx)
                        6'd0: begin
                            card_inited  <= 1'b0;
                            card_app_cmd <= 1'b0;
                            card_reinit_cnt <= card_reinit_cnt + 1;
                            // CMD0 has no response in SD mode
                        end
                        6'd8: begin
                            sd_resp_tx   <= {2'b00, 6'd8, 32'h000001AA, 7'h00, 1'b1};
                            sd_resp_wait <= 4;
                            sd_resp_bits <= 48;
                        end
                        6'd55: begin
                            card_app_cmd <= 1'b1;
                            sd_resp_tx   <= {2'b00, 6'd55, 32'h00000120, 7'h00, 1'b1};
                            sd_resp_wait <= 4;
                            sd_resp_bits <= 48;
                        end
                        6'd41: begin
                            if (card_app_cmd) begin
                                card_app_cmd <= 1'b0;
                                // OCR: bit31=ready, bit30=CCS(SDHCv2)
                                sd_resp_tx   <= {2'b00, 6'd63, 32'hC0FF8000, 7'h00, 1'b1};
                                sd_resp_wait <= 4;
                                sd_resp_bits <= 48;
                            end
                        end
                        6'd2: begin
                            sd_resp_tx   <= {2'b00, 6'd63, 32'h12345678, 7'h00, 1'b1};
                            sd_resp_wait <= 4;
                            sd_resp_bits <= 48;
                        end
                        6'd3: begin
                            sd_resp_tx   <= {2'b00, 6'd3, 32'h12340000, 7'h00, 1'b1};
                            sd_resp_wait <= 4;
                            sd_resp_bits <= 48;
                        end
                        6'd7: begin
                            sd_resp_tx   <= {2'b00, 6'd7, 32'h00000700, 7'h00, 1'b1};
                            sd_resp_wait <= 4;
                            sd_resp_bits <= 48;
                        end
                        6'd6: begin
                            if (card_app_cmd) begin
                                card_app_cmd <= 1'b0;
                                sd_resp_tx   <= {2'b00, 6'd6, 32'h00000900, 7'h00, 1'b1};
                                sd_resp_wait <= 4;
                                sd_resp_bits <= 48;
                            end
                        end
                        6'd16: begin
                            card_inited  <= 1'b1;
                            sd_resp_tx   <= {2'b00, 6'd16, 32'h00000900, 7'h00, 1'b1};
                            sd_resp_wait <= 4;
                            sd_resp_bits <= 48;
                        end
                        6'd17: begin
                            // ONLY respond to CMD17 if card is initialized!
                            if (card_inited) begin
                                sd_resp_tx    <= {2'b00, 6'd17, 32'h00000900, 7'h00, 1'b1};
                                sd_resp_wait  <= 4;
                                sd_resp_bits  <= 48;
                                sd_dat_active <= 1'b1;
                                sd_dat_phase  <= 0;
                                sd_dat_cnt    <= 0;
                                sd_dat_lba    <= c_arg;
                            end
                        end
                        default: ;
                    endcase
                end
            end
        end
    end

    // Drive phys_sdcmd_in and phys_sddat_in on negedge phys_sdclk (sampled on posedge by sd_rw)
    always @(negedge phys_sdclk or negedge rst_n) begin
        if (!rst_n) begin
            phys_sdcmd_in <= 1'b1;
            phys_sddat_in <= 4'hF;
        end else begin
            // CMD response shift
            if (sd_resp_wait > 0) begin
                phys_sdcmd_in <= 1'b1;
                sd_resp_wait  <= sd_resp_wait - 1;
            end else if (sd_resp_bits > 0) begin
                phys_sdcmd_in <= sd_resp_tx[47];
                sd_resp_tx    <= {sd_resp_tx[46:0], 1'b1};
                sd_resp_bits  <= sd_resp_bits - 1;
            end else begin
                phys_sdcmd_in <= 1'b1;
            end

            // DAT0..3 read block shift (starts after CMD17 response finishes)
            if (sd_dat_active) begin
                case (sd_dat_phase)
                    0: begin
                        phys_sddat_in <= 4'hF;
                        // Wait until sdcmd_ctrl finishes 135-bit reply (~145 clocks)
                        if (sd_dat_cnt < 150) begin
                            sd_dat_cnt <= sd_dat_cnt + 1;
                        end else begin
                            sd_dat_phase <= 1;
                            sd_dat_cnt   <= 0;
                        end
                    end
                    1: begin
                        phys_sddat_in <= 4'h0; // Start bit on DAT[3:0]
                        sd_dat_phase  <= 2;
                        sd_dat_cnt    <= 0;
                    end
                    2: begin
                        logic [7:0] cur_b;
                        cur_b = phys_sector_byte(sd_dat_lba, sd_dat_cnt >> 1);
                        phys_sddat_in <= (sd_dat_cnt[0] == 1'b0) ? cur_b[7:4] : cur_b[3:0];
                        if (sd_dat_cnt < 1023) begin
                            sd_dat_cnt <= sd_dat_cnt + 1;
                        end else begin
                            sd_dat_phase <= 3;
                            sd_dat_cnt   <= 0;
                        end
                    end
                    3: begin
                        phys_sddat_in <= 4'h0; // 16 CRC nibbles
                        if (sd_dat_cnt < 15) begin
                            sd_dat_cnt <= sd_dat_cnt + 1;
                        end else begin
                            sd_dat_phase <= 4;
                        end
                    end
                    4: begin
                        phys_sddat_in <= 4'hF; // Stop bit
                        sd_dat_active <= 1'b0;
                    end
                    default: begin
                        phys_sddat_in <= 4'hF;
                        sd_dat_active <= 1'b0;
                    end
                endcase
            end else begin
                phys_sddat_in <= 4'hF;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Reference CRC16-CCITT & SPI Master Helpers
    // -------------------------------------------------------------------------
    function automatic logic [15:0] calc_crc16_byte(input logic [15:0] crc, input logic [7:0] d);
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

    task automatic spi_send_byte(input logic [7:0] din, output logic [7:0] dout);
        for (int i = 7; i >= 0; i--) begin
            sd_mosi = din[i];
            #40;
            sd_sck = 1'b1;
            dout[i] = sd_miso;
            #40;
            sd_sck = 1'b0;
        end
    endtask

    task automatic send_cmd(input logic [5:0] idx, input logic [31:0] arg, input logic [7:0] crc, output logic [7:0] r1);
        logic [7:0] dummy;
        spi_send_byte(8'hFF, dummy);
        spi_send_byte({2'b01, idx}, dummy);
        spi_send_byte(arg[31:24], dummy);
        spi_send_byte(arg[23:16], dummy);
        spi_send_byte(arg[15:8], dummy);
        spi_send_byte(arg[7:0], dummy);
        spi_send_byte(crc, dummy);
        if (idx == 6'd12) spi_send_byte(8'hFF, dummy);
        r1 = 8'hFF;
        for (int t = 0; t < 16; t++) begin
            spi_send_byte(8'hFF, r1);
            if (r1[7] == 1'b0) break;
        end
    endtask

    task automatic read_and_verify_block(input logic [31:0] lba, inout int errs);
        logic [7:0]  b, crc_hi, crc_lo;
        logic [15:0] exp_crc, got_crc;
        int          polls;

        b = 8'hFF;
        polls = 0;
        while (b !== 8'hFE) begin
            spi_send_byte(8'hFF, b);
            polls++;
            if (b !== 8'hFF && b !== 8'hFE) begin
                $error("Unexpected token 0x%02X polling LBA %0d", b, lba);
                errs++;
                return;
            end
            if (polls > 200000) begin
                $error("Timeout waiting for 0xFE at LBA %0d", lba);
                errs++;
                return;
            end
        end

        exp_crc = 16'h0000;
        for (int i = 0; i < 512; i++) begin
            logic [7:0] exp_b;
            spi_send_byte(8'hFF, b);
            exp_b   = phys_sector_byte(lba, i);
            exp_crc = calc_crc16_byte(exp_crc, exp_b);
            if (b !== exp_b) begin
                if (errs < 10)
                    $error("LBA %0d byte %0d mismatch: got 0x%02X, exp 0x%02X", lba, i, b, exp_b);
                errs++;
            end
        end
        spi_send_byte(8'hFF, crc_hi);
        spi_send_byte(8'hFF, crc_lo);
        got_crc = {crc_hi, crc_lo};
        if (got_crc !== exp_crc) begin
            $error("LBA %0d CRC16 mismatch: got 0x%04X, exp 0x%04X", lba, got_crc, exp_crc);
            errs++;
        end
    endtask

    // -------------------------------------------------------------------------
    // Main Hot-Swap Test Sequence
    // -------------------------------------------------------------------------
    int total_errors = 0;

    initial begin
        logic [7:0] r1;
        int         init_cnt_before, acmd41_polls;

        rst_n   = 1'b0;
        sd_sck  = 1'b0;
        sd_mosi = 1'b1;
        sd_cs_n = 1'b1;
        #200;
        rst_n = 1'b1;

        $display("=== STARTING SD HOT-SWAP SELF-RESET FULL-STACK TESTBENCH ===");

        // ---------------------------------------------------------------------
        // Test 1: Cold Boot Init + CMD17(LBA 5)
        // ---------------------------------------------------------------------
        $display("[Test 1] Cold boot: waiting for physical SD card init...");
        wait (sdc_card_ready == 1'b1);
        $display("  -> Physical SD card READY (card_reinit_cnt=%0d)", card_reinit_cnt);

        sd_cs_n = 1'b0;
        send_cmd(6'd0, 32'h0, 8'h95, r1);
        // CMD0 triggers fast soft-reinit on companion_top; poll ACMD41 until READY!
        send_cmd(6'd8, 32'h000001AA, 8'h87, r1);
        for (int i = 0; i < 4; i++) begin logic [7:0] d; spi_send_byte(8'hFF, d); end
        acmd41_polls = 0;
        r1 = 8'h01;
        while (r1 !== 8'h00 && acmd41_polls < 5000) begin
            send_cmd(6'd55, 32'h0, 8'h01, r1);
            send_cmd(6'd41, 32'h40000000, 8'h01, r1);
            acmd41_polls++;
        end
        if (r1 !== 8'h00) begin $error("Test 1 ACMD41 timeout!"); total_errors++; end
        $display("  -> Host ACMD41 ready after %0d polls", acmd41_polls);

        send_cmd(6'd59, 32'h1, 8'h83, r1);
        if (r1 !== 8'h00) begin $error("Test 1 CMD59 failed!"); total_errors++; end

        send_cmd(6'd17, 32'd5, 8'h01, r1);
        if (r1 !== 8'h00) begin $error("Test 1 CMD17 failed!"); total_errors++; end
        read_and_verify_block(32'd5, total_errors);
        sd_cs_n = 1'b1;
        #200;
        $display("  -> Test 1 PASSED (LBA 5 verified with CRC16-CCITT)");

        // ---------------------------------------------------------------------
        // Test 2: Runtime Hot-Swap during SPI Read (NO host CMD0!)
        // ---------------------------------------------------------------------
        $display("[Test 2] Runtime Hot-Swap on SPI Read (no host CMD0)...");
        init_cnt_before = card_reinit_cnt;
        simulate_card_hotswap();

        sd_cs_n = 1'b0;
        send_cmd(6'd17, 32'd7, 8'h01, r1);
        if (r1 !== 8'h00) begin $error("Test 2 CMD17 R1=0x%02X", r1); total_errors++; end
        read_and_verify_block(32'd7, total_errors);
        sd_cs_n = 1'b1;
        #200;

        if (card_reinit_cnt <= init_cnt_before) begin
            $error("Test 2: sd_rw did NOT self-reset to CMD0 after hot-swap!");
            total_errors++;
        end else begin
            $display("  -> Test 2 PASSED (sd_rw self-reset & auto-retried LBA 7, reinit_cnt=%0d)", card_reinit_cnt);
        end

        // ---------------------------------------------------------------------
        // Test 3: Idle Hot-Swap + Host CMD0 Resync + CMD18(10, cnt=2)
        // ---------------------------------------------------------------------
        $display("[Test 3] Idle Hot-Swap + Host CMD0 Resync + CMD18(10, cnt=2)...");
        init_cnt_before = card_reinit_cnt;
        simulate_card_hotswap();

        sd_cs_n = 1'b0;
        send_cmd(6'd0, 32'h0, 8'h95, r1);
        if (r1 !== 8'h01) begin $error("Test 3 CMD0 R1=0x%02X", r1); total_errors++; end
        send_cmd(6'd8, 32'h000001AA, 8'h87, r1);
        for (int i = 0; i < 4; i++) begin logic [7:0] d; spi_send_byte(8'hFF, d); end

        acmd41_polls = 0;
        r1 = 8'h01;
        while (r1 !== 8'h00 && acmd41_polls < 5000) begin
            send_cmd(6'd55, 32'h0, 8'h01, r1);
            send_cmd(6'd41, 32'h40000000, 8'h01, r1);
            acmd41_polls++;
        end
        if (r1 !== 8'h00) begin $error("Test 3 ACMD41 timeout!"); total_errors++; end

        send_cmd(6'd18, 32'd10, 8'h01, r1);
        if (r1 !== 8'h00) begin $error("Test 3 CMD18 R1=0x%02X", r1); total_errors++; end
        read_and_verify_block(32'd10, total_errors);
        read_and_verify_block(32'd11, total_errors);
        send_cmd(6'd12, 32'd0, 8'h61, r1);
        if (r1 !== 8'h00) begin $error("Test 3 CMD12 R1=0x%02X", r1); total_errors++; end
        sd_cs_n = 1'b1;
        #200;

        if (card_reinit_cnt <= init_cnt_before) begin
            $error("Test 3: CMD0 did NOT trigger soft-reinit!");
            total_errors++;
        end else begin
            $display("  -> Test 3 PASSED (CMD0 resync + CMD18(10,cnt=2) exact, reinit_cnt=%0d)", card_reinit_cnt);
        end

        if (total_errors == 0) begin
            $display("=== ALL SD HOT-SWAP SELF-RESET TESTS PASSED (0 ERRORS) ===");
        end else begin
            $fatal(1, "=== SD HOT-SWAP TESTS FAILED WITH %0d ERRORS ===", total_errors);
        end
        $finish;
    end

endmodule
