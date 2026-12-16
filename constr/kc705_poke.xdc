## =============================================================================
## kc705_poke.xdc  -  KC705 pins for top_poke
## Pins from UG810 (Table 1-9 sysclk, 1-18 Ethernet PHY, 1-27 GPIO, USB-UART).
## Before the first bitstream: re-check every line against the KC705 master
## XDC (UG810 Appendix C).
## =============================================================================

## ---- 200 MHz system clock ----
set_property -dict {PACKAGE_PIN AD12 IOSTANDARD LVDS} [get_ports sysclk_p]
set_property -dict {PACKAGE_PIN AD11 IOSTANDARD LVDS} [get_ports sysclk_n]
create_clock -name sys_clk -period 5.000 [get_ports sysclk_p]

## ---- pushbuttons (active-high, 4.7k pull-down) ----
set_property -dict {PACKAGE_PIN AC6  IOSTANDARD LVCMOS15} [get_ports sw6_w]
set_property -dict {PACKAGE_PIN AG5  IOSTANDARD LVCMOS15} [get_ports sw3_e]
set_property -dict {PACKAGE_PIN AB12 IOSTANDARD LVCMOS15} [get_ports sw4_s]
set_property -dict {PACKAGE_PIN AA12 IOSTANDARD LVCMOS15} [get_ports sw2_n]
set_property -dict {PACKAGE_PIN G12  IOSTANDARD LVCMOS25} [get_ports sw5_c]
set_false_path -from [get_ports {sw6_w sw3_e sw4_s sw2_n sw5_c}]

## ---- LEDs ----
set_property -dict {PACKAGE_PIN AB8  IOSTANDARD LVCMOS15} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN AA8  IOSTANDARD LVCMOS15} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN AC9  IOSTANDARD LVCMOS15} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN AB9  IOSTANDARD LVCMOS15} [get_ports {led[3]}]
set_property -dict {PACKAGE_PIN AE26 IOSTANDARD LVCMOS25} [get_ports {led[4]}]
set_false_path -to [get_ports {led[*]}]

## ---- debug UART (FPGA TX -> CP2103; board net is called USB_RX) ----
set_property -dict {PACKAGE_PIN K24 IOSTANDARD LVCMOS25} [get_ports uart_tx]
set_false_path -to [get_ports uart_tx]

## ---- Ethernet PHY 88E1111, MII (100 Mb/s) ----
set_property -dict {PACKAGE_PIN U27 IOSTANDARD LVCMOS25} [get_ports phy_rx_clk]
set_property -dict {PACKAGE_PIN R28 IOSTANDARD LVCMOS25} [get_ports phy_rx_dv]
set_property -dict {PACKAGE_PIN V26 IOSTANDARD LVCMOS25} [get_ports phy_rx_er]
set_property -dict {PACKAGE_PIN U30 IOSTANDARD LVCMOS25} [get_ports {phy_rxd[0]}]
set_property -dict {PACKAGE_PIN U25 IOSTANDARD LVCMOS25} [get_ports {phy_rxd[1]}]
set_property -dict {PACKAGE_PIN T25 IOSTANDARD LVCMOS25} [get_ports {phy_rxd[2]}]
set_property -dict {PACKAGE_PIN U28 IOSTANDARD LVCMOS25} [get_ports {phy_rxd[3]}]
set_property -dict {PACKAGE_PIN M28 IOSTANDARD LVCMOS25} [get_ports phy_tx_clk]
set_property -dict {PACKAGE_PIN M27 IOSTANDARD LVCMOS25} [get_ports phy_tx_en]
set_property -dict {PACKAGE_PIN N29 IOSTANDARD LVCMOS25} [get_ports phy_tx_er]
set_property -dict {PACKAGE_PIN N27 IOSTANDARD LVCMOS25} [get_ports {phy_txd[0]}]
set_property -dict {PACKAGE_PIN N25 IOSTANDARD LVCMOS25} [get_ports {phy_txd[1]}]
set_property -dict {PACKAGE_PIN M29 IOSTANDARD LVCMOS25} [get_ports {phy_txd[2]}]
set_property -dict {PACKAGE_PIN L28 IOSTANDARD LVCMOS25} [get_ports {phy_txd[3]}]
set_property -dict {PACKAGE_PIN L20 IOSTANDARD LVCMOS25} [get_ports phy_reset_n]
set_property -dict {PACKAGE_PIN R23 IOSTANDARD LVCMOS25} [get_ports phy_mdc]
set_property -dict {PACKAGE_PIN J21 IOSTANDARD LVCMOS25} [get_ports phy_mdio]

create_clock -name mii_rx_clk -period 40.000 [get_ports phy_rx_clk]
create_clock -name mii_tx_clk -period 40.000 [get_ports phy_tx_clk]

## Every crossing between these clocks goes through async_fifo or a 2-FF
## synchronizer (ASYNC_REG), so the clocks are declared asynchronous.
set_clock_groups -asynchronous -group sys_clk -group mii_rx_clk -group mii_tx_clk

## Put the MII data flops in the I/O blocks (clean, fixed timing at the pins)
set_property IOB TRUE [get_ports {phy_txd[*] phy_tx_en}]
set_property IOB TRUE [get_ports {phy_rxd[*] phy_rx_dv phy_rx_er}]

## MII is 40 ns per nibble. IEEE 802.3 clause 22: RXD/RX_DV/RX_ER change
## 10-30 ns after the RX_CLK rising edge; the PHY wants TXD/TX_EN 15 ns before
## its TX_CLK rising edge (0 ns hold). Check the 88E1111 datasheet if timing warns.
set_input_delay  -clock mii_rx_clk -max 30.000 [get_ports {phy_rxd[*] phy_rx_dv phy_rx_er}]
set_input_delay  -clock mii_rx_clk -min 10.000 [get_ports {phy_rxd[*] phy_rx_dv phy_rx_er}]
set_output_delay -clock mii_tx_clk -max 15.000 [get_ports {phy_txd[*] phy_tx_en}]
set_output_delay -clock mii_tx_clk -min  0.000 [get_ports {phy_txd[*] phy_tx_en}]
set_false_path -to [get_ports {phy_reset_n phy_mdc phy_mdio phy_tx_er}]
set_false_path -from [get_ports phy_mdio]

## If placement fails because phy_rx_clk / phy_tx_clk are not on clock-capable
## pins (error Place 30-574), uncomment these (acceptable at 25 MHz):
# set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets phy_rx_clk_IBUF]
# set_property CLOCK_DEDICATED_ROUTE FALSE [get_nets phy_tx_clk_IBUF]
