/*
    hid_uart_tb.sv

    Self-checking end-to-end Verilator testbench for:
      - src/companion/hid.v (BL616 MCU HID command decoder)
      - src/companion/usb_to_adb_keymap.sv (USB -> ADB keycode mapper)
      - src/companion/hid_uart_tx.sv (115200 8-N-1 3-byte UART packetizer)

    Covers every row of Section 5.1 in companion_hid_fix_requirements.md:
      - Motion in all 4 directions (+X, -X, +Y, -Y) with button UP (0x02)
      - Standalone left button press/release (0x03)
      - Click-and-drag with left button held (0x82)
      - Simultaneous press+move (atomic 0x82) and release+move (atomic 0x02)
      - Stationary / repeated zero-delta silence (no idle spam)
      - Keyboard 'A' make (01 00 00) and break (01 80 00) regression
      - Contiguous 3-byte framing (< 0.5 ms inter-byte gap at 27 MHz / 115200 baud)
*/

`timescale 1ns/1ps

module hid_uart_tb;

    // Exact hardware parameters: 27 MHz clock, 115200 baud
    localparam int CLK_FREQ   = 27_000_000;
    localparam int BAUD_RATE  = 115_200;
    localparam int BIT_TICKS  = CLK_FREQ / BAUD_RATE; // 234 clocks (~8.667 us/bit)
    localparam realtime CLK_PERIOD_NS = 1_000_000_000.0 / CLK_FREQ; // ~37.037 ns
    localparam realtime BIT_TIME_NS   = BIT_TICKS * CLK_PERIOD_NS;

    logic clk;
    logic rst_n;

    // MCU -> hid.v interface
    logic       data_in_strobe;
    logic       data_in_start;
    logic [7:0] data_in;
    wire  [7:0] data_out;

    // hid.v -> keymap & hid_uart_tx
    wire        adb_kbd_valid;
    wire        adb_kbd_break;
    wire  [6:0] adb_kbd_usb_code;
    wire        adb_mouse_btn_valid;
    wire        adb_mouse_btn_state;
    wire        adb_mouse_move_valid;
    wire  [7:0] adb_mouse_dx;
    wire  [7:0] adb_mouse_dy;

    hid hid_dut (
        .clk                 (clk),
        .reset               (!rst_n),
        .data_in_strobe      (data_in_strobe),
        .data_in_start       (data_in_start),
        .data_in             (data_in),
        .data_out            (data_out),
        .db9_port            (6'd0),
        .irq                 (),
        .iack                (1'b0),
        .mouse               (),
        .kbd_strobe          (),
        .kbd_data            (),
        .joystick0           (),
        .joystick1           (),
        .adb_kbd_valid       (adb_kbd_valid),
        .adb_kbd_break       (adb_kbd_break),
        .adb_kbd_usb_code    (adb_kbd_usb_code),
        .adb_mouse_btn_valid (adb_mouse_btn_valid),
        .adb_mouse_btn_state (adb_mouse_btn_state),
        .adb_mouse_move_valid(adb_mouse_move_valid),
        .adb_mouse_dx        (adb_mouse_dx),
        .adb_mouse_dy        (adb_mouse_dy)
    );

    wire [6:0] adb_keycode;
    usb_to_adb_keymap keymap_dut (
        .code(adb_kbd_usb_code),
        .adb (adb_keycode)
    );

    wire uart_tx;
    wire tx_busy;

    hid_uart_tx #(
        .CLK_FREQ_HZ(CLK_FREQ),
        .BAUD_RATE  (BAUD_RATE)
    ) uart_dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .kbd_valid       (adb_kbd_valid),
        .kbd_break       (adb_kbd_break),
        .kbd_adb_code    (adb_keycode),
        .mouse_btn_valid (adb_mouse_btn_valid),
        .mouse_btn_state (adb_mouse_btn_state),
        .mouse_move_valid(adb_mouse_move_valid),
        .mouse_dx        (adb_mouse_dx),
        .mouse_dy        (adb_mouse_dy),
        .uart_tx         (uart_tx),
        .tx_busy         (tx_busy)
    );

    // 27 MHz clock
    initial clk = 1'b0;
    always #(CLK_PERIOD_NS / 2.0) clk = ~clk;

    int err_cnt = 0;

    // -------------------------------------------------------------------------
    // MCU SPI byte-strobe helper tasks
    // -------------------------------------------------------------------------
    task automatic send_mcu_byte(input logic is_start, input logic [7:0] val);
        @(posedge clk);
        data_in_start  <= is_start;
        data_in        <= val;
        data_in_strobe <= 1'b1;
        @(posedge clk);
        data_in_strobe <= 1'b0;
        data_in_start  <= 1'b0;
        // Realistic inter-byte MCU SPI gap (~20 system clocks)
        repeat (20) @(posedge clk);
    endtask

    task automatic send_mouse_report(
        input logic [7:0] btns,
        input logic [7:0] dx,
        input logic [7:0] dy
    );
        send_mcu_byte(1'b1, 8'd2); // CMD 2: mouse data
        send_mcu_byte(1'b0, btns); // state 0: button bitmask
        send_mcu_byte(1'b0, dx);   // state 1: signed dx
        send_mcu_byte(1'b0, dy);   // state 2: signed dy
    endtask

    task automatic send_kbd_event(input logic is_break, input logic [6:0] usb_code);
        send_mcu_byte(1'b1, 8'd1);                    // CMD 1: keyboard data
        send_mcu_byte(1'b0, {is_break, usb_code});    // state 0: {break, usb_code}
    endtask

    // -------------------------------------------------------------------------
    // UART 8-N-1 receiver with inter-byte gap timing measurement
    // -------------------------------------------------------------------------
    task automatic rx_uart_byte(
        output logic [7:0] byte_out,
        output realtime    start_edge_ns,
        output realtime    stop_end_ns
    );
        @(negedge uart_tx);
        start_edge_ns = $realtime;
        #(BIT_TIME_NS / 2.0); // Center of start bit
        if (uart_tx !== 1'b0) begin
            $display("FAIL: Start bit not 0!");
            err_cnt++;
        end
        for (int i = 0; i < 8; i++) begin
            #(BIT_TIME_NS);
            byte_out[i] = uart_tx;
        end
        #(BIT_TIME_NS); // Center of stop bit
        if (uart_tx !== 1'b1) begin
            $display("FAIL: Stop bit not 1 (framing error)!");
            err_cnt++;
        end
        #(BIT_TIME_NS / 2.0); // End of stop bit
        stop_end_ns = $realtime;
    endtask

    task automatic expect_packet(
        input string      label,
        input logic [7:0] exp0,
        input logic [7:0] exp1,
        input logic [7:0] exp2
    );
        logic [7:0] b0, b1, b2;
        realtime s0, e0, s1, e1, s2, e2;
        realtime gap01_us, gap12_us;

        rx_uart_byte(b0, s0, e0);
        rx_uart_byte(b1, s1, e1);
        rx_uart_byte(b2, s2, e2);

        gap01_us = (s1 - e0) / 1000.0;
        gap12_us = (s2 - e1) / 1000.0;

        if (b0 !== exp0 || b1 !== exp1 || b2 !== exp2) begin
            $display("FAIL [%s]: got [%02X %02X %02X], expected [%02X %02X %02X]",
                     label, b0, b1, b2, exp0, exp1, exp2);
            err_cnt++;
        end else if (gap01_us >= 500.0 || gap12_us >= 500.0) begin
            $display("FAIL [%s]: inter-byte gap too large (gap01=%.2f us, gap12=%.2f us, limit 500 us)",
                     label, gap01_us, gap12_us);
            err_cnt++;
        end else begin
            $display("PASS [%s]: [%02X %02X %02X] (gaps: %.2f us, %.2f us)",
                     label, b0, b1, b2, gap01_us, gap12_us);
        end
    endtask

    task automatic expect_silence(input string label, input int wait_us);
        int cycles = (wait_us * (CLK_FREQ / 1_000_000));
        logic saw_tx = 1'b0;
        for (int i = 0; i < cycles; i++) begin
            @(posedge clk);
            if (uart_tx !== 1'b1 || tx_busy) begin
                saw_tx = 1'b1;
            end
        end
        if (saw_tx) begin
            $display("FAIL [%s]: unexpected UART activity during silent window!", label);
            err_cnt++;
        end else begin
            $display("PASS [%s]: silence verified for %0d us", label, wait_us);
        end
    endtask

    // Watchdog timeout
    initial begin
        #50_000_000; // 50 ms sim time
        $display("FAIL: Global simulation watchdog timeout!");
        $fatal(1);
    end

    // -------------------------------------------------------------------------
    // Main Test Sequence (all rows of Section 5.1 + simultaneous edge cases)
    // -------------------------------------------------------------------------
    initial begin
        rst_n          = 1'b0;
        data_in_strobe = 1'b0;
        data_in_start  = 1'b0;
        data_in        = 8'h00;

        repeat (20) @(posedge clk);
        rst_n = 1'b1;
        repeat (20) @(posedge clk);

        $display("=== STARTING HID UART END-TO-END TESTBENCH (27 MHz, 115200 8-N-1) ===");

        // 1. Move right (+5 px), button UP -> 02 05 00
        fork
            send_mouse_report(8'h00, 8'd5, 8'd0);
            expect_packet("Move right +5 (UP)", 8'h02, 8'h05, 8'h00);
        join

        // 2. Move left (-5 px), button UP -> 02 FB 00
        fork
            send_mouse_report(8'h00, -8'd5, 8'd0);
            expect_packet("Move left -5 (UP)", 8'h02, 8'hFB, 8'h00);
        join

        // 3. Move down (+4 px), button UP -> 02 00 04
        fork
            send_mouse_report(8'h00, 8'd0, 8'd4);
            expect_packet("Move down +4 (UP)", 8'h02, 8'h00, 8'h04);
        join

        // 4. Move up (-4 px), button UP -> 02 00 FC
        fork
            send_mouse_report(8'h00, 8'd0, -8'd4);
            expect_packet("Move up -4 (UP)", 8'h02, 8'h00, 8'hFC);
        join

        // 5. Stationary (UP, dx=0, dy=0) -> silence
        send_mouse_report(8'h00, 8'd0, 8'd0);
        expect_silence("Stationary UP", 400);

        // 6. Left button press (stationary) -> 03 01 00
        fork
            send_mouse_report(8'h01, 8'd0, 8'd0);
            expect_packet("Left button press", 8'h03, 8'h01, 8'h00);
        join

        // 7. Stationary while button held (DOWN, dx=0, dy=0) -> silence
        send_mouse_report(8'h01, 8'd0, 8'd0);
        expect_silence("Stationary DOWN", 400);

        // 8. Drag (+5 X, -3 Y) with left button held -> 82 05 FD
        fork
            send_mouse_report(8'h01, 8'd5, -8'd3);
            expect_packet("Drag +5,-3 (DOWN)", 8'h82, 8'h05, 8'hFD);
        join

        // 9. Second consecutive drag (-2 X, +6 Y) still held -> 82 FE 06
        fork
            send_mouse_report(8'h01, -8'd2, 8'd6);
            expect_packet("Drag -2,+6 (DOWN)", 8'h82, 8'hFE, 8'h06);
        join

        // 10. Left button release (stationary) -> 03 00 00
        fork
            send_mouse_report(8'h00, 8'd0, 8'd0);
            expect_packet("Left button release", 8'h03, 8'h00, 8'h00);
        join

        // 11. Simultaneous button press + move (+5 X, -3 Y) -> single atomic 82 05 FD
        fork
            send_mouse_report(8'h01, 8'd5, -8'd3);
            expect_packet("Simultaneous press+move", 8'h82, 8'h05, 8'hFD);
        join
        expect_silence("No extra pkt after press+move", 350);

        // 12. Subsequent drag move confirms cur_mouse_btn latched to 1 -> 82 01 02
        fork
            send_mouse_report(8'h01, 8'd1, 8'd2);
            expect_packet("Post press+move drag", 8'h82, 8'h01, 8'h02);
        join

        // 13. Simultaneous button release + move (-1 X, +1 Y) -> single atomic 02 FF 01
        fork
            send_mouse_report(8'h00, -8'd1, 8'd1);
            expect_packet("Simultaneous release+move", 8'h02, 8'hFF, 8'h01);
        join
        expect_silence("No extra pkt after release+move", 350);

        // 14. Subsequent move confirms cur_mouse_btn latched to 0 -> 02 03 00
        fork
            send_mouse_report(8'h00, 8'd3, 8'd0);
            expect_packet("Post release+move UP", 8'h02, 8'h03, 8'h00);
        join

        // 15. Keyboard 'A' press (USB 0x04 -> ADB 0x00) -> 01 00 00
        fork
            send_kbd_event(1'b0, 7'h04);
            expect_packet("Key 'A' Make", 8'h01, 8'h00, 8'h00);
        join

        // 16. Keyboard 'A' release (USB 0x04 -> ADB 0x00, break=1) -> 01 80 00
        fork
            send_kbd_event(1'b1, 7'h04);
            expect_packet("Key 'A' Break", 8'h01, 8'h80, 8'h00);
        join

        if (err_cnt == 0) begin
            $display("=== ALL HID UART TESTS PASSED (0 errors) ===");
        end else begin
            $display("=== HID UART TESTS FAILED (%0d errors) ===", err_cnt);
            $fatal(1);
        end
        $finish;
    end

endmodule
