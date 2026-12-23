# Definitional proc to organize widgets for parameters.
proc init_gui { IPINST } {
  ipgui::add_param $IPINST -name "Component_Name"
  #Adding Page
  set Page_0 [ipgui::add_page $IPINST -name "Page 0"]
  set FIFO_AW [ipgui::add_param $IPINST -name "FIFO_AW" -parent ${Page_0}]
  set_property tooltip {Output buffer holds 2 to the power of this value bytes. Default is 6 (64 bytes).} ${FIFO_AW}
  set HASH_BITS [ipgui::add_param $IPINST -name "HASH_BITS" -parent ${Page_0}]
  set_property tooltip {number of rows in a dictionary is 2 to the power of this value.} ${HASH_BITS}
  set NUM_WAYS [ipgui::add_param $IPINST -name "NUM_WAYS" -parent ${Page_0} -widget comboBox]
  set_property tooltip {Matches kept per hash row. Must be a power of 2. Use 64 for the verified results.} ${NUM_WAYS}


}

proc update_PARAM_VALUE.FIFO_AW { PARAM_VALUE.FIFO_AW } {
	# Procedure called to update FIFO_AW when any of the dependent parameters in the arguments change
}

proc validate_PARAM_VALUE.FIFO_AW { PARAM_VALUE.FIFO_AW } {
	# Procedure called to validate FIFO_AW
	return true
}

proc update_PARAM_VALUE.HASH_BITS { PARAM_VALUE.HASH_BITS } {
	# Procedure called to update HASH_BITS when any of the dependent parameters in the arguments change
}

proc validate_PARAM_VALUE.HASH_BITS { PARAM_VALUE.HASH_BITS } {
	# Procedure called to validate HASH_BITS
	return true
}

proc update_PARAM_VALUE.NUM_WAYS { PARAM_VALUE.NUM_WAYS } {
	# Procedure called to update NUM_WAYS when any of the dependent parameters in the arguments change
}

proc validate_PARAM_VALUE.NUM_WAYS { PARAM_VALUE.NUM_WAYS } {
	# Procedure called to validate NUM_WAYS
	return true
}


proc update_MODELPARAM_VALUE.HASH_BITS { MODELPARAM_VALUE.HASH_BITS PARAM_VALUE.HASH_BITS } {
	# Procedure called to set VHDL generic/Verilog parameter value(s) based on TCL parameter value
	set_property value [get_property value ${PARAM_VALUE.HASH_BITS}] ${MODELPARAM_VALUE.HASH_BITS}
}

proc update_MODELPARAM_VALUE.NUM_WAYS { MODELPARAM_VALUE.NUM_WAYS PARAM_VALUE.NUM_WAYS } {
	# Procedure called to set VHDL generic/Verilog parameter value(s) based on TCL parameter value
	set_property value [get_property value ${PARAM_VALUE.NUM_WAYS}] ${MODELPARAM_VALUE.NUM_WAYS}
}

proc update_MODELPARAM_VALUE.FIFO_AW { MODELPARAM_VALUE.FIFO_AW PARAM_VALUE.FIFO_AW } {
	# Procedure called to set VHDL generic/Verilog parameter value(s) based on TCL parameter value
	set_property value [get_property value ${PARAM_VALUE.FIFO_AW}] ${MODELPARAM_VALUE.FIFO_AW}
}

