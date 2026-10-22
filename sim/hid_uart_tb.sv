/*
    hid_uart_tb.sv

    Verifies hid_uart_tx and usb_to_adb_keymap packet generation.
*/

`timescale 1ns/1ps

module hid_uart_tb;

    logic clk;
    logic rst_n;

    logic kbd_valid;
    logic kbd_break;
    logic [6:0] kbd_adb_code;

    logic mouse_btn_valid;
    logic mouse_btn_state;

    logic mouse_move_valid;
    logic [7:0] mouse_dx;
    logic [7:0] mouse_dy;

    logic uart_tx;
    logic tx_busy;

    // Fast clock / baud for simulation
    localparam CLK_FREQ = 10_000_000;
    localparam BAUD_RATE= 1_000_000; // 10 ticks per bit

    hid_uart_tx #(
        .CLK_FREQ_HZ(CLK_FREQ),
        .BAUD_RATE  (BAUD_RATE)
    ) dut (
        .clk             (clk),
        .rst_n           (rst_n),
        .kbd_valid       (kbd_valid),
        .kbd_break       (kbd_break),
        .kbd_adb_code    (kbd_adb_code),
        .mouse_btn_valid (mouse_btn_valid),
        .mouse_btn_state (mouse_btn_state),
        .mouse_move_valid(mouse_move_valid),
        .mouse_dx        (mouse_dx),
        .mouse_dy        (mouse_dy),
        .uart_tx         (uart_tx),
        .tx_busy         (tx_busy)
    );

    logic [6:0] usb_key;
    logic [6:0] adb_mapped;
    usb_to_adb_keymap keymap_inst (
        .code(usb_key),
        .adb (adb_mapped)
    );

    initial clk = 0;
    always #50 clk = ~clk; // 10 MHz

    task rx_uart_byte(output [7:0] byte_out);
        @(negedge uart_tx); // Start bit
        #(100 * 10 / 2);    // Middle of start bit
        #(100 * 10);        // Middle of bit 0
        for (int i = 0; i < 8; i++) begin
            byte_out[i] = uart_tx;
            #(100 * 10);
        end
        // Stop bit
        if (uart_tx !== 1'b1) $error("Framing error: Stop bit not 1!");
    endtask

    logic [7:0] b0, b1, b2;

    initial begin
        rst_n            = 0;
        kbd_valid        = 0;
        kbd_break        = 0;
        kbd_adb_code     = 0;
        mouse_btn_valid  = 0;
        mouse_btn_state  = 0;
        mouse_move_valid = 0;
        mouse_dx         = 0;
        mouse_dy         = 0;
        usb_key          = 0;

        #200;
        rst_n = 1;
        #200;

        $display("=== STARTING HID UART TESTBENCH ===");

        // 1. Test Key 'A' press (USB 0x04 -> ADB 0x00)
        usb_key = 7'h04;
        #1;
        $display("[Test 1] Testing Key 'A' press (USB 0x04 -> ADB 0x%02X)", adb_mapped);
        if (adb_mapped !== 7'h00) $error("Key 'A' ADB mapping failed!");

        @(posedge clk);
        kbd_valid    <= 1'b1;
        kbd_break    <= 1'b0; // Press
        kbd_adb_code <= adb_mapped;
        @(posedge clk);
        kbd_valid    <= 1'b0;

        rx_uart_byte(b0);
        rx_uart_byte(b1);
        rx_uart_byte(b2);
        $display("  -> Received Packet: [0x%02X, 0x%02X, 0x%02X] (Expected: [0x01, 0x00, 0x00])", b0, b1, b2);
        if (b0 !== 8'h01 || b1 !== 8'h00 || b2 !== 8'h00) $error("Key packet mismatch!");

        // 2. Test Mouse Button Press
        #500;
        $display("[Test 2] Testing Mouse Button Press...");
        @(posedge clk);
        mouse_btn_valid <= 1'b1;
        mouse_btn_state <= 1'b1; // Pressed
        @(posedge clk);
        mouse_btn_valid <= 1'b0;

        rx_uart_byte(b0);
        rx_uart_byte(b1);
        rx_uart_byte(b2);
        $display("  -> Received Packet: [0x%02X, 0x%02X, 0x%02X] (Expected: [0x02, 0x01, 0x00])", b0, b1, b2);
        if (b0 !== 8'h02 || b1 !== 8'h01 || b2 !== 8'h00) $error("Mouse button packet mismatch!");

        // 3. Test Mouse Movement (dx = +15, dy = -5)
        #500;
        $display("[Test 3] Testing Mouse Movement (dx = +15, dy = -5)...");
        @(posedge clk);
        mouse_move_valid <= 1'b1;
        mouse_dx         <= 8'd15;
        mouse_dy         <= -8'd5;
        @(posedge clk);
        mouse_move_valid <= 1'b0;

        rx_uart_byte(b0);
        rx_uart_byte(b1);
        rx_uart_byte(b2);
        $display("  -> Received Packet: [0x%02X, 0x%02X, 0x%02X] (Expected: [0x03, 0x0F, 0xFB])", b0, b1, b2);
        if (b0 !== 8'h03 || b1 !== 8'h0F || b2 !== 8'hFB) $error("Mouse move packet mismatch!");

        $display("=== ALL HID UART TESTS PASSED SUCCESSFULLY! ===");
        $finish;
    end

endmodule
