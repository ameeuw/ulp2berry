# Battery flow test (native Berry): lp_uart_sml_battery.be against the mocks,
# with the history ring written by main.c (host_test -D) and a stub of the
# LoRaWAN sender. Covers the time anchor and the rebuilt time, the FCnt store
# with the real lorawan_node.be, the radio sleep bit-bang, the flag file and
# the sleep length.
import json
import sys
sys.path().push(global._OUT)
import ULP
import gpio
global._fails = 0
def check(c, m) if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end end
global.log = def (m, l) global._log.push(m) end
global._log = []

# tasmota mock: commands as one string, timers, rules, wake cause, NTP in ms
class tas2 : tasmota_cls
  var cause, timers, sent_cmds, utc, utc_ms, wifi_up, rules
  def init()
    super(self).init()
    self.cause = 0  self.timers = []  self.sent_cmds = []  self.utc = 0  self.utc_ms = 0  self.wifi_up = true  self.rules = {}
  end
  def wakeup_cause() return self.cause end
  def rtc() return {"utc": self.utc} end
  def rtc_utc_ms(b)
    # utc * 1000 + ms as 16-bit limbs (Berry ints are 32 bits)
    var lo = (self.utc & 0xFFFF) * 1000 + self.utc_ms
    var mid = ((self.utc >> 16) & 0xFFFF) * 1000 + (lo >> 16)
    b.clear()
    b.add(lo & 0xFFFF, 2)
    b.add(mid & 0xFFFF, 2)
    b.add(mid >> 16, 2)
    b.add(0, 2)
    return b
  end
  def set_timer(ms, f, id) self.timers.push(f) end
  def remove_timer(id) end
  def run_timers() var t = self.timers self.timers = [] for f:t f() end end
  def add_rule(pat, f, id) self.rules[pat] = f end
  def remove_rule(pat, id) end
  def wifi() return self.wifi_up ? {"ip": "x"} : {} end
  def cmd(c, mute)
    self.sent_cmds.push(c)
    import string
    if string.find(c, "Time ") == 0
      var e = int(c[5..])
      if e > 0 self.utc = e end
    end
    return {}
  end
end
global.tasmota = tas2()
ULP.slept = nil
ULP.sleep = def (n) ULP.slept = n end

import lp_uart_sml_hb_hook
import lp_uart_sml
var C = lp_uart_sml.lp_uart_sml_class
global._hist_addr = C.HIST_ADDR
global._cfg_addr = C.OBIS_CONFIGS_ADDR
global._mode_addr = C.HIST_MODE_ADDR
C.LT_NOMINAL = 1.0          # the host test's LP time unit is 1 s
var H = C.HIST_ADDR
var f2 = open(global._DAY, "rb") var img = f2.readbytes() f2.close()
for i:0..img.size()/4-1 ULP.mem[H + i] = img.geti(i * 4, 4) end
var f3 = open(global._DAY + ".json") var meta = json.load(f3.read()) f3.close()
var off = 1765497600 - 100000           # LP time 100000 is 2025-12-12 00:00:00 UTC
var lt0 = meta["now"]
var T0 = lt0 + off                       # "now" in UTC
ULP.mem[C.SEC_INDEX_ADDR] = 5000000
ULP.mem[C.SEC_LT_ADDR] = lt0 - 2         # last telegram 2 s (LP time) ago
ULP.mem[C.SEC_FLAGS_ADDR] = 3
ULP.mem[H + C.H_CAL_UTC] = T0 - 7200
ULP.mem[H + C.H_CAL_LT] = lt0 - 7200
var sml = lp_uart_sml.lp_uart_sml
check(sml.lp_state == "loaded" || sml.lp_state == "attached", "driver up: " + str(sml.lp_state))
# the driver instance loaded the binary (mock) and restarted the ring: put the image back
for i:0..img.size()/4-1 ULP.mem[H + i] = img.geti(i * 4, 4) end
ULP.mem[H + C.H_CAL_UTC] = T0 - 7200
ULP.mem[H + C.H_CAL_LT] = lt0 - 7200
sml.lp_state = "attached"
check(sml.hist_running() && sml.hist_geom()["cols"] == 3, "ring from main.c running, 3 columns")

# stub sender
var stub = global._OUT + "/stub/"
import os
os.mkdir(global._OUT + "/stub")
var sf = open(stub + "lp_uart_sml_lorawan.be", "w")
sf.write('import global\n' ..
  'class n_stub var err, on_join, fcnt_ram, j, joins def init() self.j = true self.joins = 0 end def joined() return self.j end\n' ..
  '  def join() self.joins += 1 end end\n' ..
  'class h_stub var queue, last, auto, sends, result def init() self.queue = [] self.sends = 0 end def busy() return size(self.queue) > 0 end\n' ..
  '  def set_auto(a) self.auto = a end\n' ..
  '  def send_now() self.sends += 1 self.last = {"periods": 1, "uplinks": 1, "fcnt0": 7} return self.result end end\n' ..
  'global.lorawan = n_stub() global.lw_hist = h_stub() global.lw_hist.auto = !global.contains("lw_auto") || global.lw_auto\n')
sf.close()

import lp_uart_sml_battery
var B = lp_uart_sml_battery.driver_class
B.CONFIG = global._OUT + "/bat.json"
B.LOG = global._OUT + "/bat.csv"
var flag = global._OUT + "/stay_awake"
B.DEFAULTS["flag"] = flag
def fresh(cause)
  tasmota.cause = cause
  tasmota.timers = []
  tasmota.sent_cmds = []
  tasmota.ms = 1000
  ULP.slept = nil
  var b = B()
  b.dir = stub
  return b
end
def ticks(b, n) for i:1..n tasmota.ms += 90 b.every_100ms() end end

# ---- NTP math
tasmota.utc = 1797337685  tasmota.utc_ms = 671
var n = B.ntp_now()
check(n[0] == 1797337685 && n[1] == 671, "ntp_now from rtc_utc_ms: " + str(n))

# ---- maintenance boot: anchor while NTP is there, then the cycle after the window
tasmota.utc = T0  tasmota.utc_ms = 250
var b = fresh(0)
check(b.state == "awake" && !b.deep && b.window_end == 300000, "power-on: awake, 300 s window")
tasmota.run_timers()
check(global.lw_hist.auto == true && global.lorawan.fcnt_ram != nil, "sender loaded with its schedule, FCnt store set")
ticks(b, 12)
check(b.s_valid() && b.sget(B.S_OFF_S) == T0 - 5000000 - 2 && b.sget(B.S_OFF_MS) == 250, f"anchor: UTC - secIndex {b.sget(B.S_OFF_S)} s + {b.sget(B.S_OFF_MS)} ms (telegram age 2 s)")
check(b.sget(B.S_RATE) == 0, "LP timer rate is not measured while awake")
check(ULP.slept == nil && b.state == "awake", "no sleep inside the window")
# flag file blocks the cycle after the window
var ff = open(flag, "w") ff.write("1") ff.close()
tasmota.ms = 300000
ticks(b, 250)
check(ULP.slept == nil && b.state == "awake" && b.why == "flag file " + flag, "window over, flag file: stays awake (" + str(b.why) + ")")
os.remove(flag)
gpio.regs[0x01] = 0x85
ticks(b, 250)
check(ULP.slept != nil && b.state == "sleeping", "flag removed: sleeps")
var want = (T0 / 3600 + 1) * 3600 + 15 - T0   # a period was sent: the next boundary
check(ULP.slept >= want - 1 && ULP.slept <= want, f"sleep {ULP.slept} s to the next hour + 15 s (expected {want})")
check(gpio.regs[0x01] == 0x80 && gpio.log[-2] == [true, 1, 0x80] && gpio.log[-1] == [false, 1, 0x80], "radio: RegOpMode 0x80 written and read back by bit-bang")
check(((b.sget(B.S_CYCLES) >> 24) & 0xFF) == 0x80 && (b.sget(B.S_CYCLES) & 0xFFFF) == 1, "LP RAM: cycle 1, opmode 0x80")
check(global.lw_hist.sends == 1 && global.lw_hist.auto == false, "history flushed once before the sleep, schedule off")
check(ULP.mem[H + C.H_CAL_UTC] == T0 && ULP.mem[H + C.H_CAL_LT] == ULP.mem[H + C.H_NOW], "calibration point set when going to sleep")
var lf = open(B.LOG) var csv = lf.read() lf.close()
check(size(csv) > 20 && csv[-1] == "\n", "cycle logged: " + csv[0..-2])

# ---- deep-sleep wake one hour later, no NTP: time from LP RAM
def advance(s, sec_jump)
  ULP.mem[H + C.H_NOW] += s
  ULP.mem[H + C.H_NEXT] += s
  ULP.mem[C.SEC_INDEX_ADDR] += s + sec_jump
  ULP.mem[C.SEC_LT_ADDR] += s
end
var cyc_before = b.sget(B.S_CYCLES) & 0xFFFF
advance(3600, 0)
tasmota.utc = 0  tasmota.utc_ms = 0
b = fresh(4)
check(b.state == "cycle" && b.deep, "timer wake: cycle")
check(b.t_ref[3] == "sec" && b.t_ref[0] == T0 + 3600 && b.t_ref[1] == 250, f"rebuilt time {b.t_ref[0]}.{b.t_ref[1]} from secIndex (expected {T0 + 3600}.250)")
check(tasmota.sent_cmds.find("Time " + str(T0 + 3600)) != nil, "Tasmota clock set: " + str(tasmota.sent_cmds))
check(b.sget(B.S_RATE) == 1000 && sml.lt_rate == 1.0, "LP timer rate measured over the sleep: " + str(b.sget(B.S_RATE)))
tasmota.wifi_up = false
tasmota.run_timers()
check(global.lw_hist.auto == false && global.lw_hist.sends == 1 && b.phase == "hold", "sender without schedule, history sent, holding")
ticks(b, 30)
check(ULP.slept == nil, "hold: waits for WiFi")
tasmota.wifi_up = true
ticks(b, 30)
check(tasmota.sent_cmds.find("Time 0") != nil && b.ntp_req_ms != nil, "hold: clock given back to NTP")
tasmota.utc = b.now()[0]  tasmota.utc_ms = (b.now()[1] + 700) % 1000   # NTP says 0.7 s later (or 0.3 s earlier)
if b.now()[1] + 700 >= 1000 tasmota.utc += 1 end
tasmota.rules["Time#Set"]()
check(b.clock == "ntp" && b.ntp_diff_ms <= -650 && b.ntp_diff_ms >= -720, "rebuilt - NTP logged: " + str(b.ntp_diff_ms) + " ms")
ticks(b, 150)
check(ULP.slept == nil, "hold: still up 13 s after WiFi")
ticks(b, 100)
check(ULP.slept != nil && ULP.slept > 3500 && ULP.slept <= 3620, f"after the hold: sleeps {ULP.slept} s")
check((b.sget(B.S_CYCLES) & 0xFFFF) == cyc_before + 1, "cycle counter + 1")

# ---- the deep-sleep timer is fast: early wakes, correction
def wake_at(t, cause, hold)               # boot with the meter saying it is t (UTC)
  var d = t - (ULP.mem[C.SEC_INDEX_ADDR] + b.sget(B.S_OFF_S))
  advance(d, 0)
  tasmota.utc = 0
  B.DEFAULTS["hold_s"] = hold
  b = fresh(cause)
  B.DEFAULTS["hold_s"] = 20
  tasmota.wifi_up = false
  tasmota.run_timers()
  for i:1..25                             # no WiFi: a hold ends at wifi_wait_s (20 s); the meter runs on
    if ULP.slept != nil break end
    ticks(b, 11)
    if ULP.slept == nil advance(1, 0) end
  end
end
var hr = ((T0 + 2 * 3600) / 3600) * 3600  # an hour boundary
b.corr_set(0)
wake_at(hr + 3600 - 21, 4, 0)             # meant for hr + 3600 + 15: 36 s early (1 %)
var c1 = b.corr_get()
check(b.wake_err_ms < -35000 && b.wake_err_ms > -37500 && c1 > 9500 && c1 < 10500, f"timer wake {b.wake_err_ms} ms from the target: correction {c1} ppm")
check(ULP.slept >= 34 && ULP.slept <= 37, f"before the boundary: sleeps the rest ({ULP.slept} s), no period skipped")
wake_at(hr + 3600 - 12, 4, 20)            # early, and the boundary passes during the hold
check(ULP.slept >= 3 && ULP.slept <= 8, f"boundary passed during the hold: short sleep ({ULP.slept} s), the next wake sends")
b.corr_set(c1)
wake_at(hr + 3600 + 15, 4, 20)
check(ULP.slept >= 3610 && ULP.slept <= 3640, f"at the target: next sleep stretched to {ULP.slept} s")
wake_at(hr + 2 * 3600 + 3, 6, 0)          # LP core wake right after the boundary
check(b.corr_get() >= c1 - 300 && b.corr_get() <= c1 + 300, "LP wake: correction unchanged")
check(ULP.slept >= 3600 && ULP.slept <= 3660, f"3 s after the boundary, period sent: sleeps to the next one ({ULP.slept} s)")
tasmota.wifi_up = true

# ---- flag file created during the hold stops the cycle
advance(3600, 0)
tasmota.utc = 0
b = fresh(6)
tasmota.run_timers()
check(b.state == "cycle" && b.phase == "hold", "LP wake: cycle, holding")
check(b.cmd_stay("1") != nil && b.state == "awake", "BatStay 1 during the hold: awake")
ticks(b, 400)
check(ULP.slept == nil && global.lw_hist.auto == true, "stays awake with the flag, sender back on its schedule")
tasmota.rules["Time#Set"]()
os.remove(flag)
ticks(b, 150)
check(ULP.slept != nil, "flag removed: back to sleep")

# ---- the meter's secIndex jumped (meter restart): LP timer takes over
var truth = ULP.mem[C.SEC_INDEX_ADDR] + b.sget(B.S_OFF_S) + 3600
advance(3600, -500)
tasmota.utc = 0
b = fresh(4)
check(b.state == "cycle" && b.t_ref[3] == "lp (secIndex off)", "secIndex 500 s off: source " + str(b.t_ref[3]))
check(b.t_ref[0] >= truth - 30 && b.t_ref[0] <= truth + 30, f"LP timer time {b.t_ref[0] - truth} s from the truth")

# ---- no anchor: a deep-sleep wake stays awake
for i:0..7 ULP.mem[H + C.H_SCRATCH + i] = 0 end
tasmota.utc = 0
b = fresh(4)
check(b.state == "awake" && b.why == "no time anchor in LP RAM", "no anchor: awake (" + str(b.why) + ")")
ticks(b, 300)
check(ULP.slept == nil, "... and no sleep without NTP")

# ---- an error in a step leaves the board awake
advance(100, 500)
tasmota.utc = T0 + 4 * 3600  tasmota.utc_ms = 0
b = fresh(0)
tasmota.run_timers()
ticks(b, 12)
tasmota.utc = 0
b = fresh(4)
b.dir = global._OUT + "/nowhere/"
tasmota.run_timers()
ticks(b, 400)
check(b.fatal && b.state == "awake" && ULP.slept == nil, "sender can't be loaded: awake, no sleep (" + str(b.why) + ")")

# ---- FCnt store with the real node
var N0 = compile(global._OUT + "/lorawan_node.be", "file")()
check(N0.err != nil, "node without keys: " + str(N0.err))
class node_t : classof(N0)
  var saves
  def init() self.st = {} self.saves = 0 end
  def save() self.saves += 1 end
end
var N = node_t()
N.st = {"fcnt": 33}
check(N.fcnt_next() == 33, "no store: FCnt from the file")
N.fcnt_take(33)
check(N.st["fcnt"] == 34, "no store: file + 1 per uplink")
N.fcnt_ram = lp_uart_sml_battery.fcnt_store(b)
check(N.fcnt_next() == 34, "store empty: continues at the file's value")
N.saves = 0
var fc
for i:1..40
  fc = N.fcnt_next()
  N.fcnt_take(fc)
end
var writes = N.saves
check(fc == 73 && writes == 2 && N.st["fcnt"] == 98, f"40 uplinks: FCnt 34..{fc}, {writes} file writes, ceiling {N.st['fcnt']}")
b.sset(B.S_FCNT, 0)
check(N.fcnt_next() == 98, "LP RAM lost: jumps ahead to the ceiling")
b.sset(B.S_FCNT, 5 + 1)
check(N.fcnt_next() == 98, "stale LP RAM value from another session: ignored")

if global._fails == 0 print("all passed") else print(f"{global._fails} FAILED") end
