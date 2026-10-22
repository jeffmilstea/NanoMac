/*
    usb_to_adb_keymap.sv

    Translates FPGA-Companion USB keycodes into Apple Desktop Bus (ADB)
    keycodes for macqd700-soc.

    Incoming code is 7-bit (USB HID usage with modifiers mapped to 0x68-0x6F).
    Bit 7 of incoming data indicates make/break:
      0 = key press
      1 = key release

    Output is 7-bit ADB keycode (or 7'h7F for unmapped/ignored keys).
*/

module usb_to_adb_keymap (
    input  logic [6:0] code,
    output logic [6:0] adb
);

always_comb begin
    case (code)
        // Letters A-Z
        7'h04: adb = 7'h00; // a
        7'h05: adb = 7'h0B; // b
        7'h06: adb = 7'h08; // c
        7'h07: adb = 7'h02; // d
        7'h08: adb = 7'h0E; // e
        7'h09: adb = 7'h03; // f
        7'h0A: adb = 7'h05; // g
        7'h0B: adb = 7'h04; // h
        7'h0C: adb = 7'h22; // i
        7'h0D: adb = 7'h26; // j
        7'h0E: adb = 7'h28; // k
        7'h0F: adb = 7'h25; // l
        7'h10: adb = 7'h2E; // m
        7'h11: adb = 7'h2D; // n
        7'h12: adb = 7'h1F; // o
        7'h13: adb = 7'h23; // p
        7'h14: adb = 7'h0C; // q
        7'h15: adb = 7'h0F; // r
        7'h16: adb = 7'h01; // s
        7'h17: adb = 7'h11; // t
        7'h18: adb = 7'h20; // u
        7'h19: adb = 7'h09; // v
        7'h1A: adb = 7'h0D; // w
        7'h1B: adb = 7'h07; // x
        7'h1C: adb = 7'h10; // y
        7'h1D: adb = 7'h06; // z

        // Top number row
        7'h1E: adb = 7'h12; // 1
        7'h1F: adb = 7'h13; // 2
        7'h20: adb = 7'h14; // 3
        7'h21: adb = 7'h15; // 4
        7'h22: adb = 7'h17; // 5
        7'h23: adb = 7'h16; // 6
        7'h24: adb = 7'h1A; // 7
        7'h25: adb = 7'h1C; // 8
        7'h26: adb = 7'h19; // 9
        7'h27: adb = 7'h1D; // 0

        // Punctuation & Controls
        7'h28: adb = 7'h24; // Return / Enter
        7'h29: adb = 7'h35; // Escape
        7'h2A: adb = 7'h33; // Backspace / Delete
        7'h2B: adb = 7'h30; // Tab
        7'h2C: adb = 7'h31; // Space
        7'h2D: adb = 7'h1B; // - / _
        7'h2E: adb = 7'h18; // = / +
        7'h2F: adb = 7'h21; // [ / {
        7'h30: adb = 7'h1E; // ] / }
        7'h31: adb = 7'h2A; // \ / |
        7'h33: adb = 7'h29; // ; / :
        7'h34: adb = 7'h27; // ' / "
        7'h35: adb = 7'h32; // ` / ~
        7'h36: adb = 7'h2B; // , / <
        7'h37: adb = 7'h2F; // . / >
        7'h38: adb = 7'h2C; // / / ?
        7'h39: adb = 7'h39; // Caps Lock

        // Arrow keys
        7'h4F: adb = 7'h3C; // Right Arrow
        7'h50: adb = 7'h3B; // Left Arrow
        7'h51: adb = 7'h3D; // Down Arrow
        7'h52: adb = 7'h3E; // Up Arrow

        // Function keys (Extended Keyboard)
        7'h3A: adb = 7'h7A; // F1
        7'h3B: adb = 7'h78; // F2
        7'h3C: adb = 7'h63; // F3
        7'h3D: adb = 7'h76; // F4
        7'h3E: adb = 7'h60; // F5
        7'h3F: adb = 7'h61; // F6
        7'h40: adb = 7'h62; // F7
        7'h41: adb = 7'h64; // F8
        7'h42: adb = 7'h65; // F9
        7'h43: adb = 7'h6D; // F10
        7'h44: adb = 7'h67; // F11
        7'h45: adb = 7'h6F; // F12

        // Navigation block
        7'h4A: adb = 7'h73; // Home
        7'h4B: adb = 7'h74; // Page Up
        7'h4C: adb = 7'h75; // Forward Delete
        7'h4D: adb = 7'h77; // End
        7'h4E: adb = 7'h79; // Page Down

        // Keypad
        7'h49: adb = 7'h51; // KP = (mapped from Insert)
        7'h54: adb = 7'h4B; // KP /
        7'h55: adb = 7'h43; // KP *
        7'h56: adb = 7'h4E; // KP -
        7'h57: adb = 7'h45; // KP +
        7'h58: adb = 7'h4C; // KP Enter
        7'h59: adb = 7'h53; // KP 1
        7'h5A: adb = 7'h54; // KP 2
        7'h5B: adb = 7'h55; // KP 3
        7'h5C: adb = 7'h56; // KP 4
        7'h5D: adb = 7'h57; // KP 5
        7'h5E: adb = 7'h58; // KP 6
        7'h5F: adb = 7'h59; // KP 7
        7'h60: adb = 7'h5B; // KP 8
        7'h61: adb = 7'h5C; // KP 9
        7'h62: adb = 7'h52; // KP 0
        7'h63: adb = 7'h41; // KP .
        7'h53: adb = 7'h47; // KP Clear / NumLock

        // Remapped modifier keys from FPGA-Companion
        7'h68: adb = 7'h36; // Left Control
        7'h69: adb = 7'h38; // Left Shift
        7'h6A: adb = 7'h3A; // Left Alt / Option
        7'h6B: adb = 7'h37; // Left GUI / Command
        7'h6C: adb = 7'h36; // Right Control
        7'h6D: adb = 7'h38; // Right Shift
        7'h6E: adb = 7'h3A; // Right Alt / Option
        7'h6F: adb = 7'h37; // Right GUI / Command

        default: adb = 7'h7F; // Unmapped
    endcase
end

endmodule
