# Host test of lora/lp_uart_sml_lorawan.be against a mocked LoRaWAN app (global.lorawan, API 1, as
# lorawan.tapp of ameeuw/tasmota-extras): lookup at use time, api check, one frame at a time on FPort 10,
# read index moved only after the last "sent", refusals ("not joined", "off"), settings in their own file.
# The encoder is a stub (test/berry/lorawan_stub); the real one is tested by test_lora.be.
import global
import json
import string
global._fails = 0
def check(c, m) if !c print("FAIL: " + m) global._fails = global._fails + 1 else print("ok: " + m) end end
global.log = def (s, l) end
class tasmota_cls
  var wd, timers, cmds, resp
  def init() self.timers = {} self.cmds = {} end
  def set_timer(ms, f, id) self.timers[id] = [ms, f] end
  def remove_timer(id) if self.timers.contains(id) self.timers.remove(id) end end
  def rtc() return {"utc": 1765660000} end
  def add_cmd(n, f) self.cmds[n] = f end
  def resp_cmnd(r) self.resp = r end
  def cmd(n, p) var pj = nil try pj = json.load(p) except .. end self.cmds[n](n, 0, p, pj) return json.load(self.resp) end
end
global.tasmota = tasmota_cls()
var T = global.tasmota
T.wd = global._STUB + "/"
# mocked LoRaWAN app: send() queues (one per port) unless refused; pump() "sends" the queue and fires events
class lw_mock
  var api, refuse, queue, sent, cbs, joined_asked
  def init() self.api = 1 self.queue = {} self.sent = [] self.cbs = [] self.joined_asked = 0 end
  def ready() return self.refuse == nil end
  def status() return {"joined": self.refuse != "not joined", "fcnt": size(self.sent)} end
  def send(p, b, o)
    if self.refuse != nil if self.refuse == "not joined" self.joined_asked += 1 end return self.refuse end
    self.queue[p] = b
    return nil
  end
  def on_event(cb) self.cbs.push(cb) end
  def remove_handler(cb) var i = self.cbs.find(cb) if i != nil self.cbs.remove(i) end end
  def pump()
    var ps = [] for p : self.queue.keys() ps.push(p) end
    for p : ps
      var b = self.queue[p] self.queue.remove(p) self.sent.push([p, b])
      for cb : self.cbs.copy() cb("sent", {"fport": p, "fcnt": size(self.sent) - 1, "size": size(b)}) end
    end
  end
end
# mocked lp_uart_sml driver: a ring with read index
class sml_mock
  static H_READ = 7
  var read_idx
  def hist_running() return true end
  def hist_read(n) return {"recs": [{"seq": 1, "ts": 1765650000}, {"seq": 2, "ts": 1765653600}, {"seq": 3, "ts": 1765657200}], "next": 4} end
  def hset(v, a) if a == self.H_READ self.read_idx = v end end
  def hist_unread() return [0, 3] end
end
global.lp_uart_sml = module("lp_uart_sml")
global.lp_uart_sml.lp_uart_sml = sml_mock()
var S = global.lp_uart_sml.lp_uart_sml
global._enc = {"payloads": [bytes("0101"), bytes("0202"), bytes("0303")], "periods": 2, "t0": 1765648800, "next": 1765656000, "err": nil}

var H = compile(global._SRC + "/lp_uart_sml_lorawan.be", "file")()
check(H != nil && global.lw_hist == H && T.timers.contains("lw_hist"), "loads without the LoRaWAN app (nothing looked up at load time), first run scheduled")
check(H.send_now() == "LoRaWAN app (lorawan.tapp) not installed or older than API 1", "no LoRaWAN app: reason")
class old_node var st def init() self.st = {} end def joined() return true end end
global.lorawan = old_node()
check(H.send_now() == "LoRaWAN app (lorawan.tapp) not installed or older than API 1", "the old node (no api): refused as too old")
var A = lw_mock()
global.lorawan = A                         # the LoRaWAN app loads after this file
A.refuse = "not joined"
var e = H.send_now()
check(string.find(e, "not joined") == 0 && A.joined_asked == 1 && size(H.queue) == 0 && S.read_idx == nil, "not joined: reason, the app is asked (its send), nothing queued, read index kept")
A.refuse = "off"
check(H.send_now() == "off" && H.last["err"] == "off", "app off: \"off\"")
A.refuse = nil
check(H.send_now() == nil && size(A.queue) == 1 && A.queue[10] == bytes("0101") && size(H.queue) == 3, "ready: first payload handed over on FPort 10, the other two wait here")
check(H.send_now() == "busy", "a second run while one is running: busy")
A.pump()
check(size(A.sent) == 1 && A.queue[10] == bytes("0202") && S.read_idx == nil, "after \"sent\": the next payload, read index not yet moved")
A.pump() A.pump()
check(size(A.sent) == 3 && A.sent[2][1] == bytes("0303") && S.read_idx == 3 && H.last["uplinks"] == 3 && H.last["periods"] == 2, "all three sent in order: read index moved to the first record of the period not sent (3)")
check(global._enc_opts["period"] == 3600 && global._enc_opts["max"] == 51, "encoder options: defaults")
# a send failure in the middle keeps the read index
S.read_idx = nil
H.send_now() A.pump()
for cb : A.cbs.copy() cb("send failed", {"fport": 10, "reason": "radio outside limits"}) end
check(size(H.queue) == 0 && H.last["err"] == "radio outside limits" && S.read_idx == nil, "\"send failed\": run ends, read index kept")
# events of other ports are ignored
H.send_now()
for cb : A.cbs.copy() cb("sent", {"fport": 20, "fcnt": 9}) end
check(size(H.queue) == 3, "a \"sent\" event of FPort 20 does not advance this run")
A.pump() A.pump() A.pump()
# settings in their own file, not in the LoRaWAN app's state file
var r = T.cmd("LwHist", '{"interval":15,"max":115}')
check(r["LwHist"]["cfg"]["interval"] == 15 && r["LwHist"]["cfg"]["max"] == 115 && r["LwHist"]["app"] && r["LwHist"]["joined"], "LwHist settings")
var f = open(global._OUT + "/lp_uart_sml_lorawan.json") var sj = json.load(f.read()) f.close()
check(sj["interval"] == 15 && sj["max"] == 115, "saved in /lp_uart_sml_lorawan.json")
check(string.find(T.cmd("LwHist", '{"max":200}')["LwHist"], "refused") == 0, "LwHist max 200 refused")
# the LoRaWAN app loaded again: the handler follows the new instance
var A2 = lw_mock()
global.lorawan = A2
check(H.send_now() == nil && size(A2.cbs) == 1 && size(A.cbs) == 0, "a reloaded LoRaWAN app: handler moved to the new instance")
A2.pump() A2.pump() A2.pump()
check(size(A2.sent) == 3 && A2.sent[0][0] == 10, "FPort 10 on the new instance")
print(format("%i failed", global._fails))
if global._fails == 0 print("all passed") end
