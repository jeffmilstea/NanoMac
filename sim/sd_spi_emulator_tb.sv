/*
    sd_spi_emulator_tb.sv

    Comprehensive self-checking Verilator testbench for sd_spi_emulator:
      1. Init sequence: CMD0, CMD8, CMD55+ACMD41 (checks card_ready gating),
         CMD58, CMD9 (with CRC16-CCITT), CMD59 (CRC_ON_OFF)
      2. 2048-Sector CMD18 Stress Test:
         - Unique payload per sector, randomized backend latencies (0..long),
           asynchronous 27 MHz clk_sys vs 12.5 MHz / 25 MHz sd_sck
         - Verifies 0 byte mismatches, valid CRC16-CCITT on every block,
           clean CMD12 (stuff byte + R1 == 0x00)
      3. Dense 19-Sector CMD18 (8256 cnt=19) + 19x CMD18(cnt=1)+CMD12:
         - Matches exact Arria V sd_ctrl.v wire protocol (S_CMD_PRE_S 0xFF,
           CMD12 + 1 stuff byte + R1 poll)
         - Verifies 0 byte mismatches and R1 == 0x00 on 19/19 CMD12s
      4. Back-to-Back CMD18(8194, cnt=32 all-0x00) -> CMD12 -> 60 ns CS_N High
         -> CMD18(8288, cnt=2 'LK' HFS boot blocks):
         - Includes forced mid-prefetch CMD12 with swept backend latencies
         - Verifies 0x00..0x1FF of both blocks are 100% exact (zero 0x00 prefix)
      5. CMD24 Write + CMD17 Readback verification (verifies RAM address alignment
         and CRC16-CCITT on CMD17)
*/

`timescale 1ns/1ps

module sd_spi_emulator_tb;

    logic clk_sys;
    logic rst_n;

    logic sd_sck;
    logic sd_mosi;
    logic sd_cs_n;
    logic sd_miso;

    logic card_ready;
    logic cmd0_pulse;

    logic        sector_rd_req;
    logic [31:0] sector_rd_lba;
    logic        sector_rd_done;

    logic        sector_wr_req;
    logic [31:0] sector_wr_lba;
    logic        sector_wr_done;

    logic [8:0]  ram_addr;
    logic [7:0]  ram_din;
    logic        ram_we;
    logic [7:0]  ram_dout;

    // Backend Port A of Sector RAM
    logic [8:0]  sim_backend_addr;
    logic [7:0]  sim_backend_din;
    logic        sim_backend_we;
    logic [7:0]  sim_backend_dout;

    companion_sector_ram ram_inst (
        .clka   (clk_sys),
        .wea    (sim_backend_we),
        .addra  (sim_backend_addr),
        .dina   (sim_backend_din),
        .douta  (sim_backend_dout),

        .clkb   (sd_sck),
        .web    (ram_we),
        .addrb  (ram_addr),
        .dinb   (ram_din),
        .doutb  (ram_dout)
    );

    sd_spi_emulator dut (
        .clk_sys        (clk_sys),
        .rst_n          (rst_n),

        .sd_sck         (sd_sck),
        .sd_mosi        (sd_mosi),
        .sd_cs_n        (sd_cs_n),
        .sd_miso        (sd_miso),

        .card_ready     (card_ready),
        .cmd0_pulse     (cmd0_pulse),

        .sector_rd_req  (sector_rd_req),
        .sector_rd_lba  (sector_rd_lba),
        .sector_rd_done (sector_rd_done),

        .sector_wr_req  (sector_wr_req),
        .sector_wr_lba  (sector_wr_lba),
        .sector_wr_done (sector_wr_done),

        .ram_addr       (ram_addr),
        .ram_din        (ram_din),
        .ram_we         (ram_we),
        .ram_dout       (ram_dout)
    );

    // -------------------------------------------------------------------------
    // System Clock: 27 MHz (37.037 ns period -> half-period 18.518 ns)
    // -------------------------------------------------------------------------
    initial clk_sys = 1'b0;
    always #18.518 clk_sys = ~clk_sys;

    // SPI half-period in ns (20.0 ns = 25 MHz, 40.0 ns = 12.5 MHz)
    real spi_half_period_ns = 20.0;

    // -------------------------------------------------------------------------
    // Reference CRC16-CCITT (poly 0x1021, init 0x0000, MSB-first)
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

    // -------------------------------------------------------------------------
    // Deterministic Sector Payload Generator + Write Buffer for Readback
    // -------------------------------------------------------------------------
    int  payload_mode = 0; // 0: unique per sector, 1: 8194..8225=0x00 / 8288='LK'..
    int  backend_pre_delay = 0;   // clk_sys cycles before filling RAM
    int  backend_byte_stride = 1; // clk_sys cycles per byte write (simulates slow SD fill)
    int  backend_random_lat = 0;  // 1: randomize latency per sector
    int  rng_state = 32'h12345678;

    logic [7:0] written_sector [0:511];
    logic       use_written_lba = 1'b0;
    logic [31:0] written_lba = 32'd0;

    function automatic logic [7:0] expected_byte(input logic [31:0] lba, input int idx);
        if (use_written_lba && lba == written_lba) begin
            return written_sector[idx];
        end else if (payload_mode == 1) begin
            // Replicate Arria V 8194..8225 (all 0x00) -> 8288 ('LK' HFS boot block)
            if (lba >= 32'd8194 && lba <= 32'd8225) begin
                return 8'h00;
            end else if (lba == 32'd8288) begin
                if (idx == 0) return 8'h4C; // 'L'
                if (idx == 1) return 8'h4B; // 'K'
                return ((idx[7:0] * 8'd3) ^ 8'hA5) | 8'h01; // strictly non-zero
            end else begin
                return ((lba[7:0] ^ idx[7:0]) + lba[15:8] + 8'h5A);
            end
        end else begin
            // Unique payload per sector: combines lba[15:0] and idx[8:0]
            return (lba[7:0] ^ idx[7:0]) + (lba[15:8] * 8'd17) + (idx[8] ? 8'hA5 : 8'h3C);
        end
    endfunction

    // Track CMD0 pulse count
    int cmd0_pulse_cnt = 0;
    always @(posedge clk_sys) begin
        if (rst_n && cmd0_pulse) cmd0_pulse_cnt++;
    end

    // Track backend requests to ensure zero phantom/overlapping requests
    int backend_rd_count = 0;
    int backend_wr_count = 0;

    // -------------------------------------------------------------------------
    // Backend Mock (models companion_top.sv BE_* FSM + sd_card.v timing)
    // -------------------------------------------------------------------------
    always begin
        @(posedge clk_sys);
        if (!rst_n) begin
            sector_rd_done   <= 1'b0;
            sector_wr_done   <= 1'b0;
            sim_backend_we   <= 1'b0;
            sim_backend_addr <= 9'd0;
            sim_backend_din  <= 8'h00;
        end else begin
            sim_backend_we <= 1'b0;
            sector_rd_done <= 1'b0;
            sector_wr_done <= 1'b0;

            if (sector_rd_req) begin
                logic [31:0] latched_lba;
                int pre_dly;
                latched_lba = sector_rd_lba;
                backend_rd_count++;

                if (backend_random_lat) begin
                    rng_state = rng_state * 32'd1103515245 + 32'd12345;
                    case (rng_state[1:0])
                        2'd0: pre_dly = 0;
                        2'd1: pre_dly = 1;
                        2'd2: pre_dly = 50;
                        2'd3: pre_dly = 400;
                    endcase
                end else begin
                    pre_dly = backend_pre_delay;
                end

                repeat (pre_dly) @(posedge clk_sys);

                for (int i = 0; i < 512; i++) begin
                    @(posedge clk_sys);
                    sim_backend_we   <= 1'b1;
                    sim_backend_addr <= i[8:0];
                    sim_backend_din  <= expected_byte(latched_lba, i);
                    if (backend_byte_stride > 1) begin
                        @(posedge clk_sys);
                        sim_backend_we <= 1'b0;
                        repeat (backend_byte_stride - 2) @(posedge clk_sys);
                    end
                end
                @(posedge clk_sys);
                sim_backend_we <= 1'b0;
                sector_rd_done <= 1'b1;
                @(posedge clk_sys);
                sector_rd_done <= 1'b0;
                // Wait for emu to clear sector_rd_req (BE_RD_WAIT_CLR)
                while (sector_rd_req) @(posedge clk_sys);
            end

            if (sector_wr_req) begin
                logic [31:0] latched_lba;
                latched_lba = sector_wr_lba;
                backend_wr_count++;
                // Read back all 512 bytes from Port A of sector_dpram
                for (int i = 0; i < 512; i++) begin
                    sim_backend_addr <= i[8:0];
                    @(posedge clk_sys);
                    @(posedge clk_sys);
                    written_sector[i] = sim_backend_dout;
                end
                written_lba     = latched_lba;
                use_written_lba = 1'b1;
                repeat (10) @(posedge clk_sys);
                sector_wr_done <= 1'b1;
                @(posedge clk_sys);
                sector_wr_done <= 1'b0;
                while (sector_wr_req) @(posedge clk_sys);
            end
        end
    end

    // -------------------------------------------------------------------------
    // SPI Master Tasks (Mode 0, configurable SCK frequency)
    // -------------------------------------------------------------------------
    task automatic spi_send_byte(input logic [7:0] din, output logic [7:0] dout);
        for (int i = 7; i >= 0; i--) begin
            sd_mosi = din[i];
            #(spi_half_period_ns);
            sd_sck = 1'b1; // Rising edge samples MOSI & MISO
            dout[i] = sd_miso;
            #(spi_half_period_ns);
            sd_sck = 1'b0; // Falling edge shifts next MISO
        end
    endtask

    // Standard command (sends 1 dummy 0xFF S_CMD_PRE_S byte when pre_dummy=1)
    task automatic send_cmd(
        input  logic [5:0]  idx,
        input  logic [31:0] arg,
        input  logic [7:0]  crc,
        input  bit          pre_dummy,
        output logic [7:0]  r1
    );
        logic [7:0] dummy;
        if (pre_dummy) spi_send_byte(8'hFF, dummy);
        spi_send_byte({2'b01, idx}, dummy);
        spi_send_byte(arg[31:24], dummy);
        spi_send_byte(arg[23:16], dummy);
        spi_send_byte(arg[15:8], dummy);
        spi_send_byte(arg[7:0], dummy);
        spi_send_byte(crc, dummy);

        // CMD12 has 1 explicit stuff byte discarded by Arria V sd_ctrl.v
        if (idx == 6'd12) begin
            spi_send_byte(8'hFF, dummy);
        end

        // Poll up to 16 bytes for R1 (first byte with bit 7 == 0)
        r1 = 8'hFF;
        for (int t = 0; t < 16; t++) begin
            spi_send_byte(8'hFF, r1);
            if (r1[7] == 1'b0) break;
        end
    endtask

    // Read one 512-byte block, verify every byte AND CRC16-CCITT
    task automatic read_and_verify_block(
        input  logic [31:0] lba,
        inout  int          err_cnt
    );
        logic [7:0]  b, crc_hi, crc_lo;
        logic [15:0] exp_crc, got_crc;
        int          poll_cnt;

        // Poll for 0xFE start token
        b = 8'hFF;
        poll_cnt = 0;
        while (b !== 8'hFE) begin
            spi_send_byte(8'hFF, b);
            poll_cnt++;
            if (b !== 8'hFF && b !== 8'hFE) begin
                $error("Unexpected token 0x%02X while polling for 0xFE at LBA %0d", b, lba);
                err_cnt++;
                return;
            end
            if (poll_cnt > 50000) begin
                $error("Timeout waiting for 0xFE token at LBA %0d", lba);
                err_cnt++;
                return;
            end
        end

        // Stream 512 data bytes and compute CRC16-CCITT
        exp_crc = 16'h0000;
        for (int i = 0; i < 512; i++) begin
            logic [7:0] exp_b;
            spi_send_byte(8'hFF, b);
            exp_b   = expected_byte(lba, i);
            exp_crc = calc_crc16_byte(exp_crc, exp_b);
            if (b !== exp_b) begin
                if (err_cnt < 10)
                    $error("Data mismatch LBA %0d byte 0x%03X: got 0x%02X, exp 0x%02X", lba, i, b, exp_b);
                err_cnt++;
            end
        end

        // Read and verify 2 CRC16-CCITT bytes
        spi_send_byte(8'hFF, crc_hi);
        spi_send_byte(8'hFF, crc_lo);
        got_crc = {crc_hi, crc_lo};
        if (got_crc !== exp_crc) begin
            $error("CRC16 mismatch at LBA %0d: got 0x%04X, exp 0x%04X", lba, got_crc, exp_crc);
            err_cnt++;
        end
    endtask

    // -------------------------------------------------------------------------
    // Main Test Suite
    // -------------------------------------------------------------------------
    int total_errors = 0;

    initial begin
        logic [7:0]  r1, b;
        logic [7:0]  extra[4];
        logic [15:0] csd_crc, got_crc;
        int          err_cnt;

        rst_n      = 1'b0;
        sd_sck     = 1'b0;
        sd_mosi    = 1'b1;
        sd_cs_n    = 1'b1;
        card_ready = 1'b0;

        #200;
        rst_n = 1'b1;
        #200;

        $display("=== STARTING COMPREHENSIVE SD SPI EMULATOR TESTBENCH ===");

        // ---------------------------------------------------------------------
        // Test 1: Init Sequence (CMD0, CMD8, ACMD41 gating, CMD58, CMD9+CRC16, CMD59)
        // ---------------------------------------------------------------------
        $display("[Test 1] Init Sequence + CMD59 + CMD9 CRC16-CCITT...");
        repeat (80) begin
            #20 sd_sck = 1'b1;
            #20 sd_sck = 1'b0;
        end

        sd_cs_n = 1'b0;
        #100;

        send_cmd(6'd0, 32'h0, 8'h95, 1'b1, r1);
        if (r1 !== 8'h01) begin $error("CMD0 R1=0x%02X != 0x01", r1); total_errors++; end
        #200;
        if (cmd0_pulse_cnt < 1) begin $error("cmd0_pulse did not fire on CMD0!"); total_errors++; end

        send_cmd(6'd8, 32'h000001AA, 8'h87, 1'b1, r1);
        for (int i = 0; i < 4; i++) spi_send_byte(8'hFF, extra[i]);
        if (r1 !== 8'h01 || extra[2] !== 8'h01 || extra[3] !== 8'hAA) begin
            $error("CMD8 failed!"); total_errors++;
        end

        // ACMD41 while card_ready == 0 MUST return 0x01
        send_cmd(6'd55, 32'h0, 8'h01, 1'b1, r1);
        send_cmd(6'd41, 32'h40000000, 8'h01, 1'b1, r1);
        if (r1 !== 8'h01) begin $error("ACMD41 should be 0x01 when card_ready=0, got 0x%02X", r1); total_errors++; end

        // Now assert card_ready = 1 -> ACMD41 must return 0x00
        card_ready = 1'b1;
        send_cmd(6'd55, 32'h0, 8'h01, 1'b1, r1);
        send_cmd(6'd41, 32'h40000000, 8'h01, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("ACMD41 should be 0x00 when card_ready=1, got 0x%02X", r1); total_errors++; end

        // CMD58 (OCR with CCS bit 30 set)
        send_cmd(6'd58, 32'h0, 8'h01, 1'b1, r1);
        for (int i = 0; i < 4; i++) spi_send_byte(8'hFF, extra[i]);
        if (r1 !== 8'h00 || !(extra[0] & 8'h40)) begin $error("CMD58 failed!"); total_errors++; end

        // CMD59 (CRC_ON_OFF, arg = 1)
        send_cmd(6'd59, 32'h00000001, 8'h83, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("CMD59 R1=0x%02X != 0x00", r1); total_errors++; end

        // CMD9 (SEND_CSD + CRC16-CCITT verification)
        send_cmd(6'd9, 32'h0, 8'hAF, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("CMD9 R1 failed!"); total_errors++; end
        b = 8'hFF;
        for (int t = 0; t < 10; t++) begin
            spi_send_byte(8'hFF, b);
            if (b !== 8'hFF) break;
        end
        if (b !== 8'hFE) begin $error("CMD9 token failed: 0x%02X", b); total_errors++; end
        csd_crc = 16'h0000;
        for (int i = 0; i < 16; i++) begin
            spi_send_byte(8'hFF, b);
            csd_crc = calc_crc16_byte(csd_crc, b);
        end
        spi_send_byte(8'hFF, extra[0]);
        spi_send_byte(8'hFF, extra[1]);
        got_crc = {extra[0], extra[1]};
        if (got_crc !== csd_crc) begin
            $error("CMD9 CRC16 mismatch: got 0x%04X, exp 0x%04X", got_crc, csd_crc);
            total_errors++;
        end
        sd_cs_n = 1'b1;
        #100;
        $display("  -> Test 1 PASSED (CMD0/8/55/41/58/59/9 + CRC16=0x%04X)", got_crc);

        // ---------------------------------------------------------------------
        // Test 2: 2048-Sector CMD18 Stress Test (1 MiB ROM Preload)
        //         Randomized latencies + 25 MHz / 12.5 MHz async SCK
        // ---------------------------------------------------------------------
        $display("[Test 2] 2048-Sector CMD18 Stress Test (randomized latencies, 25 MHz SCK)...");
        payload_mode        = 0;
        backend_random_lat  = 1;
        backend_byte_stride = 1;
        spi_half_period_ns  = 20.0; // 25 MHz
        err_cnt             = 0;

        sd_cs_n = 1'b0;
        send_cmd(6'd18, 32'd0, 8'h01, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("Test 2 CMD18 R1=0x%02X", r1); err_cnt++; end

        for (int s = 0; s < 2048; s++) begin
            // Switch between 25 MHz and 12.5 MHz partway through
            if (s == 1024) spi_half_period_ns = 40.0;
            read_and_verify_block(s[31:0], err_cnt);
        end

        send_cmd(6'd12, 32'd0, 8'h61, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("Test 2 CMD12 R1=0x%02X != 0x00", r1); err_cnt++; end
        spi_send_byte(8'hFF, b);
        if (b !== 8'hFF) begin $error("Test 2 CMD12 busy not released: 0x%02X", b); err_cnt++; end
        sd_cs_n = 1'b1;
        #100;
        total_errors += err_cnt;
        $display("  -> Test 2 %s (2048 sectors, %0d errors)", err_cnt == 0 ? "PASSED" : "FAILED", err_cnt);

        // ---------------------------------------------------------------------
        // Test 3: 19-Sector Dense CMD18 (8256 cnt=19) + 19x CMD18(cnt=1)+CMD12
        // ---------------------------------------------------------------------
        $display("[Test 3] Dense 19-Sector CMD18 (8256 cnt=19) + 19x CMD18(cnt=1)+CMD12...");
        payload_mode        = 0;
        backend_random_lat  = 1;
        backend_byte_stride = 1;
        spi_half_period_ns  = 40.0; // 12.5 MHz (exact Arria V speed)
        err_cnt             = 0;

        // 3A: 8256 cnt=19
        sd_cs_n = 1'b0;
        send_cmd(6'd18, 32'd8256, 8'h01, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("Test 3A CMD18 R1=0x%02X", r1); err_cnt++; end
        for (int s = 0; s < 19; s++) begin
            read_and_verify_block(32'd8256 + s[31:0], err_cnt);
        end
        send_cmd(6'd12, 32'd0, 8'h61, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("Test 3A CMD12 R1=0x%02X != 0x00", r1); err_cnt++; end
        sd_cs_n = 1'b1;
        #100;

        // 3B: 19x sequential CMD18(cnt=1) + CMD12 (checks zero R1 data leakage)
        for (int s = 0; s < 19; s++) begin
            sd_cs_n = 1'b0;
            send_cmd(6'd18, 32'd8256 + s[31:0], 8'h01, 1'b1, r1);
            if (r1 !== 8'h00) begin $error("Test 3B[%0d] CMD18 R1=0x%02X", s, r1); err_cnt++; end
            read_and_verify_block(32'd8256 + s[31:0], err_cnt);
            send_cmd(6'd12, 32'd0, 8'h61, 1'b1, r1);
            if (r1 !== 8'h00) begin
                $error("Test 3B[%0d] CMD12 R1 LEAKAGE: 0x%02X != 0x00", s, r1);
                err_cnt++;
            end
            sd_cs_n = 1'b1;
            #60; // Tight 60 ns CS_N high gap
        end
        total_errors += err_cnt;
        $display("  -> Test 3 %s (8256x19 + 19x cnt=1, %0d errors)", err_cnt == 0 ? "PASSED" : "FAILED", err_cnt);

        // ---------------------------------------------------------------------
        // Test 4: Back-to-Back CMD18(8194, cnt=32 all-0x00) -> CMD12 -> 60 ns CS_N High
        //         -> CMD18(8288, cnt=2 'LK'), including FORCED mid-prefetch CMD12!
        // ---------------------------------------------------------------------
        $display("[Test 4] Back-to-Back CMD18(32) -> CMD12 (mid-prefetch) -> 60 ns CS_N -> CMD18(2)...");
        payload_mode       = 1;
        backend_random_lat = 0;
        spi_half_period_ns = 40.0; // 12.5 MHz
        err_cnt            = 0;

        for (int sweep = 0; sweep < 4; sweep++) begin
            // Sweep backend latencies across the CMD12 boundary
            case (sweep)
                0: begin backend_pre_delay = 0;   backend_byte_stride = 1; end
                1: begin backend_pre_delay = 50;  backend_byte_stride = 2; end
                2: begin backend_pre_delay = 200; backend_byte_stride = 3; end
                3: begin backend_pre_delay = 500; backend_byte_stride = 1; end
            endcase

            // 1. CMD18(8194, cnt=32) where sectors 8194..8225 are 100% 0x00
            sd_cs_n = 1'b0;
            send_cmd(6'd18, 32'd8194, 8'h01, 1'b1, r1);
            if (r1 !== 8'h00) begin $error("Test 4[%0d] CMD18(32) R1=0x%02X", sweep, r1); err_cnt++; end
            for (int s = 0; s < 32; s++) begin
                read_and_verify_block(32'd8194 + s[31:0], err_cnt);
            end

            // Force CMD12 to land mid-prefetch on sweeps 1..3 by sending 3 dummy 0xFF
            // bytes after block 31's CRC2 so emulator launches prefetch of sector 8226!
            if (sweep >= 1) begin
                spi_send_byte(8'hFF, b);
                spi_send_byte(8'hFF, b);
                spi_send_byte(8'hFF, b);
            end

            send_cmd(6'd12, 32'd0, 8'h61, (sweep == 0), r1);
            if (r1 !== 8'h00) begin $error("Test 4[%0d] CMD12 R1=0x%02X != 0x00", sweep, r1); err_cnt++; end

            // Release CS_N for ONLY 60 ns (< 2 cycles of 27 MHz clk_sys!)
            sd_cs_n = 1'b1;
            #60;

            // Immediately issue CMD18(8288, cnt=2) ('LK' HFS Boot Blocks)
            sd_cs_n = 1'b0;
            send_cmd(6'd18, 32'd8288, 8'h01, 1'b1, r1);
            if (r1 !== 8'h00) begin $error("Test 4[%0d] CMD18(2) R1=0x%02X", sweep, r1); err_cnt++; end
            read_and_verify_block(32'd8288, err_cnt);
            read_and_verify_block(32'd8289, err_cnt);
            send_cmd(6'd12, 32'd0, 8'h61, 1'b1, r1);
            if (r1 !== 8'h00) begin $error("Test 4[%0d] final CMD12 R1=0x%02X", sweep, r1); err_cnt++; end
            sd_cs_n = 1'b1;
            #100;
        end
        total_errors += err_cnt;
        $display("  -> Test 4 %s (4 latency sweeps x 60 ns CS_N gap, %0d errors)", err_cnt == 0 ? "PASSED" : "FAILED", err_cnt);

        // ---------------------------------------------------------------------
        // Test 5: CMD24 Write + CMD17 Readback Verification
        // ---------------------------------------------------------------------
        $display("[Test 5] CMD24 Write + CMD17 Readback Verification...");
        payload_mode        = 0;
        backend_random_lat  = 0;
        backend_pre_delay   = 10;
        backend_byte_stride = 1;
        err_cnt             = 0;

        sd_cs_n = 1'b0;
        send_cmd(6'd24, 32'd42, 8'h01, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("CMD24 R1=0x%02X", r1); err_cnt++; end
        spi_send_byte(8'hFF, b);
        spi_send_byte(8'hFE, b);
        for (int i = 0; i < 512; i++) begin
            spi_send_byte((i[7:0] ^ 8'h5A) + 8'h11, b);
        end
        spi_send_byte(8'hAA, b);
        spi_send_byte(8'h55, b);
        spi_send_byte(8'hFF, b);
        if (b !== 8'h05) begin $error("CMD24 data resp token=0x%02X != 0x05", b); err_cnt++; end
        b = 8'h00;
        while (b !== 8'hFF) spi_send_byte(8'hFF, b);
        sd_cs_n = 1'b1;
        #60;

        // Verify written_sector captured exact bytes 0..511 (no off-by-1!)
        for (int i = 0; i < 512; i++) begin
            logic [7:0] exp_w;
            exp_w = (i[7:0] ^ 8'h5A) + 8'h11;
            if (written_sector[i] !== exp_w) begin
                if (err_cnt < 10)
                    $error("CMD24 RAM write mismatch at idx %0d: got 0x%02X, exp 0x%02X", i, written_sector[i], exp_w);
                err_cnt++;
            end
        end

        // Now read back LBA 42 via CMD17 and check CRC16-CCITT
        sd_cs_n = 1'b0;
        send_cmd(6'd17, 32'd42, 8'h01, 1'b1, r1);
        if (r1 !== 8'h00) begin $error("CMD17 R1=0x%02X", r1); err_cnt++; end
        read_and_verify_block(32'd42, err_cnt);
        sd_cs_n = 1'b1;
        #100;
        total_errors += err_cnt;
        $display("  -> Test 5 %s (CMD24 write + CMD17 readback, %0d errors)", err_cnt == 0 ? "PASSED" : "FAILED", err_cnt);

        if (total_errors == 0) begin
            $display("=== ALL SD SPI EMULATOR STRESS TESTS PASSED (0 ERRORS) ===");
        end else begin
            $fatal(1, "=== SD SPI EMULATOR TESTS FAILED WITH %0d ERRORS ===", total_errors);
        end
        $finish;
    end

endmodule
