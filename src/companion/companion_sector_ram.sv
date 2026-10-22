/*
    companion_sector_ram.sv

    512-byte Dual-Port Sector RAM buffer.
    Port A: Connected to physical SD backend (clk_sys)
    Port B: Connected to SPI emulator (sd_sck)
*/

module companion_sector_ram (
    // Port A (System / Backend clock)
    input  logic       clka,
    input  logic       wea,
    input  logic [8:0] addra,
    input  logic [7:0] dina,
    output logic [7:0] douta,

    // Port B (SPI Clock)
    input  logic       clkb,
    input  logic       web,
    input  logic [8:0] addrb,
    input  logic [7:0] dinb,
    output logic [7:0] doutb
);

`ifdef SYNTHESIS
    sector_dpram dpb_inst (
        .clka(clka),
        .reseta(1'b0),
        .cea(1'b1),
        .ocea(1'b1),
        .wrea(wea),
        .ada(addra),
        .dina(dina),
        .douta(douta),

        .clkb(clkb),
        .resetb(1'b0),
        .ceb(1'b1),
        .oceb(1'b1),
        .wreb(web),
        .adb(addrb),
        .dinb(dinb),
        .doutb(doutb)
    );
`else
    // Behavioral dual-port RAM for simulation
    logic [7:0] mem [0:511];

    always_ff @(posedge clka) begin
        if (wea) begin
            mem[addra] <= dina;
            douta      <= dina;
        end else begin
            douta      <= mem[addra];
        end
    end

    always_ff @(posedge clkb) begin
        if (web) begin
            mem[addrb] <= dinb;
            doutb      <= dinb;
        end else begin
            doutb      <= mem[addrb];
        end
    end
`endif

endmodule
