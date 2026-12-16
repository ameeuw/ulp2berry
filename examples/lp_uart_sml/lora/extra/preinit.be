# Diagnostic for the battery flow: read the SX127x's RegOpMode and RegVersion
# by bit-banged SPI before Tasmota's LoRa driver resets the chip at boot.
# After a deep-sleep wake RegOpMode 0x80 (LoRa, sleep) shows that the radio
# stayed in sleep while the HP core was off (NSS is not held in deep sleep).
#
# Copy to the file system root as /preinit.be (it can't run from a .tapp).
# Result: global._lora_probe = [RegOpMode, RegVersion, millis], read by
# lp_uart_sml_battery.be. Pins: change them here to match the template.

import global
import gpio

def _lora_probe_run()
  var NSS = 14, SCK = 3, MOSI = 18, MISO = 20
  def rd(reg)
    gpio.digital_write(SCK, 0)
    gpio.digital_write(NSS, 0)
    var w = (reg & 0x7F) << 8
    var r = 0
    for i:0..15
      gpio.digital_write(MOSI, (w >> (15 - i)) & 1)
      gpio.digital_write(SCK, 1)
      r = (r << 1) | gpio.digital_read(MISO)
      gpio.digital_write(SCK, 0)
    end
    gpio.digital_write(NSS, 1)
    return r & 0xFF
  end
  gpio.digital_write(NSS, 1)
  gpio.pin_mode(NSS, gpio.OUTPUT)
  gpio.digital_write(NSS, 1)
  gpio.pin_mode(SCK, gpio.OUTPUT)
  gpio.pin_mode(MOSI, gpio.OUTPUT)
  gpio.pin_mode(MISO, gpio.INPUT)
  var op = rd(0x01)
  var ver = rd(0x42)
  var op2 = rd(0x01)
  # back to inputs: the LoRa driver sets the pins up itself
  gpio.pin_mode(SCK, gpio.INPUT)
  gpio.pin_mode(MOSI, gpio.INPUT)
  gpio.pin_mode(NSS, gpio.INPUT)
  global._lora_probe = [op, ver, tasmota.millis(), op2]
end

try
  _lora_probe_run()
except .. as e, m
  global._lora_probe = [nil, nil, 0, str(e) + " " + str(m)]
end
