# Makefile for inn_gp_dma simulation using Icarus Verilog.

IVERILOG ?= iverilog
VVP      ?= vvp

RTL_SRC  := rtl/inn_gp_dma.sv
TB_SRC   := tb/tb_inn_gp_dma.sv
SIM_DIR  := sim_out
SIM_BIN  := $(SIM_DIR)/tb_inn_gp_dma

.PHONY: all sim waves clean

all: sim

$(SIM_DIR):
	mkdir -p $@

# Compile without waveform dumping.
$(SIM_BIN): $(RTL_SRC) $(TB_SRC) | $(SIM_DIR)
	$(IVERILOG) -g2012 -Wall -o $@ $(RTL_SRC) $(TB_SRC)

sim: $(SIM_BIN)
	$(VVP) $(SIM_BIN)

# Compile and run with VCD waveform dump to sim_out/tb_inn_gp_dma.vcd.
waves: $(RTL_SRC) $(TB_SRC) | $(SIM_DIR)
	$(IVERILOG) -g2012 -Wall -DWAVES -o $(SIM_BIN) $(RTL_SRC) $(TB_SRC)
	$(VVP) $(SIM_BIN)

clean:
	rm -rf $(SIM_DIR)
