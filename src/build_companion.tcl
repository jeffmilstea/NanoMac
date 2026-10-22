set_device GW2AR-LV18QN88C8/I7 -name GW2AR-18C

add_file companion/mcu_spi.v
add_file companion/sysctrl.v
add_file companion/hid.v
add_file companion/macplus_keymap.v
add_file companion/usb_to_adb_keymap.sv
add_file companion/hid_uart_tx.sv
add_file companion/companion_sector_ram.sv
add_file companion/sd_spi_emulator.sv

add_file misc/sd_card.v
add_file misc/sd_rw.v
add_file misc/sdcmd_ctrl.v
add_file misc/ws2812.v

add_file tang/nano20k/gowin_dpb/sector_dpram.v
add_file tang/nano20k/companion_top.sv
add_file tang/nano20k/companion.cst

set_option -synthesis_tool gowinsynthesis
set_option -output_base_name companion
set_option -verilog_std sysv2017
set_option -top_module companion_top
set_option -use_mspi_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -loading_rate 25.000

run syn
run pnr
