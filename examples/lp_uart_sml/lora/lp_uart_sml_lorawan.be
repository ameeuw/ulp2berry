# LP UART SML history as LoRaWAN uplinks
#
# Loads lorawan_node.be (from tasmota.wd or /), joins if there is no session,
# then every `interval` minutes encodes the unread history records with
# lp_uart_sml_lora.be (format 1, hourly or daily periods, only complete ones)
# and sends them as unconfirmed uplinks on FPort 10, spaced by the 10 % duty
# cycle. After the last payload the ring's read index moves past the records
# of the sent periods; the rest stays for the next run.
# Load after the demo: Br load("/lp_uart_sml.autoexec.be") then
#                      Br load("/lp_uart_sml_lorawan.be")
# The battery flow (lp_uart_sml_battery.be) loads it with global.lw_auto =
# false: then nothing is scheduled and it joins and sends by itself.
#
# Commands:
#   LwHist                                       status
#   LwHist {"interval":60,"period":3600,"max":51}  settings (saved in /lorawan_state.json)
#   LwHistSend                                   send now (the schedule stays)

import strict
import global
import json

class lp_uart_sml_lorawan
  static FPORT = 10
  static DEFAULTS = {"interval": 60, "period": 3600, "max": 51}
  var node
  var queue                                  # payloads still to send in this run
  var run_info                               # {"next_seq", "periods", "t0", "records"}
  var last                                   # summary of the last run
  var runs
  var auto                                   # join and send on the schedule (default)
  var dir                                    # where the .be files are (tapp or "/")

  def init(node, auto)
    self.dir = size(tasmota.wd) ? tasmota.wd : "/"
    self.node = node
    self.queue = []
    self.runs = 0
    self.auto = false
    if auto self.set_auto(true) end
  end

  # true: join if needed and send every `interval` minutes; false: the caller does both
  def set_auto(on)
    self.auto = on ? true : false
    tasmota.remove_timer("lw_hist")
    if !self.auto
      self.node.on_join = nil
      return
    end
    self.node.on_join = def () self.schedule(20000) end
    if self.node.err != nil return end
    if !self.node.joined()
      self.node.join()
    else
      self.schedule(30000)
    end
  end

  def busy() return size(self.queue) > 0 end

  def stop()
    tasmota.remove_timer("lw_hist")
    tasmota.remove_timer("lw_hist_q")
    self.node.on_join = nil
  end

  def cfg()
    var c = {}
    for k:self.DEFAULTS.keys() c[k] = self.DEFAULTS[k] end
    var o = self.node.st.find("hist", {})
    for k:o.keys() c[k] = o[k] end
    return c
  end

  def schedule(ms)
    tasmota.remove_timer("lw_hist")
    tasmota.set_timer(ms, def () self.run() end, "lw_hist")
  end

  def run()
    if !self.auto return end
    self.schedule(self.cfg()["interval"] * 60000)
    var e = self.send_now()
    if e != nil log(f"LWH: {e}", 3) end
  end

  static def sml()
    if !global.contains("lp_uart_sml") return nil end
    return global.lp_uart_sml.lp_uart_sml
  end

  # -> nil when payloads were queued, else the reason
  def send_now()
    if size(self.queue) > 0 return "busy" end
    if !self.node.joined()
      self.node.join()
      return "not joined"
    end
    var sml = self.sml()
    if sml == nil return "lp_uart_sml not loaded" end
    if !sml.hist_running() return "history not running" end
    var c = self.cfg()
    var r = sml.hist_read(nil)
    var L = compile(self.dir + "lp_uart_sml_lora.be", "file")()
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
                     "uplinks": size(e["payloads"]), "fcnt0": self.node.fcnt_next()}
    self.drain()
    return nil
  end

  def drain()
    if size(self.queue) == 0 return end
    var w = self.node.tx_wait()
    if w == 0
      var err = self.node.uplink(self.FPORT, self.queue[0])
      if err == nil
        self.queue.remove(0)
      elif err != "duty cycle"
        self.last = {"utc": tasmota.rtc()["utc"], "err": err, "unsent": size(self.queue)}
        self.queue = []
        return
      end
    end
    if size(self.queue) == 0
      var sml = self.sml()
      if sml != nil sml.hset(self.run_info["next_seq"], sml.H_READ) end
      self.last = self.run_info
      self.last["utc"] = tasmota.rtc()["utc"]
      log(f"LWH: sent {self.last['periods']} period(s) in {self.last['uplinks']} uplink(s), read index {self.last['next_seq']}", 2)
      return
    end
    w = self.node.tx_wait()
    tasmota.set_timer((w > 2000 ? w : 2000) + 200, def () self.drain() end, "lw_hist_q")
  end

  def status()
    var s = {"cfg": self.cfg(), "joined": self.node.joined(), "runs": self.runs, "queued": size(self.queue), "last": self.last, "auto": self.auto}
    var sml = self.sml()
    if sml != nil && sml.hist_running() s["unread"] = sml.hist_unread()[1] end
    return s
  end
end

if global.contains("lw_hist") && global.lw_hist != nil global.lw_hist.stop() end
if global.contains("lorawan") && global.lorawan != nil global.lorawan.stop() end
var lw_node = compile((size(tasmota.wd) ? tasmota.wd : "/") + "lorawan_node.be", "file")()
global.lw_hist = lp_uart_sml_lorawan(lw_node, !global.contains("lw_auto") || global.lw_auto)

tasmota.add_cmd("LwHist", def (cmd, idx, payload, payload_json)
  var h = global.lw_hist
  if type(payload_json) == 'instance'
    var o = h.node.st.find("hist", {})
    for k:payload_json.keys()
      if h.DEFAULTS.contains(k) o[k] = int(payload_json[k]) end
    end
    if o.find("interval", 60) < 1 || o.find("max", 51) > 115 || (o.find("period", 3600) != 3600 && o.find("period", 3600) != 86400)
      tasmota.resp_cmnd('{"LwHist":"refused: interval >= 1 min, max <= 115 B, period 3600|86400"}')
      return
    end
    h.node.st["hist"] = o
    h.node.save()
    if h.auto h.schedule(h.cfg()["interval"] * 60000) end
  end
  tasmota.resp_cmnd(json.dump({"LwHist": h.status()}))
end)
tasmota.add_cmd("LwHistSend", def (cmd, idx, payload)
  var e = global.lw_hist.send_now()
  tasmota.resp_cmnd(json.dump({"LwHistSend": e == nil ? "queued" : e}))
end)

return global.lw_hist
