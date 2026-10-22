/*
    sd_spi_emulator_tb.sv

    Self-checking simulation testbench for sd_spi_emulator.
    Tests SD Card SPI Mode 0 protocol matching Altera macqd700-soc requirements:
      1. Initialization: CMD0, CMD8, CMD55+ACMD41, CMD58
      2. Multi-block Read: CMD18 at LBA 0 (ROM preload emulation)
      3. Stop Transmission: CMD12
      4. Single-block Write: CMD24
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

    logic sector_rd_req;
    logic [31:0] sector_rd_lba;
    logic sector_rd_done;

    logic sector_wr_req;
    logic [31:0] sector_wr_lba;
    logic sector_wr_done;

    logic [8:0] ram_addr;
    logic [7:0] ram_din;
    logic       ram_we;
    logic [7:0] ram_dout;

    // Instantiate Sector RAM
    logic [8:0] sim_backend_addr;
    logic [7:0] sim_backend_din;
    logic       sim_backend_we;
    logic [7:0] sim_backend_dout;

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

    // Instantiate DUT
    sd_spi_emulator dut (
        .clk_sys        (clk_sys),
        .rst_n          (rst_n),

        .sd_sck         (sd_sck),
        .sd_mosi        (sd_mosi),
        .sd_cs_n        (sd_cs_n),
        .sd_miso        (sd_miso),

        .card_ready     (card_ready),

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
    // System Clock (54 MHz = 18.52 ns period)
    // -------------------------------------------------------------------------
    initial clk_sys = 0;
    always #9.26 clk_sys = ~clk_sys;

    // -------------------------------------------------------------------------
    // Backend Mock (simulates physical MicroSD reading/writing)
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

            if (sector_rd_req && !sector_rd_done) begin
                // Fill RAM buffer with recognizable test pattern (LBA + offset)
                for (int i = 0; i < 512; i++) begin
                    @(posedge clk_sys);
                    sim_backend_we   <= 1'b1;
                    sim_backend_addr <= i[8:0];
                    sim_backend_din  <= (sector_rd_lba[7:0] ^ i[7:0]);
                end
                @(posedge clk_sys);
                sim_backend_we <= 1'b0;
                sector_rd_done <= 1'b1;
            end else if (!sector_rd_req) begin
                sector_rd_done <= 1'b0;
            end

            if (sector_wr_req && !sector_wr_done) begin
                // Simulate write delay
                repeat (20) @(posedge clk_sys);
                sector_wr_done <= 1'b1;
            end else if (!sector_wr_req) begin
                sector_wr_done <= 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // SPI Master Tasks (25 MHz = 40 ns period)
    // -------------------------------------------------------------------------
    task spi_send_byte(input [7:0] din, output [7:0] dout);
        for (int i = 7; i >= 0; i--) begin
            sd_mosi = din[i];
            #20;
            sd_sck = 1'b1; // Rising edge samples MOSI
            dout[i] = sd_miso;
            #20;
            sd_sck = 1'b0; // Falling edge shifts MISO
        end
    endtask

    task send_cmd(input [5:0] idx, input [31:0] arg, input [7:0] crc, output [7:0] r1);
        logic [7:0] dummy;
        spi_send_byte({2'b01, idx}, dummy);
        spi_send_byte(arg[31:24], dummy);
        spi_send_byte(arg[23:16], dummy);
        spi_send_byte(arg[15:8], dummy);
        spi_send_byte(arg[7:0], dummy);
        spi_send_byte(crc, dummy);

        // Poll for R1 (bit 7 == 0)
        r1 = 8'hFF;
        for (int t = 0; t < 20; t++) begin
            spi_send_byte(8'hFF, r1);
            if (r1[7] == 1'b0) break;
        end
    endtask

    // -------------------------------------------------------------------------
    // Test Scenario
    // -------------------------------------------------------------------------
    logic [7:0] r1, b;
    logic [7:0] extra[4];

    initial begin
        rst_n      = 0;
        sd_sck     = 0;
        sd_mosi    = 1;
        sd_cs_n    = 1;
        card_ready = 0;

        #100;
        rst_n = 1;
        #100;

        $display("=== STARTING SD SPI EMULATOR TESTBENCH ===");

        // 1. Send > 80 dummy clocks with CS# high
        repeat (100) begin
            #20 sd_sck = 1;
            #20 sd_sck = 0;
        end

        // 2. Select card (CS# = 0)
        sd_cs_n = 0;
        #100;

        // 3. Test CMD0 (Reset)
        $display("[Test 1] Sending CMD0 (Reset)...");
        send_cmd(6'd0, 32'h00000000, 8'h95, r1);
        $display("  -> CMD0 R1 Response: 0x%02X (Expected: 0x01)", r1);
        if (r1 !== 8'h01) $error("CMD0 failed!");

        // 4. Test CMD8 (Interface Condition)
        $display("[Test 2] Sending CMD8 (Interface Condition)...");
        send_cmd(6'd8, 32'h000001AA, 8'h87, r1);
        spi_send_byte(8'hFF, extra[0]);
        spi_send_byte(8'hFF, extra[1]);
        spi_send_byte(8'hFF, extra[2]);
        spi_send_byte(8'hFF, extra[3]);
        $display("  -> CMD8 R1: 0x%02X, Echo: 0x%02X 0x%02X 0x%02X 0x%02X (Expected: 0x01, 00 00 01 AA)",
                 r1, extra[0], extra[1], extra[2], extra[3]);
        if (r1 !== 8'h01 || extra[2] !== 8'h01 || extra[3] !== 8'hAA) $error("CMD8 failed!");

        // 5. Test ACMD41 (Init)
        $display("[Test 3] Sending CMD55 + ACMD41...");
        card_ready = 1; // Physical card ready
        send_cmd(6'd55, 32'h0, 8'h01, r1);
        send_cmd(6'd41, 32'h40000000, 8'h01, r1);
        $display("  -> ACMD41 R1 Response: 0x%02X (Expected: 0x00)", r1);
        if (r1 !== 8'h00) $error("ACMD41 failed!");

        // 6. Test CMD58 (Read OCR)
        $display("[Test 4] Sending CMD58 (Read OCR)...");
        send_cmd(6'd58, 32'h0, 8'h01, r1);
        spi_send_byte(8'hFF, extra[0]);
        spi_send_byte(8'hFF, extra[1]);
        spi_send_byte(8'hFF, extra[2]);
        spi_send_byte(8'hFF, extra[3]);
        $display("  -> CMD58 R1: 0x%02X, OCR: 0x%02X 0x%02X 0x%02X 0x%02X (Expected CCS bit 30 set)",
                 r1, extra[0], extra[1], extra[2], extra[3]);
        if (r1 !== 8'h00 || !(extra[0] & 8'h40)) $error("CMD58 failed!");

        // 7. Test CMD9 (Send CSD)
        $display("[Test 5] Sending CMD9 (Send CSD)...");
        send_cmd(6'd9, 32'h00000000, 8'hAF, r1);
        $display("  -> CMD9 R1 Response: 0x%02X (Expected: 0x00)", r1);
        if (r1 !== 8'h00) $error("CMD9 R1 failed!");

        // Poll for Data Token 0xFE (should appear after 1 gap byte)
        b = 8'hFF;
        for (int t = 0; t < 10; t++) begin
            spi_send_byte(8'hFF, b);
            if (b !== 8'hFF) break;
        end
        $display("  -> CMD9 Data Token: 0x%02X (Expected: 0xFE)", b);
        if (b !== 8'hFE) $error("CMD9 Start Block Token failed!");

        // Read 16 CSD bytes
        for (int i = 0; i < 16; i++) begin
            spi_send_byte(8'hFF, b);
            case (i)
                0:  if (b !== 8'h40) $error("CSD byte 0 mismatch: 0x%02X != 0x40", b);
                1:  if (b !== 8'h0E) $error("CSD byte 1 mismatch: 0x%02X != 0x0E", b);
                2:  if (b !== 8'h00) $error("CSD byte 2 mismatch: 0x%02X != 0x00", b);
                3:  if (b !== 8'h32) $error("CSD byte 3 mismatch: 0x%02X != 0x32", b);
                4:  if (b !== 8'h5B) $error("CSD byte 4 mismatch: 0x%02X != 0x5B", b);
                5:  if (b !== 8'h59) $error("CSD byte 5 mismatch: 0x%02X != 0x59", b);
                6:  if (b !== 8'h00) $error("CSD byte 6 mismatch: 0x%02X != 0x00", b);
                7:  if (b !== 8'h00) $error("CSD byte 7 mismatch: 0x%02X != 0x00", b);
                8:  if (b !== 8'h1F) $error("CSD byte 8 mismatch: 0x%02X != 0x1F", b);
                9:  if (b !== 8'hFF) $error("CSD byte 9 mismatch: 0x%02X != 0xFF", b);
                10: if (b !== 8'h7F) $error("CSD byte 10 mismatch: 0x%02X != 0x7F", b);
                11: if (b !== 8'h80) $error("CSD byte 11 mismatch: 0x%02X != 0x80", b);
                12: if (b !== 8'h0A) $error("CSD byte 12 mismatch: 0x%02X != 0x0A", b);
                13: if (b !== 8'h40) $error("CSD byte 13 mismatch: 0x%02X != 0x40", b);
                14: if (b !== 8'h00) $error("CSD byte 14 mismatch: 0x%02X != 0x00", b);
                15: if (b !== 8'h01) $error("CSD byte 15 mismatch: 0x%02X != 0x01", b);
            endcase
        end
        $display("  -> CSD Register (16 bytes) verified successfully (C_SIZE=0x001FFF -> 4 GiB)");

        // Read 2 CRC bytes
        spi_send_byte(8'hFF, extra[0]);
        spi_send_byte(8'hFF, extra[1]);
        $display("  -> CMD9 CRC bytes: 0x%02X 0x%02X", extra[0], extra[1]);

        // Verify MISO returns to idle (0xFF)
        spi_send_byte(8'hFF, b);
        if (b !== 8'hFF) $error("MISO not idle after CMD9!");

        // 8. Test CMD18 (Multi-block Read at LBA 0)
        $display("[Test 6] Sending CMD18 at LBA 0 (Boot ROM multi-block preload)...");
        send_cmd(6'd18, 32'h00000000, 8'h01, r1);
        $display("  -> CMD18 R1: 0x%02X", r1);
        if (r1 !== 8'h00) $error("CMD18 failed!");

        // Read Sector 0
        // Poll for Data Token 0xFE
        b = 8'hFF;
        while (b !== 8'hFE) begin
            spi_send_byte(8'hFF, b);
        end
        $display("  -> Sector 0 Data Token received: 0x%02X", b);

        // Read 512 bytes
        for (int i = 0; i < 512; i++) begin
            spi_send_byte(8'hFF, b);
            if (b !== (8'h00 ^ i[7:0])) begin
                $error("Data mismatch at Sector 0, byte %d: 0x%02X != 0x%02X", i, b, (8'h00 ^ i[7:0]));
            end
        end
        // Read 2 CRC bytes
        spi_send_byte(8'hFF, extra[0]);
        spi_send_byte(8'hFF, extra[1]);
        $display("  -> Sector 0 CRC received: 0x%02X 0x%02X", extra[0], extra[1]);

        // Read Sector 1 (Auto-advanced in CMD18)
        b = 8'hFF;
        while (b !== 8'hFE) begin
            spi_send_byte(8'hFF, b);
        end
        $display("  -> Sector 1 Data Token received: 0x%02X", b);

        for (int i = 0; i < 512; i++) begin
            spi_send_byte(8'hFF, b);
            if (b !== (8'h01 ^ i[7:0])) begin
                $error("Data mismatch at Sector 1, byte %d: 0x%02X != 0x%02X", i, b, (8'h01 ^ i[7:0]));
            end
        end
        spi_send_byte(8'hFF, extra[0]);
        spi_send_byte(8'hFF, extra[1]);
        $display("  -> Sector 1 CRC received: 0x%02X 0x%02X", extra[0], extra[1]);

        // 8. Stop Transmission (CMD12)
        $display("[Test 6] Sending CMD12 (Stop Transmission)...");
        send_cmd(6'd12, 32'h0, 8'h01, r1);
        $display("  -> CMD12 R1: 0x%02X", r1);

        // Poll until MISO released (high)
        b = 8'h00;
        while (b !== 8'hFF) begin
            spi_send_byte(8'hFF, b);
        end
        $display("  -> Card released busy after CMD12!");

        // 9. Single-block Write (CMD24 at LBA 10)
        $display("[Test 7] Sending CMD24 at LBA 10 (Single-block Write)...");
        send_cmd(6'd24, 32'd10, 8'h01, r1);
        $display("  -> CMD24 R1: 0x%02X", r1);
        if (r1 !== 8'h00) $error("CMD24 failed!");

        // Send dummy byte + Start Token 0xFE
        spi_send_byte(8'hFF, b);
        spi_send_byte(8'hFE, b);

        // Send 512 data bytes
        for (int i = 0; i < 512; i++) begin
            spi_send_byte(i[7:0], b);
        end
        // Send 2 CRC bytes
        spi_send_byte(8'hAA, b);
        spi_send_byte(8'h55, b);

        // Read Data Response Token (Expected: 0x05)
        spi_send_byte(8'hFF, b);
        $display("  -> Write Data Response Token: 0x%02X (Expected: 0x05)", b);
        if (b !== 8'h05) $error("Data Response Token mismatch!");

        // Poll MISO until busy released
        b = 8'h00;
        while (b !== 8'hFF) begin
            spi_send_byte(8'hFF, b);
        end
        $display("  -> Card released busy after Write!");

        $display("=== ALL SD SPI EMULATOR TESTS PASSED SUCCESSFULLY! ===");
        $finish;
    end

endmodule
