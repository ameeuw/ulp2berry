# LP UART SML history as LoRaWAN uplinks
#
# Every `interval` minutes encodes the unread history records with
# lp_uart_sml_lora.be (format 1, hourly or daily periods, only complete ones)
# and sends them as unconfirmed uplinks on FPort 10, one after the other.
# After the last payload the ring's read index moves past the records of the
# sent periods; the rest stays for the next run.
#
# The LoRaWAN node is the LoRaWAN app `lorawan.tapp` from ameeuw/tasmota-extras
# (apps/lorawan): it owns the radio, the keys (/lorawan_keys.json), the session
# (/lorawan_state.json), joins and the duty cycle; this file only uses its API
# (global.lorawan, api 1). The app is looked up each time it is used (Tasmota
# loads the .tapp files in directory order, so it may load after this file),
# and a send while it is not joined makes it join (the run is tried again at
# the next interval, or with LwHistSend).
# Load after the demo: Br load("/lp_uart_sml.autoexec.be") then
#                      Br load("/lp_uart_sml_lorawan.be")
#
# Commands:
#   LwHist                                       status
#   LwHist {"interval":60,"period":3600,"max":51}  settings (saved in /lp_uart_sml_lorawan.json)
#   LwHistSend                                   send now (the schedule stays)

import strict
import global
import json
import introspect

class lp_uart_sml_lorawan
  static FPORT = 10
  static MIN_API = 1
  static CFG = "/lp_uart_sml_lorawan.json"
  static DEFAULTS = {"interval": 60, "period": 3600, "max": 51}
  var app                                    # the LoRaWAN app our handler is registered with
  var cb
  var queue                                  # payloads still to send in this run
  var run_info                               # {"next_seq", "periods", "t0", "records", ...}
  var last                                   # summary of the last run
  var runs
  var hist                                   # saved settings

  def init()
    self.queue = []
    self.runs = 0
    self.hist = {}
    try
      var f = open(self.CFG, "r")
      var o = json.load(f.read())
      f.close()
      if isinstance(o, map) self.hist = o end
    except ..
    end
    self.cb = def (ev, info) self.on_event(ev, info) end
    self.schedule(30000)
  end

  def stop()
    tasmota.remove_timer("lw_hist")
    if self.app != nil self.app.remove_handler(self.cb) end
  end

  # the LoRaWAN app, or nil (not installed / older than API 1); registers the event handler with it
  def lw()
    var a = global.contains("lorawan") ? global.lorawan : nil
    if a == nil || type(introspect.get(a, "api")) != "int" || a.api < self.MIN_API return nil end
    if a != self.app
      if self.app != nil self.app.remove_handler(self.cb) end
      self.app = a
      self.queue = []
      a.on_event(self.cb)
    end
    return a
  end

  def cfg()
    var c = {}
    for k:self.DEFAULTS.keys() c[k] = self.DEFAULTS[k] end
    for k:self.hist.keys() c[k] = self.hist[k] end
    return c
  end

  def save_cfg()
    var f = open(self.CFG, "w")
    f.write(json.dump(self.hist))
    f.close()
  end

  def schedule(ms)
    tasmota.remove_timer("lw_hist")
    tasmota.set_timer(ms, def () self.run() end, "lw_hist")
  end

  def run()
    self.schedule(self.cfg()["interval"] * 60000)
    var e = self.send_now()
    if e != nil log(f"LWH: {e}", 3) end
  end

  static def sml()
    if !global.contains("lp_uart_sml") return nil end
    return global.lp_uart_sml.lp_uart_sml
  end

  # -> nil when the payloads were handed to the LoRaWAN app, else the reason
  def send_now()
    if size(self.queue) > 0 return "busy" end
    var a = self.lw()
    if a == nil return "LoRaWAN app (lorawan.tapp) not installed or older than API 1" end
    var sml = self.sml()
    if sml == nil return "lp_uart_sml not loaded" end
    if !sml.hist_running() return "history not running" end
    var c = self.cfg()
    var r = sml.hist_read(nil)
    var L = compile((size(tasmota.wd) ? tasmota.wd : "/") + "lp_uart_sml_lora.be", "file")()
    var e = L.encode(r, {"period": c["period"], "max": c["max"]})
    self.runs += 1
    var utc = tasmota.rtc()["utc"]
    if e["err"] != nil
      self.last = {"utc": utc, "records": size(r["recs"]), "err": e["err"]}
      return e["err"]
    end
    if size(e["payloads"]) == 0
      self.last = {"utc": utc, "records": size(r["recs"]), "periods": 0, "uplinks": 0}
      return "no complete period"
    end
    # the read index moves to the first record of the first period not sent
    var P = c["period"]
    var next_seq = r["next"]
    for x:r["recs"]
      if x["ts"] != nil && ((x["ts"] - 1) / P) * P >= e["next"]
        next_seq = x["seq"]
        break
      end
    end
    self.queue = e["payloads"].copy()
    self.run_info = {"next_seq": next_seq, "periods": e["periods"], "t0": e["t0"], "records": size(r["recs"]),
                     "uplinks": size(e["payloads"]), "fcnt0": a.status().find("fcnt")}
    return self.next()
  end

  # hand the next payload to the LoRaWAN app (it keeps one frame per FPort, so one at a time;
  # the next follows the "sent" event). A refusal ends the run; the read index stays.
  def next()
    var a = self.lw()
    var e = a != nil ? a.send(self.FPORT, self.queue[0]) : "LoRaWAN app not installed"
    if e != nil
      if e == "not joined" e = "not joined (the LoRaWAN app joins now)" end
      self.fail(e)
    end
    return e
  end

  def fail(e)
    self.last = {"utc": tasmota.rtc()["utc"], "err": e, "unsent": size(self.queue)}
    self.queue = []
  end

  def on_event(ev, info)
    if info.find("fport") != self.FPORT || size(self.queue) == 0 return end
    if ev == "sent"
      self.queue.remove(0)
      if size(self.queue) > 0
        self.next()
      else
        var sml = self.sml()
        if sml != nil sml.hset(self.run_info["next_seq"], sml.H_READ) end
        self.last = self.run_info
        self.last["utc"] = tasmota.rtc()["utc"]
        log(f"LWH: sent {self.last['periods']} period(s) in {self.last['uplinks']} uplink(s), read index {self.last['next_seq']}", 2)
      end
    elif ev == "send failed"
      self.fail(info.find("reason"))
    end
  end

  def status()
    var a = self.lw()
    var s = {"cfg": self.cfg(), "app": a != nil, "joined": a != nil && a.status().find("joined") == true, "runs": self.runs,
             "queued": size(self.queue), "last": self.last}
    var sml = self.sml()
    if sml != nil && sml.hist_running() s["unread"] = sml.hist_unread()[1] end
    return s
  end
end

if global.contains("lw_hist") && global.lw_hist != nil global.lw_hist.stop() end
global.lw_hist = lp_uart_sml_lorawan()

tasmota.add_cmd("LwHist", def (cmd, idx, payload, payload_json)
  var h = global.lw_hist
  if type(payload_json) == 'instance'
    var o = {}
    for k:h.hist.keys() o[k] = h.hist[k] end
    for k:payload_json.keys()
      if h.DEFAULTS.contains(k) o[k] = int(payload_json[k]) end
    end
    if o.find("interval", 60) < 1 || o.find("max", 51) > 115 || (o.find("period", 3600) != 3600 && o.find("period", 3600) != 86400)
      tasmota.resp_cmnd('{"LwHist":"refused: interval >= 1 min, max <= 115 B, period 3600|86400"}')
      return
    end
    h.hist = o
    h.save_cfg()
    h.schedule(h.cfg()["interval"] * 60000)
  end
  tasmota.resp_cmnd(json.dump({"LwHist": h.status()}))
end)
tasmota.add_cmd("LwHistSend", def (cmd, idx, payload)
  var e = global.lw_hist.send_now()
  tasmota.resp_cmnd(json.dump({"LwHistSend": e == nil ? "queued" : e}))
end)

return global.lw_hist
