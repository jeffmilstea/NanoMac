/*
    companion_top.sv

    macqd700-soc-companion Top Level for Tang Nano 20K (v3923).
    Acts as an I/O and storage bridge for the Altera Arria V running macqd700-soc:
      1. MicroSD Storage: SPI Mode 0 SD Card Emulator interfacing to physical MicroSD.
      2. Input Injection: USB keyboard & mouse from FPGA-Companion MCU serialized
         over UART at 115200 baud directly into macqd700-soc adb_inject.
*/

module companion_top (
    input  logic       clk,         // 27 MHz crystal oscillator

    input  logic       reset,       // S2 button (Pin 87)
    input  logic       user,        // S1 button (Pin 88)

    output logic [5:0] leds_n,      // Onboard LEDs (active low)
    output logic       ws2812,      // Onboard RGB LED

    // Physical MicroSD Card Slot
    output logic       sd_clk,
    inout  logic       sd_cmd,
    inout  logic [3:0] sd_dat,

    // On-board BL616 MCU Interface (FPGA-Companion)
    input  logic       spi_sclk,
    input  logic       spi_csn,
    input  logic       spi_dat,
    output logic       spi_dir,

    // USB-C debug UART (optional)
    output logic       uart_tx,
    input  logic       uart_rx,

    // Generic IO / Interconnect to Arria V (Terasic P0033 Header J2)
    input  logic       host_sd_sck,   // Pin 27 (io[0]) <- P0033 Header J2 Pin 3
    input  logic       host_sd_mosi,  // Pin 28 (io[1]) <- P0033 Header J2 Pin 4
    output logic       host_sd_miso,  // Pin 25 (io[2]) -> P0033 Header J2 Pin 5 (via 220R)
    input  logic       host_sd_cs_n,  // Pin 26 (io[3]) <- P0033 Header J2 Pin 6
    output logic       host_uart_tx   // Pin 29 (io[4]) -> P0033 Header J2 Pin 1 (via 220R)
);

// Tie off unused debug UART
assign uart_tx = 1'b1;

// System Clock & Reset
wire clk_sys = clk; // 27 MHz
wire rst_n   = !reset; // S2 button is active-high pressed on Tang Nano 20k

// =========================================================================
// FPGA-Companion BL616 MCU SPI Interface
// =========================================================================
wire       mcu_sys_strobe;
wire       mcu_hid_strobe;
wire       mcu_osd_strobe;
wire       mcu_sdc_strobe;
wire       mcu_start;
wire [7:0] mcu_data_out;

wire [7:0] sys_data_out;
wire [7:0] hid_data_out;
wire [7:0] osd_data_out = 8'h00;
wire [7:0] sdc_data_out;

wire [23:0] mcu_color;
wire        sysctrl_reset;

sysctrl sysctrl_inst (
    .clk                 (clk_sys),
    .reset               (!rst_n),

    .data_in_strobe      (mcu_sys_strobe),
    .data_in_start       (mcu_start),
    .data_in             (mcu_data_out),
    .data_out            (sys_data_out),

    .int_out_n           (),
    .int_in              (8'h00),
    .int_ack             (),

    .buttons             ({user, reset}),
    .leds                (),
    .color               (mcu_color),

    .uart_rxd            (),
    .uart_txd            (1'b1),

    .system_reset        (sysctrl_reset),
    .system_video_mode   (),
    .system_serial_ext   (),
    .system_fastboot     (),
    .system_memory       (),
    .system_volume       (),
    .system_floppy_wprot (),
    .system_turbo        (),
    .system_hdd_wprot    (),
    .system_cache        ()
);

wire spi_io_dout;
assign spi_dir = spi_io_dout;

mcu_spi mcu (
    .clk           (clk_sys),
    .reset         (!rst_n),

    .spi_io_ss     (spi_csn),
    .spi_io_clk    (spi_sclk),
    .spi_io_din    (spi_dat),
    .spi_io_dout   (spi_io_dout),

    .mcu_sys_strobe(mcu_sys_strobe),
    .mcu_hid_strobe(mcu_hid_strobe),
    .mcu_osd_strobe(mcu_osd_strobe),
    .mcu_sdc_strobe(mcu_sdc_strobe),
    .mcu_ila_strobe(),
    .mcu_start     (mcu_start),
    .mcu_dout      (mcu_data_out),
    .mcu_sys_din   (sys_data_out),
    .mcu_hid_din   (hid_data_out),
    .mcu_osd_din   (osd_data_out),
    .mcu_sdc_din   (sdc_data_out),
    .mcu_ila_din   (8'h00)
);

// =========================================================================
// HID Host Controller & ADB UART Serializer
// =========================================================================
wire        adb_kbd_valid;
wire        adb_kbd_break;
wire [6:0]  adb_kbd_usb_code;
wire        adb_mouse_btn_valid;
wire        adb_mouse_btn_state;
wire        adb_mouse_move_valid;
wire [7:0]  adb_mouse_dx;
wire [7:0]  adb_mouse_dy;

hid hid_inst (
    .clk                 (clk_sys),
    .reset               (!rst_n),

    .data_in_strobe      (mcu_hid_strobe),
    .data_in_start       (mcu_start),
    .data_in             (mcu_data_out),
    .data_out            (hid_data_out),

    .db9_port            (6'd0),
    .irq                 (),
    .iack                (1'b0),

    .mouse               (),
    .kbd_strobe          (),
    .kbd_data            (),
    .joystick0           (),
    .joystick1           (),

    // Direct ADB injection outputs
    .adb_kbd_valid       (adb_kbd_valid),
    .adb_kbd_break       (adb_kbd_break),
    .adb_kbd_usb_code    (adb_kbd_usb_code),
    .adb_mouse_btn_valid (adb_mouse_btn_valid),
    .adb_mouse_btn_state (adb_mouse_btn_state),
    .adb_mouse_move_valid(adb_mouse_move_valid),
    .adb_mouse_dx        (adb_mouse_dx),
    .adb_mouse_dy        (adb_mouse_dy)
);

// Map USB HID keycodes to Apple Desktop Bus (ADB) keycodes
wire [6:0] adb_keycode;
usb_to_adb_keymap keymap (
    .code (adb_kbd_usb_code),
    .adb  (adb_keycode)
);

// Transmit HID packets over UART to Arria V JP1 Pin 1 (115200 baud)
wire hid_tx_busy;
hid_uart_tx #(
    .CLK_FREQ_HZ(27_000_000),
    .BAUD_RATE  (115_200)
) hid_uart_inst (
    .clk             (clk_sys),
    .rst_n           (rst_n),

    .kbd_valid       (adb_kbd_valid),
    .kbd_break       (adb_kbd_break),
    .kbd_adb_code    (adb_keycode),

    .mouse_btn_valid (adb_mouse_btn_valid),
    .mouse_btn_state (adb_mouse_btn_state),

    .mouse_move_valid(adb_mouse_move_valid),
    .mouse_dx        (adb_mouse_dx),
    .mouse_dy        (adb_mouse_dy),

    .uart_tx         (host_uart_tx),
    .tx_busy         (hid_tx_busy)
);

// =========================================================================
// MicroSD Backend Storage Controller (sd_card.v)
// =========================================================================
wire [31:0] sdc_lba;
reg         sdc_rd;
reg         sdc_wr;
wire        sdc_busy;
wire        sdc_done;
wire [8:0]  sdc_addr;
wire [7:0]  sdc_data_read;
wire [7:0]  sdc_data_write;
wire        sdc_data_read_en;

wire [63:0] sdc_image_size;
wire [7:0]  sdc_image_mounted;
wire        sdc_card_ready;
reg         sdc_reinit;

sd_card #(
    .CLK_DIV(3'd1) // ~6.75 MHz SD clock from 27 MHz
) sd_card_backend (
    .clk          (clk_sys),
    .rstn         (rst_n),

    .sdclk        (sd_clk),
    .sdcmd        (sd_cmd),
    .sddat        (sd_dat),

    // MCU Interface
    .data_strobe  (mcu_sdc_strobe),
    .data_start   (mcu_start),
    .data_in      (mcu_data_out),
    .data_out     (sdc_data_out),

    .image_size   (sdc_image_size),
    .image_mounted(sdc_image_mounted),

    .irq          (),
    .iack         (1'b0),

    // Core Interface (connected to sd_spi_emulator)
    .rstart       ({7'b0, sdc_rd}),
    .wstart       ({7'b0, sdc_wr}),
    .rsector      (sdc_lba),
    .inbyte       (sdc_data_write),
    .rbusy        (sdc_busy),
    .rdone        (sdc_done),

    .outen        (sdc_data_read_en),
    .outaddr      (sdc_addr),
    .outbyte      (sdc_data_read),

    .card_ready   (sdc_card_ready),
    .reinit       (sdc_reinit)
);

// =========================================================================
// Dual-Port Sector RAM Buffer
// =========================================================================
wire [8:0] emu_ram_addr;
wire [7:0] emu_ram_din;
wire       emu_ram_we;
wire [7:0] emu_ram_dout;

wire [7:0] backend_ram_dout;

companion_sector_ram sector_ram (
    // Port A (Backend / clk_sys domain)
    .clka (clk_sys),
    .wea  (sdc_data_read_en),
    .addra(sdc_addr),
    .dina (sdc_data_read),
    .douta(backend_ram_dout),

    // Port B (Host SPI emulator / host_sd_sck domain)
    .clkb (host_sd_sck),
    .web  (emu_ram_we),
    .addrb(emu_ram_addr),
    .dinb (emu_ram_din),
    .doutb(emu_ram_dout)
);

assign sdc_data_write = backend_ram_dout;

// =========================================================================
// SPI Mode 0 SD Card Emulator (Arria V Host Interface)
// =========================================================================
wire        emu_cmd0_pulse;

wire        emu_sector_rd_req;
wire [31:0] emu_sector_rd_lba;
reg         emu_sector_rd_done;

wire        emu_sector_wr_req;
wire [31:0] emu_sector_wr_lba;
reg         emu_sector_wr_done;

reg  [31:0] be_lba;
assign sdc_lba = be_lba;

// FSM coordinating between emulator requests and sd_card.v
// Uses explicit START (holds rstart/wstart until sdc_busy so mcu_sdc_strobe
// can never drop a request) and WAIT_CLR (waits for emu_sector_*_req to
// deassert before returning to BE_IDLE, preventing phantom double-reads).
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
                    // Host sent CMD0 (e.g. Arria V reprogram/reset): kick fast
                    // soft re-init so any hot-swapped MicroSD card recovers
                    // cleanly before ACMD41 completes.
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
                    sdc_rd   <= 1'b1;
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
                if (!emu_sector_rd_req) begin
                    be_state <= BE_IDLE;
                end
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
                    sdc_wr   <= 1'b1;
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
                if (!emu_sector_wr_req) begin
                    be_state <= BE_IDLE;
                end
            end

            default: begin
                sdc_rd   <= 1'b0;
                sdc_wr   <= 1'b0;
                be_state <= BE_IDLE;
            end
        endcase
    end
end

sd_spi_emulator emu_inst (
    .clk_sys        (clk_sys),
    .rst_n          (rst_n),

    // Arria V SPI Signals
    .sd_sck         (host_sd_sck),
    .sd_mosi        (host_sd_mosi),
    .sd_cs_n        (host_sd_cs_n),
    .sd_miso        (host_sd_miso),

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

// =========================================================================
// Status LEDs & Diagnostic Indication
// =========================================================================
reg [23:0] heartbeat_cnt;
always_ff @(posedge clk_sys) heartbeat_cnt <= heartbeat_cnt + 24'd1;

// Latch BL616 MCU communication
reg mcu_active;
always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n)
        mcu_active <= 1'b0;
    else if (mcu_sys_strobe || mcu_hid_strobe || mcu_sdc_strobe)
        mcu_active <= 1'b1;
end

// Pulse stretchers for human-visible LED indication (~150ms at 27 MHz = 4,050,000 cycles)
localparam int STRETCH_TICKS = 27_000_000 * 15 / 100; // ~150 ms

reg [21:0] kbd_led_timer;
reg [21:0] mouse_led_timer;

always_ff @(posedge clk_sys or negedge rst_n) begin
    if (!rst_n) begin
        kbd_led_timer   <= 22'd0;
        mouse_led_timer <= 22'd0;
    end else begin
        if (adb_kbd_valid)
            kbd_led_timer <= STRETCH_TICKS[21:0];
        else if (kbd_led_timer != 22'd0)
            kbd_led_timer <= kbd_led_timer - 22'd1;

        if (adb_mouse_btn_valid || adb_mouse_move_valid)
            mouse_led_timer <= STRETCH_TICKS[21:0];
        else if (mouse_led_timer != 22'd0)
            mouse_led_timer <= mouse_led_timer - 22'd1;
    end
end

wire hid_activity = (kbd_led_timer != 22'd0) || (mouse_led_timer != 22'd0) || hid_tx_busy;

assign leds_n[0] = ~rst_n;                  // LED 0: Power / reset ok
assign leds_n[1] = ~mcu_active;             // LED 1: BL616 MCU active (turned ON once MCU handshakes)
assign leds_n[2] = sdc_card_ready ? host_sd_cs_n : heartbeat_cnt[20]; // LED 2: Host SPI Active (blinks during SD re-init)
assign leds_n[3] = ~(be_state != BE_IDLE);  // LED 3: Backend SD active
assign leds_n[4] = ~hid_activity;           // LED 4: HID activity (150ms visible pulse on keypress/mouse)
assign leds_n[5] = heartbeat_cnt[23];       // LED 5: Heartbeat (~1.6 Hz)

// Onboard WS2812 status LED:
//   Keyboard event: Bright Amber (0x201800)
//   Mouse event: Bright Violet/Blue (0x001025)
//   MCU running: MCU commanded color or Blue (0x000040)
//   MCU not yet connected: Calm Cyan (0x001008)
wire [23:0] active_color = (mcu_color != 24'd0) ? mcu_color : 24'h000040;
wire [23:0] ws2812_color = (kbd_led_timer != 22'd0)   ? 24'h201800 :
                           (mouse_led_timer != 22'd0) ? 24'h001025 :
                           mcu_active                 ? active_color :
                                                        24'h001008;

ws2812 #(.CLK_FRE(27_000_000)) ws2812_inst (
    .clk  (clk_sys),
    .reset(!rst_n),
    .color(ws2812_color),
    .data (ws2812)
);

endmodule
