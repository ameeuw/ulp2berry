# Mock gpio with an SX127x on bit-banged SPI (mode 0, 16-bit register access):
# gpio.regs holds the registers, gpio.log the accesses ([write, reg, value])
var gpio = module('gpio')
gpio.OUTPUT = 1
gpio.INPUT = 0
gpio.LORA_CS = 100  gpio.SPI_CLK = 101  gpio.SPI_MOSI = 102  gpio.SPI_MISO = 103
gpio.pins = {100: 14, 101: 3, 102: 18, 103: 20}
gpio.regs = {0x01: 0x85, 0x42: 0x12}
gpio.log = []
gpio.lvl = {}
gpio.modes = {}
gpio.n = 0
gpio.sh = 0
gpio.pin = def (f) return gpio.pins.find(f, -1) end
gpio.pin_mode = def (p, m) gpio.modes[p] = m end
gpio.digital_read = def (p)
  if p != 20 || gpio.lvl.find(14, 1) != 0 || gpio.n < 9 || gpio.n > 16 return 0 end
  var reg = (gpio.sh >> (gpio.n - 8)) & 0x7F
  return (gpio.regs.find(reg, 0) >> (16 - gpio.n)) & 1
end
gpio.digital_write = def (p, v)
  var old = gpio.lvl.find(p, p == 14 ? 1 : 0)
  gpio.lvl[p] = v
  if p == 14 && old == 1 && v == 0
    gpio.n = 0
    gpio.sh = 0
  elif p == 3 && old == 0 && v == 1 && gpio.lvl.find(14, 1) == 0
    gpio.sh = (gpio.sh << 1) | gpio.lvl.find(18, 0)
    gpio.n += 1
    if gpio.n == 16
      var reg = (gpio.sh >> 8) & 0x7F
      if gpio.sh & 0x8000
        gpio.regs[reg] = gpio.sh & 0xFF
        gpio.log.push([true, reg, gpio.sh & 0xFF])
      else
        gpio.log.push([false, reg, gpio.regs.find(reg, 0)])
      end
    end
  end
end
return gpio
