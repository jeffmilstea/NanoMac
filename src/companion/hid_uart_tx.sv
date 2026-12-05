/*
    hid_uart_tx.sv

    Transmits packetized HID events (keyboard and mouse) over an asynchronous
    UART serial link at 115200 baud (or configurable baud rate), 8N1.

    Packets are 3 bytes formatted as:
      Byte 0: EVENT_TYPE
              0x01: Keyboard Event
              0x02: Mouse Motion Event (left button UP / released)
              0x82: Mouse Motion Event (left button DOWN / pressed)
              0x03: Mouse Button-Only Event (when dx == 0 && dy == 0)
      Byte 1: DATA0
              For Keyboard:   {1'b_is_break, 7'b_adb_keycode}
              For Mouse Move: signed 8-bit dx (+right, -left)
              For Mouse Btn:  8'h01 (pressed) / 8'h00 (released)
      Byte 2: DATA1
              For Keyboard:   8'h00 (padding)
              For Mouse Move: signed 8-bit dy (+down, -up)
              For Mouse Btn:  8'h00 (padding)
*/

module hid_uart_tx #(
    parameter CLK_FREQ_HZ = 27_000_000,
    parameter BAUD_RATE   = 115_200
) (
    input  logic       clk,
    input  logic       rst_n,

    // Keyboard event interface
    input  logic       kbd_valid,
    input  logic       kbd_break,
    input  logic [6:0] kbd_adb_code,

    // Mouse button event interface
    input  logic       mouse_btn_valid,
    input  logic       mouse_btn_state,

    // Mouse movement event interface
    input  logic       mouse_move_valid,
    input  logic [7:0] mouse_dx,
    input  logic [7:0] mouse_dy,

    // Serial output
    output logic       uart_tx,
    output logic       tx_busy
);

localparam int BIT_TICKS = CLK_FREQ_HZ / BAUD_RATE;

// -------------------------------------------------------------------------
// FIFO Queue (32 bytes)
// -------------------------------------------------------------------------
logic [7:0] fifo_mem [0:31];
logic [5:0] wr_ptr;
logic [5:0] rd_ptr;

wire [5:0] fifo_count = wr_ptr - rd_ptr;
wire fifo_empty       = (wr_ptr == rd_ptr);
wire fifo_full        = (fifo_count >= 6'd28); // Keep 3-byte headroom

typedef enum logic [1:0] {
    ENQ_IDLE,
    ENQ_BYTE1,
    ENQ_BYTE2
} enq_state_t;

enq_state_t enq_state;
logic [7:0] pend_b1, pend_b2;
logic       cur_mouse_btn;

wire effective_mouse_btn = mouse_btn_valid ? mouse_btn_state : cur_mouse_btn;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        wr_ptr        <= 6'd0;
        enq_state     <= ENQ_IDLE;
        pend_b1       <= 8'h00;
        pend_b2       <= 8'h00;
        cur_mouse_btn <= 1'b0;
    end else begin
        // Always track latest primary mouse button state so drags emit 0x82
        if (mouse_btn_valid) begin
            cur_mouse_btn <= mouse_btn_state;
        end

        case (enq_state)
            ENQ_IDLE: begin
                if (!fifo_full) begin
                    if (kbd_valid && (kbd_adb_code != 7'h7F)) begin
                        fifo_mem[wr_ptr[4:0]] <= 8'h01; // EVENT_KEYBOARD
                        wr_ptr    <= wr_ptr + 6'd1;
                        pend_b1   <= {kbd_break, kbd_adb_code};
                        pend_b2   <= 8'h00;
                        enq_state <= ENQ_BYTE1;
                    end else if (mouse_move_valid && (mouse_dx != 8'h00 || mouse_dy != 8'h00)) begin
                        // Motion packet atomically carries current button state in bit 7
                        fifo_mem[wr_ptr[4:0]] <= effective_mouse_btn ? 8'h82 : 8'h02;
                        wr_ptr    <= wr_ptr + 6'd1;
                        pend_b1   <= mouse_dx;
                        pend_b2   <= mouse_dy;
                        enq_state <= ENQ_BYTE1;
                    end else if (mouse_btn_valid) begin
                        // Standalone button transition (dx == 0 && dy == 0)
                        fifo_mem[wr_ptr[4:0]] <= 8'h03; // EVENT_MOUSE_BTN
                        wr_ptr    <= wr_ptr + 6'd1;
                        pend_b1   <= {7'b0, mouse_btn_state};
                        pend_b2   <= 8'h00;
                        enq_state <= ENQ_BYTE1;
                    end
                end
            end

            ENQ_BYTE1: begin
                fifo_mem[wr_ptr[4:0]] <= pend_b1;
                wr_ptr    <= wr_ptr + 6'd1;
                enq_state <= ENQ_BYTE2;
            end

            ENQ_BYTE2: begin
                fifo_mem[wr_ptr[4:0]] <= pend_b2;
                wr_ptr    <= wr_ptr + 6'd1;
                enq_state <= ENQ_IDLE;
            end
        endcase
    end
end

// -------------------------------------------------------------------------
// UART TX Serializer
// -------------------------------------------------------------------------
typedef enum logic [1:0] {
    UART_IDLE,
    UART_START,
    UART_DATA,
    UART_STOP
} uart_state_t;

uart_state_t uart_state;
logic [15:0] tick_cnt;
logic [2:0]  bit_cnt;
logic [7:0]  tx_shifter;

assign tx_busy = (uart_state != UART_IDLE) || !fifo_empty;

always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        uart_state <= UART_IDLE;
        uart_tx    <= 1'b1;
        tick_cnt   <= 16'd0;
        bit_cnt    <= 3'd0;
        rd_ptr     <= 6'd0;
        tx_shifter <= 8'hFF;
    end else begin
        case (uart_state)
            UART_IDLE: begin
                uart_tx  <= 1'b1;
                tick_cnt <= 16'd0;
                bit_cnt  <= 3'd0;
                if (!fifo_empty) begin
                    tx_shifter <= fifo_mem[rd_ptr[4:0]];
                    rd_ptr     <= rd_ptr + 6'd1;
                    uart_state <= UART_START;
                end
            end

            UART_START: begin
                uart_tx <= 1'b0; // Start bit
                if (tick_cnt < BIT_TICKS - 1) begin
                    tick_cnt <= tick_cnt + 16'd1;
                end else begin
                    tick_cnt   <= 16'd0;
                    bit_cnt    <= 3'd0;
                    uart_state <= UART_DATA;
                end
            end

            UART_DATA: begin
                uart_tx <= tx_shifter[bit_cnt];
                if (tick_cnt < BIT_TICKS - 1) begin
                    tick_cnt <= tick_cnt + 16'd1;
                end else begin
                    tick_cnt <= 16'd0;
                    if (bit_cnt < 3'd7) begin
                        bit_cnt <= bit_cnt + 3'd1;
                    end else begin
                        uart_state <= UART_STOP;
                    end
                end
            end

            UART_STOP: begin
                uart_tx <= 1'b1; // Stop bit
                if (tick_cnt < BIT_TICKS - 1) begin
                    tick_cnt <= tick_cnt + 16'd1;
                end else begin
                    tick_cnt <= 16'd0;
                    if (!fifo_empty) begin
                        tx_shifter <= fifo_mem[rd_ptr[4:0]];
                        rd_ptr     <= rd_ptr + 6'd1;
                        uart_state <= UART_START;
                    end else begin
                        uart_state <= UART_IDLE;
                    end
                end
            end
        endcase
    end
end

endmodule
