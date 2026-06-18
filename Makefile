#################################################################
# Project Settings
#################################################################
Project      := SFU
PROJECT_NAME := SFU_HW_
BASE_NAME    := $(shell basename $$PWD)
ROOT_DIR     := $(shell pwd)

VC           := vcs
DEBUG_VIEW   := verdi
TB_DIR       := sim
SRC_DIR      := src
RSLT_DIR     := build_vcs

TB_FILE      := $(ROOT_DIR)/$(TB_DIR)/tb_sfu_top.sv
ifeq ($(SYN),1)
SRC_FILES    := $(ROOT_DIR)/$(SRC_DIR)/sfu_pkg.sv \
                $(ROOT_DIR)/syn/sfu_top_syn.v \
                -v /opt/CIC/Cell_Libraries/ADFP/Executable_Package/Collaterals/IP/stdcell/N16ADFP_StdCell/VERILOG/N16ADFP_StdCell.v
else
SRC_FILES    := $(ROOT_DIR)/$(SRC_DIR)/sfu_pkg.sv \
                $(ROOT_DIR)/$(SRC_DIR)/skid_buffer.sv \
                $(ROOT_DIR)/$(SRC_DIR)/fifo_async.sv \
                $(ROOT_DIR)/$(SRC_DIR)/sram_dual_port.sv \
                $(ROOT_DIR)/$(SRC_DIR)/plf_unit_gelu.sv \
                $(ROOT_DIR)/$(SRC_DIR)/plf_unit_shared.sv \
                $(ROOT_DIR)/$(SRC_DIR)/gelu_sfu.sv \
                $(ROOT_DIR)/$(SRC_DIR)/softmax_sfu.sv \
                $(ROOT_DIR)/$(SRC_DIR)/layernorm_sfu.sv \
                $(ROOT_DIR)/$(SRC_DIR)/sfu_top.sv
endif

INC_DIRS     := $(SRC_DIR) $(TB_DIR)
MACROS       := 

#################################################################
# Environment / Logic Mapping
#################################################################

# Default: If none of GELU, LN, or SFM are explicitly set to 1, default to enabling all tests.
ifeq ($(GELU),)
  ifeq ($(LN),)
    ifeq ($(SFM),)
      GELU := 1
      LN   := 1
      SFM  := 1
    endif
  endif
endif

# Map parameters to verilog defines
ifeq ($(GELU),1)
    MACROS += TEST_GELU
endif

ifeq ($(LN),1)
    MACROS += TEST_LN
endif

ifeq ($(SFM),1)
    MACROS += TEST_SFM
endif

# Waveform Dump configuration (e.g., make vcs DUMP=1 or DUMP=2)
ifeq ($(DUMP),1)
    MACROS += FSDB
else ifeq ($(DUMP),2)
    MACROS += FSDB_ALL
else
    NO_MEM_CBK := -memcbk
endif

# Flags Processing
MACROS_FLAG  := $(addprefix +define+, $(MACROS))
INC_DIR_FLAG := $(addprefix +incdir+, $(addprefix $(ROOT_DIR)/, $(INC_DIRS)))

# VCS Flags
ifeq ($(SYN),1)
VCSFLAGS := -sverilog -debug_access+all$(NO_MEM_CBK) -debug_region+cell -full64 \
            +notimingchecks +nospecify +delay_mode_distributed \
            $(INC_DIR_FLAG) $(MACROS_FLAG)
else
VCSFLAGS := -sverilog -debug_access+all$(NO_MEM_CBK) -debug_region+cell -full64 \
            $(INC_DIR_FLAG) $(MACROS_FLAG)
endif

#################################################################
# Targets
#################################################################

.PHONY: vcs vcs_all wave clean synthesize

# Synthesize circuit
synthesize:
	@mkdir -p syn
	@ln -sf ../script/.synopsys_dc.setup syn/.synopsys_dc.setup
	@ln -sf script/.synopsys_dc.setup .synopsys_dc.setup
	@cd syn && dc_shell -f ../script/synthesis.tcl | tee syn.log

# Compile and run simulation
vcs: $(RSLT_DIR)
	@rm -f $(RSLT_DIR)/sim; \
	ln -sf ../sim $(RSLT_DIR)/sim; \
	cd $(RSLT_DIR); \
	$(VC) $(VCSFLAGS) $(SRC_FILES) $(TB_FILE) -R

# Run all tests (explicitly defining all components)
vcs_all:
	$(MAKE) vcs GELU=1 LN=1 SFM=1

# Open waveform debugger
wave:
	@cd $(RSLT_DIR); $(DEBUG_VIEW) -dbdir ./simv.daidir &

$(RSLT_DIR):
	@mkdir -p $@

clean:
	rm -rf $(RSLT_DIR) csrc simv simv.daidir ucli.key inter.vpd DVEfiles *.fsdb *.log syn .synopsys_dc.setup