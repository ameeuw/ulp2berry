# host stub of lp_uart_sml_lora.be for test_lorawan_api.be: the real encoder is tested by test_lora.be;
# this one returns global._enc (set by the test) so the sending logic can be tested on its own
import global
class stub_lora static def encode(r, o) global._enc_opts = o return global._enc end end
return stub_lora
