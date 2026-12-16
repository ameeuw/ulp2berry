# Battery flow for the LP UART SML reader: wake, send, deep sleep
#
# The LP core records the meter while the HP core is in deep sleep
# (lp_uart_sml.be). This file runs the HP side of each wake:
#
#   deep-sleep wake (timer or LP core, tasmota.wakeup_cause() 4 or 6):
#     set Tasmota's clock from LP RAM (no NTP needed), send the unread history
#     over LoRaWAN (join only without a session), put the SX127x to sleep,
#     ULP.sleep() until `offset_s` after the next multiple of `period_s`.
#   any other boot (power-on, Restart, exception): stay awake with WiFi for
#     `maint_s`, then enter the cycle.
#
# It never sleeps while the flag file exists (default /stay_awake), while the
# LP core is not confirmed running, without a time anchor, or after any error
# in this file: then the board stays awake with WiFi.
#
# Stop the cycle:  BatStay 1   (creates the flag file; any way to create it works)
# Resume:          BatStay 0   (sleeps within ~10 s once the maintenance window is over)
# After a deep-sleep wake the board stays up for `hold_s` after WiFi connected,
# so one request can stop it. hold_s 0 sleeps as soon as the uplink is out.
#
# Commands:
#   BatFlow                 status
#   BatFlow {"hold_s":20}   settings, saved in /lp_uart_sml_battery.json (defaults below);
#                           {"fast":2}: the next 2 wakes skip the hold (kept in LP RAM, not saved)
#   BatStay [0|1]           remove/create the flag file
#   BatSleep                end the maintenance window now
#
# Time without NTP: while NTP is there (maintenance window) the offset between
# UTC and the meter's seconds index is kept in LP RAM. After a wake:
# UTC = secIndex of the last telegram + offset + its age by the LP timer.
# Checked against the LP timer since the board went to sleep; if they disagree
# or the meter is silent, the LP timer is used. With `ntp_check` the clock is
# given back to NTP after the uplink and the difference is logged (test with
# WiFi on).
#
# LP timer rate: the RC oscillator ran about 2 % faster while the HP core
# slept than while it was awake (C6 test board). So the rate is measured over
# each sleep: the driver's calibration point (H_CAL_UTC/H_CAL_LT) is set when
# the board goes to sleep and read at the wake. That rate sets the LP core's
# interval length for the next sleep and checks the secIndex time.
#
# Wake time: the deep-sleep timer runs on the RC oscillator and was about 1 %
# fast on the test board (36 s per hour). Each timer wake compares the boot
# time with the wake it was meant for and corrects the next sleep length. A
# wake before the period boundary finds no complete period and sleeps the
# rest (two short wakes instead of one).
#
# LP RAM: 8 words in the unused column slots of the history ring header
# (lp_uart_sml.be H_SCRATCH, needs a ring with at most 4 columns):
#   0 magic  1 UTC - secIndex (s)  2 ... and ms (bits 0-9) | deep-sleep timer correction in ppm (signed, bits 10-31)
#   3 UTC of that anchor
#   4 LP time units per 1000 s, measured over the last sleep  5 next LoRaWAN FCnt + 1 (0: none)
#   6 cycles (bits 0-15) | fast wakes left (16-23) | RegOpMode read back before the last sleep (24-31)
#   7 awake time of the last cycle (bits 0-15) | longest (16-31), in 10 ms
# With `log` one CSV line per cycle goes to /lp_uart_sml_battery.csv (columns: see
# log_cycle; the file starts again at 6 KB).
#
# Radio sleep: Tasmota's LoRa driver has no sleep command, so RegOpMode is
# written by bit-banged SPI on the driver's pins right before ULP.sleep().
# That detaches the pins from the SPI peripheral, which is fine because deep
# sleep follows and the driver sets everything up again at the wake (it also
# resets the chip). NSS is not held during deep sleep; lora/extra/preinit.be
# reads RegOpMode at the next boot before the driver does.

import strict
import global
import json
import path

var lp_uart_sml_battery = module('lp_uart_sml_battery')

# FCnt store for lorawan_node.be (fcnt_ram): one word in LP RAM, value + 1
class lp_uart_sml_battery_fcnt
  var b
  def init(b) self.b = b end
  def get()
    if !self.b.s_valid() return nil end
    var v = self.b.sget(self.b.S_FCNT)
    return v > 0 ? v - 1 : nil
  end
  def set(v)
    if !self.b.s_init() return false end
    self.b.sset(self.b.S_FCNT, v + 1)
    return true
  end
end

class lp_uart_sml_battery_class
  static CONFIG = "/lp_uart_sml_battery.json"
  static LOG = "/lp_uart_sml_battery.csv"
  static LOG_MAX = 6000                       # bytes (about 70 cycles), then the file starts again
  static DEFAULTS = {
    "enabled": true,        # false: never sleep
    "maint_s": 300,         # awake after a boot that is not a deep-sleep wake
    "hold_s": 20,           # after a deep-sleep wake: stay up this long after WiFi connected (0: no hold)
    "wifi_wait_s": 20,      # ... and give up waiting for WiFi after this uptime
    "period_s": 3600,       # wake every period_s (UTC grid) ...
    "offset_s": 15,         # ... plus this, so the LP core has closed its interval
    "tx_timeout_s": 45,     # join + uplinks must be done by then, else sleep and retry next time
    "ntp_check": true,      # after the uplink: back to NTP, log rebuilt time - NTP
    "log": true,            # one CSV line per cycle (one flash write)
    "flag": "/stay_awake"
  }
  static MAGIC = 0x42415431
  static S_MAGIC = 0  static S_OFF_S = 1  static S_OFF_MS = 2  static S_ANCHOR = 3
  static S_RATE = 4  static S_FCNT = 5  static S_CYCLES = 6  static S_AWAKE = 7
  static VALID_UTC = 1600000000

  var cfg
  var sml                   # the lp_uart_sml driver
  var dir                   # where the .be files are (tapp or "/")
  var cause                 # tasmota.wakeup_cause()
  var deep                  # this boot is a deep-sleep wake
  var state                 # "awake", "cycle", "sleeping"
  var phase                 # in a cycle: "join", "tx", "hold"
  var why                   # why the board is awake (text)
  var fatal                 # an error: stay awake until the next boot
  var window_end            # millis: no sleep before
  var no_hold               # this cycle sleeps right after the uplink
  var t_ref                 # own clock: [utc s, ms, millis, source, age of the last telegram ms]
  var clock                 # Tasmota's clock: "none", "rebuilt", "ntp"
  var set_ms                # millis of our "Time <epoch>"
  var ntp_req_ms            # millis of "Time 0" after it
  var ntp_diff_ms           # rebuilt time - NTP
  var wifi_ms               # millis when WiFi was first seen up
  var deadline              # millis: end of join/tx
  var done_ms               # millis when the uplinks were out
  var sent                  # summary of this cycle's send
  var send_utc              # when this wake looked for history to send
  var probe                 # global._lora_probe from preinit.be
  var anchor_ms             # millis of the last anchor update
  var last_s                # last every-second tick (millis / 1000)
  var aligned
  var wake_err_ms           # timer wake: boot time - target (negative: early)

  def init()
    self.state = "awake"
    self.why = "starting"
    self.fatal = false
    self.clock = "none"
    self.window_end = 0
    self.no_hold = false
    self.cfg = {}
    for k:self.DEFAULTS.keys() self.cfg[k] = self.DEFAULTS[k] end
    self.dir = size(tasmota.wd) ? tasmota.wd : "/"
    try
      self.start()
    except .. as e, m
      self.fail(f"start: {e} {m}")
    end
    tasmota.add_driver(self)
  end

  #####################################################################
  # Start
  #####################################################################

  def start()
    self.load_cfg()
    self.cause = tasmota.wakeup_cause()
    self.deep = self.cause == 4 || self.cause == 6
    if global.contains("_lora_probe") self.probe = global._lora_probe end
    import lp_uart_sml
    self.sml = lp_uart_sml.lp_uart_sml
    tasmota.add_rule("Time#Set", def () self.on_time() end, "lp_uart_sml_battery")
    tasmota.add_rule("Time#Initialized", def () self.on_time() end, "lp_uart_sml_battery")
    if tasmota.rtc()["utc"] > self.VALID_UTC self.clock = "ntp" end
    var no = self.deep ? self.no_sleep() : "not a deep-sleep wake"
    if no == nil && self.sml.lp_state != "attached" no = "LP binary was loaded at a deep-sleep wake" end
    var t = nil
    if no == nil && self.clock != "ntp"
      t = self.time_rebuild()
      if t == nil no = "no time anchor in LP RAM" end
    end
    if no != nil
      # maintenance: everything as without this file (scheduler on), sleep later
      self.why = no
      if !self.deep self.window_end = self.cfg["maint_s"] * 1000 end
      log(f"BAT: awake ({no}), wake cause {self.cause}", 2)
      self.later(def () self.load_lora(true) end)
      return
    end
    self.state = "cycle"
    self.no_hold = ((self.sget(self.S_CYCLES) >> 16) & 0xFF) > 0     # BatFlow {"fast":n}
    if t != nil
      if t[3] == "sec" self.rate_measure(t) end
      self.set_time(t)
      if self.cause == 4 self.corr_update(t) end
    else
      self.ref_ntp()
    end
    # the driver's rate for the moments it has no better one (not the nominal rate)
    if self.sleep_rate() != nil self.sml.lt_rate = self.sleep_rate() end
    self.aligned = self.sml.hist_align(self.now()[0], self.sleep_rate())
    self.later(def ()
      self.load_lora(false)
      self.send_start()
    end)
  end

  # Run f after the autoexec has returned: each Berry call from Tasmota has a
  # time limit (USE_BERRY_TIMEOUT), and compiling everything in one would hit it
  def later(f)
    tasmota.set_timer(0, def () self.step(f) end)
  end

  def load_cfg()
    if !path.exists(self.CONFIG) return end
    var f = open(self.CONFIG, "r")
    var j = json.load(f.read())
    f.close()
    if !isinstance(j, map) return end
    for k:self.DEFAULTS.keys()
      if j.contains(k) && type(j[k]) == type(self.DEFAULTS[k]) self.cfg[k] = j[k] end
    end
    if self.cfg["period_s"] < 60 self.cfg["period_s"] = 60 end
  end

  # The LoRaWAN node and the history sender; auto: with its own schedule
  def load_lora(auto)
    global.lw_auto = auto
    var wd = tasmota.wd
    tasmota.wd = self.dir == "/" ? "" : self.dir
    try
      compile(self.dir + "lp_uart_sml_lorawan.be", "file")()
    except .. as e, m
      tasmota.wd = wd
      raise e, m
    end
    tasmota.wd = wd
    global.lorawan.fcnt_ram = lp_uart_sml_battery_fcnt(self)
  end

  #####################################################################
  # LP RAM scratch words
  #####################################################################

  def sget(i) return self.sml.hget(self.sml.H_SCRATCH + i) end
  def sset(i, v) self.sml.hset(v, self.sml.H_SCRATCH + i) end

  def s_usable()
    return self.sml != nil && self.sml.lp_running && self.sml.hist_running() &&
           self.sml.hist_geom()["cols"] <= self.sml.H_SCRATCH_MAX_COLS
  end

  def s_valid() return self.s_usable() && self.sget(self.S_MAGIC) == self.MAGIC end

  # deep-sleep timer correction in ppm (positive: the timer is fast, sleep longer)
  def corr_get() return self.s_valid() ? (self.sget(self.S_OFF_MS) >> 10) : 0 end
  def corr_set(c)
    if c > 80000 c = 80000 end
    if c < -80000 c = -80000 end
    self.sset(self.S_OFF_MS, (self.sget(self.S_OFF_MS) & 0x3FF) | (c << 10))
  end

  # A timer wake: how far from its target (offset_s after a multiple of
  # period_s) did the board boot? t: the rebuilt time. Corrects the next sleeps.
  def corr_update(t)
    var P = self.cfg["period_s"]
    var boot_ms = t[1] - t[2] - 350                # ms after t[0]; ~350 ms from the wake to millis() = 0
    var rel = (t[0] - self.cfg["offset_s"]) % P    # s after the last target
    var e                                          # ms, positive: early
    if rel > P / 2
      e = (P - rel) * 1000 - boot_ms
    else
      e = -(rel * 1000 + boot_ms)
    end
    self.wake_err_ms = -e
    var lim = P * 100                              # 10 % of the period, else it was not a wake at the target
    if lim > 2000000 lim = 2000000 end
    if e > lim || e < -lim return end
    self.corr_set(self.corr_get() + e * 1000 / P)
  end

  def s_init()
    if self.s_valid() return true end
    if !self.s_usable() return false end
    for i:1..self.sml.H_SCRATCH_WORDS-1 self.sset(i, 0) end
    self.sset(self.S_MAGIC, self.MAGIC)
    return true
  end

  #####################################################################
  # Time
  #####################################################################

  # LP time units per s while the HP core sleeps (measured over the last sleep), nil if not known yet
  def sleep_rate()
    var r = self.s_valid() ? self.sget(self.S_RATE) : 0
    return self.rate_ok(r) ? r / 1000.0 : nil
  end

  def rate()
    var r = self.sleep_rate()
    return r != nil ? r : self.sml.lt_per_s()
  end

  # stored rate (units per 1000 s) plausible: nominal / 2 .. nominal * 2
  def rate_ok(r)
    var n = self.sml.LT_NOMINAL
    return r > n * 500 && r < n * 2000
  end

  # The meter's seconds index: [secIndex of the last telegram, its age in ms], nil without one
  def sec_read()
    var s = self.sml
    var k = 0
    while k < 4
      var slt = s.get_int(s.SEC_LT_ADDR)
      var sec = s.get_int(s.SEC_INDEX_ADDR)
      var fl = s.get_int(s.SEC_FLAGS_ADDR)
      var now = s.lt_now()
      if s.get_int(s.SEC_LT_ADDR) == slt
        if !(fl & 2) return nil end
        return [sec, int((now - slt) * 1000.0 / self.rate())]
      end
      k += 1
    end
    return nil
  end

  # NTP time [s, ms] from tasmota.rtc_utc_ms() (ms since 1970 as 3 16-bit limbs:
  # 65536 = 65 * 1000 + 536, 2^32 = 4294967 * 1000 + 296)
  static def ntp_now()
    var b = tasmota.rtc_utc_ms(bytes(8))
    var a = b.get(0, 2)
    var m = b.get(2, 2)
    var c = b.get(4, 2)
    var rem = a + m * 536 + c * 296
    return [m * 65 + c * 4294967 + rem / 1000, rem % 1000]
  end

  # Keep UTC - secIndex in LP RAM (the clock is NTP's). -> true if stored
  def anchor_set()
    if self.clock != "ntp" || !self.s_init() return false end
    var r = self.sec_read()
    var n = self.ntp_now()
    if r == nil || r[1] > 5000 || n[0] < self.VALID_UTC return false end
    var x = n[1] - r[1]
    var off = n[0] - r[0]
    while x < 0
      x += 1000
      off -= 1
    end
    self.sset(self.S_OFF_S, off)
    self.sset(self.S_OFF_MS, x | (self.corr_get() << 10))
    self.sset(self.S_ANCHOR, n[0])
    self.anchor_ms = tasmota.millis()
    return true
  end

  # Going to sleep: the calibration point is now, so the wake measures the sleep
  def cal_mark()
    var s = self.sml
    s.hset(self.now()[0], s.H_CAL_UTC)
    s.hset(s.lt_now(), s.H_CAL_LT)
  end

  # After a wake, t = the rebuilt time: LP timer rate over the sleep
  def rate_measure(t)
    var s = self.sml
    var cu = s.hget(s.H_CAL_UTC)
    var cl = s.hget(s.H_CAL_LT)
    if cu < self.VALID_UTC || cl == 0 || t[0] - cu < 120 return end
    var r = real(s.lt_now() - cl) / (t[0] - cu)
    if self.rate_ok(int(r * 1000)) self.sset(self.S_RATE, int(r * 1000 + 0.5)) end
  end

  # UTC from LP RAM: [s, ms, millis, source, telegram age ms] or nil
  def time_rebuild()
    if !self.s_valid() || self.sget(self.S_ANCHOR) < self.VALID_UTC return nil end
    var s = self.sml
    var m = tasmota.millis()
    var r = self.sec_read()
    var t = nil
    if r != nil
      var ms = (self.sget(self.S_OFF_MS) & 0x3FF) + r[1]
      t = [r[0] + self.sget(self.S_OFF_S) + ms / 1000, ms % 1000, m, "sec", r[1]]
    end
    var sr = self.sget(self.S_RATE)
    var cu = s.hget(s.H_CAL_UTC)
    var cl = s.hget(s.H_CAL_LT)
    if self.rate_ok(sr) && cu > self.VALID_UTC && cl != 0
      var el = int((s.lt_now() - cl) * 1000.0 / sr)       # s since the calibration point
      var tol = 10 + el / 100
      if el >= 0 && (t == nil || t[0] - (cu + el) > tol || (cu + el) - t[0] > tol)
        t = [cu + el, 0, m, t == nil ? "lp" : "lp (secIndex off)", r != nil ? r[1] : nil]
      end
    end
    return t
  end

  # Set Tasmota's clock (this turns NTP off until "Time 0")
  def set_time(t)
    self.t_ref = t
    var n = self.now()
    tasmota.cmd("Time " + str(n[0] + (n[1] >= 500 ? 1 : 0)), true)
    self.clock = "rebuilt"
    self.set_ms = tasmota.millis()
  end

  def ref_ntp()
    var n = self.ntp_now()
    self.t_ref = [n[0], n[1], tasmota.millis(), "ntp", nil]
  end

  # own clock: [utc s, ms]
  def now()
    var d = tasmota.millis() - self.t_ref[2] + self.t_ref[1]
    return [self.t_ref[0] + d / 1000, d % 1000]
  end

  # Time#Set / Time#Initialized: after our "Time 0" that is the NTP sync
  def on_time()
    if self.clock == "ntp" return end
    if self.clock == "rebuilt"
      if self.ntp_req_ms == nil || tasmota.millis() - self.ntp_req_ms < 100 return end
      var n = self.ntp_now()
      var o = self.now()
      self.ntp_diff_ms = (o[0] - n[0]) * 1000 + (o[1] - n[1])
      log(f"BAT: rebuilt time - NTP = {self.ntp_diff_ms} ms ({self.t_ref[3]})", 2)
    end
    if tasmota.rtc()["utc"] > self.VALID_UTC self.clock = "ntp" end
  end

  def ntp_back()
    if self.clock != "rebuilt" || self.ntp_req_ms != nil return end
    tasmota.cmd("Time 0", true)
    self.ntp_req_ms = tasmota.millis()
  end

  #####################################################################
  # Cycle: send, hold, sleep
  #####################################################################

  # nil if the board may sleep, else the reason
  def no_sleep()
    if self.fatal return self.why end
    if !self.cfg["enabled"] return "disabled in " + self.CONFIG end
    if path.exists(self.cfg["flag"]) return "flag file " + self.cfg["flag"] end
    var s = self.sml
    if s == nil return "lp_uart_sml not loaded" end
    if !s.lp_running return "LP core not running" end
    if !s.lp_core_alive() return "LP core does not answer" end
    if !s.hist_running() return "history ring not running" end
    if s.hist_geom()["cols"] > s.H_SCRATCH_MAX_COLS return "more than 4 history columns" end
    return nil
  end

  def send_start()
    var node = global.lorawan
    if node.err != nil raise "lorawan_error", node.err end
    self.deadline = tasmota.millis() + self.cfg["tx_timeout_s"] * 1000
    self.sent = {}
    if node.joined()
      self.send_hist()
    else
      self.phase = "join"
      node.on_join = def () self.step(def () self.send_hist() end) end
      node.join()
    end
  end

  def send_hist()
    global.lorawan.on_join = nil
    self.send_utc = self.now()[0]
    var e = global.lw_hist.send_now()
    if e != nil self.sent["note"] = e end
    self.phase = "tx"
    self.tx_poll()
  end

  def tx_poll()
    if global.lw_hist.busy() return end
    var l = global.lw_hist.last
    if l != nil
      for k:["periods", "uplinks", "err", "fcnt0"]
        if l.contains(k) self.sent[k] = l[k] end
      end
    end
    self.tx_done()
  end

  def tx_done()
    self.done_ms = tasmota.millis()
    self.phase = "hold"
    var note = self.sent.find("note")
    note = note != nil ? ", " + note : ""
    log(f"BAT: uplinks done after {self.done_ms} ms: {self.sent.find('periods', 0)} period(s), {self.sent.find('uplinks', 0)} uplink(s){note}", 2)
    self.hold_poll()
  end

  def wifi_up()
    var w = tasmota.wifi()
    return w.find("up", false) || w.contains("ip")
  end

  def hold_poll()
    var ms = tasmota.millis()
    var hold = self.no_hold ? 0 : self.cfg["hold_s"]
    if hold > 0
      if self.wifi_ms == nil
        if self.wifi_up()
          self.wifi_ms = ms
        elif ms < self.cfg["wifi_wait_s"] * 1000
          return
        end
      end
      if self.wifi_ms != nil
        if self.cfg["ntp_check"] && self.set_ms != nil && ms - self.set_ms >= 1500 self.ntp_back() end
        if ms - self.wifi_ms < hold * 1000 return end
      end
    end
    self.go_sleep()
  end

  # Seconds to sleep: until offset_s after the next multiple of period_s. The
  # last boundary is served if this wake looked for history at least
  # offset_s / 2 after it (the LP core closes its interval a few s after the
  # boundary at most) or sent a period after it. If not (the wake came early
  # and the boundary passed during the hold), the sleep is short and the next
  # wake sends. Stretched by the timer correction.
  def sleep_seconds()
    var P = self.cfg["period_s"]
    var O = self.cfg["offset_s"]
    var t = self.now()[0]
    var last_b = (t / P) * P
    var served = t - last_b >= O / 2               # no send attempt (error, timeout): by the clock, never a short loop
    if self.send_utc != nil
      served = self.send_utc >= last_b + O / 2 ||
               (self.send_utc >= last_b && self.sent != nil && self.sent.find("periods", 0) > 0)
    end
    var n = (served ? P : 0) + last_b + O - t
    if n < 3 n = 3 end
    n += (n * (self.corr_get() / 100)) / 10000
    return n
  end

  def go_sleep()
    var no = self.no_sleep()
    if no == nil && (self.t_ref == nil || self.t_ref[0] < self.VALID_UTC) no = "no time" end
    if no == nil && !self.s_init() no = "LP RAM scratch not usable" end
    if no != nil
      self.stay(no)
      return
    end
    import ULP
    var n = self.sleep_seconds()
    var w6 = self.sget(self.S_CYCLES)
    var cycles = ((w6 & 0xFFFF) + 1) & 0xFFFF
    var fast = (w6 >> 16) & 0xFF
    if self.no_hold && self.deep && fast > 0 fast -= 1 end
    self.state = "sleeping"
    if self.cfg["log"] self.log_cycle(cycles, n) end
    log(f"BAT: cycle {cycles}, sleeping {n} s", 2)
    self.cal_mark()
    var op = self.radio_sleep()
    self.sset(self.S_CYCLES, cycles | (fast << 16) | ((op & 0xFF) << 24))
    var a = tasmota.millis() / 10
    if a > 0xFFFF a = 0xFFFF end
    var mx = (self.sget(self.S_AWAKE) >> 16) & 0xFFFF
    if self.deep && a > mx mx = a end
    self.sset(self.S_AWAKE, a | (mx << 16))
    ULP.sleep(n)
    # ULP.sleep() does not return; the SPI pins are detached now
    tasmota.cmd("Restart 1", true)
  end

  # RegOpMode = LoRa sleep by bit-banged SPI on the LoRa driver's pins.
  # -> RegOpMode read back (0x80), 0xFF without the pins
  def radio_sleep()
    import gpio
    var nss = -1, sck = -1, mosi = -1, miso = -1
    try
      nss = gpio.pin(gpio.LORA_CS)
      sck = gpio.pin(gpio.SPI_CLK)
      mosi = gpio.pin(gpio.SPI_MOSI)
      miso = gpio.pin(gpio.SPI_MISO)
    except ..
    end
    if nss < 0 || sck < 0 || mosi < 0 || miso < 0 return 0xFF end
    def xfer(w)
      gpio.digital_write(sck, 0)
      gpio.digital_write(nss, 0)
      var r = 0
      for i:0..15
        gpio.digital_write(mosi, (w >> (15 - i)) & 1)
        gpio.digital_write(sck, 1)
        r = (r << 1) | gpio.digital_read(miso)
        gpio.digital_write(sck, 0)
      end
      gpio.digital_write(nss, 1)
      return r & 0xFF
    end
    gpio.digital_write(nss, 1)
    gpio.pin_mode(sck, gpio.OUTPUT)
    gpio.pin_mode(mosi, gpio.OUTPUT)
    gpio.pin_mode(miso, gpio.INPUT)
    xfer(0x8180)
    return xfer(0x0100)
  end

  # utc,cause,cycle,awake_ms,done_ms,time_src,tel_age_ms,ntp_diff_ms,probe,periods,uplinks,fcnt0,note,sleep_s,wake_err_ms
  def log_cycle(cycles, n)
    try
      if path.exists(self.LOG)
        var g = open(self.LOG, "r")
        var sz = g.size()
        g.close()
        if sz > self.LOG_MAX path.remove(self.LOG) end
      end
      var s = self.sent != nil ? self.sent : {}
      def v(x) return x == nil ? "" : str(x) end
      var pr = self.probe != nil && self.probe[0] != nil ? f"{self.probe[0]:02X}" : ""
      var note = v(s.find("err", s.find("note")))
      var f = open(self.LOG, "a")
      f.write(f"{self.now()[0]},{self.cause},{cycles},{tasmota.millis()},{v(self.done_ms)},{self.t_ref[3]},{v(self.t_ref[4])},{v(self.ntp_diff_ms)},{pr},{v(s.find('periods'))},{v(s.find('uplinks'))},{v(s.find('fcnt0'))},{note},{n},{v(self.wake_err_ms)}\n")
      f.close()
    except .. as e, m
      log(f"BAT: log failed: {e} {m}", 2)
    end
  end

  #####################################################################
  # Awake: maintenance window, anchor, leave for the cycle
  #####################################################################

  # Leave the cycle (or never enter it) and behave like a board without this file
  def stay(why)
    self.why = why
    if self.state != "awake"
      self.state = "awake"
      self.phase = nil
      log(f"BAT: awake ({why})", 2)
      self.ntp_back()
      if global.contains("lw_hist") && global.lw_hist != nil global.lw_hist.set_auto(true) end
    end
  end

  def fail(why)
    self.fatal = true
    log(f"BAT: error, staying awake: {why}", 1)
    self.why = "error: " + why
    try
      self.stay(self.why)
    except ..
      self.state = "awake"
    end
  end

  def step(f)
    try
      f()
    except .. as e, m
      self.fail(f"{e} {m}")
    end
  end

  # From awake into the cycle: flush what is complete, then sleep without a hold
  def enter_cycle()
    self.ref_ntp()
    self.anchor_set()
    self.aligned = self.sml.hist_align(self.t_ref[0], self.sleep_rate())
    global.lw_hist.set_auto(false)
    self.state = "cycle"
    self.no_hold = true
    log("BAT: entering the sleep cycle", 2)
    if global.lw_hist.busy()
      self.deadline = tasmota.millis() + self.cfg["tx_timeout_s"] * 1000
      self.sent = {}
      self.phase = "tx"
    else
      self.send_start()
    end
  end

  def every_100ms()
    if self.fatal return end
    self.step(def () self.tick() end)
  end

  def tick()
    var ms = tasmota.millis()
    if self.state == "cycle"
      if self.phase == "join" || self.phase == "tx"
        if ms - self.deadline > 0
          self.sent["note"] = self.phase + " timeout"
          global.lw_hist.queue = []
          self.tx_done()
        elif self.phase == "tx"
          self.tx_poll()
        end
      elif self.phase == "hold"
        self.hold_poll()
      end
    end
    if ms / 1000 == self.last_s return end
    self.last_s = ms / 1000
    if self.state == "cycle"
      # the flag file stops the cycle at any point
      if path.exists(self.cfg["flag"]) self.stay("flag file " + self.cfg["flag"]) end
      return
    end
    if self.state != "awake" return end
    if self.clock == "none" && tasmota.rtc()["utc"] > self.VALID_UTC self.clock = "ntp" end
    if self.clock == "ntp" && (self.anchor_ms == nil || ms - self.anchor_ms >= 60000) self.anchor_set() end
    if self.last_s % 10 != 0 || ms - self.window_end < 0 return end
    var no = self.no_sleep()
    if no == nil && self.clock != "ntp" no = "waiting for NTP" end
    if no == nil && !self.s_valid() no = "no time anchor yet" end
    if no != nil
      self.why = no
      return
    end
    self.enter_cycle()
  end

  #####################################################################
  # Status, commands
  #####################################################################

  def status()
    var ms = tasmota.millis()
    var s = {"state": self.state, "phase": self.phase, "why": self.state == "awake" ? self.why : nil, "wake_cause": self.cause,
             "deep_sleep_wake": self.deep, "uptime_ms": ms, "clock": self.clock, "cfg": self.cfg, "probe": self.probe,
             "done_ms": self.done_ms, "sent": self.sent, "ntp_diff_ms": self.ntp_diff_ms, "aligned": self.aligned,
             "wake_err_ms": self.wake_err_ms}
    if self.state == "awake" && !self.fatal
      var left = (self.window_end - ms) / 1000
      s["window_left_s"] = left > 0 ? left : 0
    end
    if self.t_ref != nil
      s["time"] = {"utc": self.now()[0], "src": self.t_ref[3], "telegram_age_ms": self.t_ref[4]}
    end
    if self.sml != nil && self.s_valid()
      var w6 = self.sget(self.S_CYCLES)
      var w7 = self.sget(self.S_AWAKE)
      var f = self.sget(self.S_FCNT)
      s["lp_ram"] = {"anchor_utc": self.sget(self.S_ANCHOR), "utc_minus_secindex": self.sget(self.S_OFF_S),
                     "off_ms": self.sget(self.S_OFF_MS) & 0x3FF, "sleep_corr_ppm": self.corr_get(),
                     "lt_rate": self.sget(self.S_RATE) / 1000.0,
                     "fcnt": f > 0 ? f - 1 : nil, "cycles": w6 & 0xFFFF, "fast": (w6 >> 16) & 0xFF,
                     "last_opmode": (w6 >> 24) & 0xFF, "last_awake_ms": (w7 & 0xFFFF) * 10,
                     "max_awake_ms": ((w7 >> 16) & 0xFFFF) * 10}
    end
    return s
  end

  def cmd_flow(payload_json)
    if isinstance(payload_json, map)
      var save = false
      for k:payload_json.keys()
        if k == "fast"
          if self.s_init()
            var n = int(payload_json[k])
            if n < 0 n = 0 end
            if n > 24 n = 24 end
            self.sset(self.S_CYCLES, (self.sget(self.S_CYCLES) & 0xFF00FFFF) | (n << 16))
          end
        elif self.DEFAULTS.contains(k) && type(payload_json[k]) == type(self.DEFAULTS[k])
          self.cfg[k] = payload_json[k]
          save = true
        end
      end
      if self.cfg["period_s"] < 60 self.cfg["period_s"] = 60 end
      if save
        var f = open(self.CONFIG, "w")
        f.write(json.dump(self.cfg))
        f.close()
      end
    end
    return json.dump({"BatFlow": self.status()})
  end

  def cmd_stay(payload)
    var flag = self.cfg["flag"]
    if payload == "1"
      var f = open(flag, "w")
      f.write("1")
      f.close()
      if self.state == "cycle" self.stay("flag file " + flag) end
    elif payload == "0"
      path.remove(flag)
    end
    return json.dump({"BatStay": path.exists(flag) ? 1 : 0, "state": self.state})
  end
end

lp_uart_sml_battery.fcnt_store = lp_uart_sml_battery_fcnt
lp_uart_sml_battery.driver_class = lp_uart_sml_battery_class

if tasmota
  var b = lp_uart_sml_battery_class()
  lp_uart_sml_battery.battery = b
  global.lp_uart_sml_battery = b
  def bat_cmd(fn)
    return def (cmd, idx, payload, payload_json)
      try
        tasmota.resp_cmnd(fn(payload, payload_json))
      except .. as e, m
        tasmota.resp_cmnd(json.dump({cmd: f"error: {e} {m}"}))
      end
    end
  end
  tasmota.add_cmd("BatFlow", bat_cmd(def (payload, payload_json) return b.cmd_flow(payload_json) end))
  tasmota.add_cmd("BatStay", bat_cmd(def (payload, payload_json) return b.cmd_stay(payload) end))
  tasmota.add_cmd("BatSleep", bat_cmd(def (payload, payload_json)
    b.window_end = tasmota.millis()
    return json.dump({"BatSleep": b.fatal ? "refused: " + b.why : "window ended", "state": b.state})
  end))
end

return lp_uart_sml_battery
