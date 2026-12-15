# Tasmota LoRaWAN bridge decoder (LwDecode.be) for the LP UART SML history,
# payload format version 1 on FPort 10 (encoder: lp_uart_sml_lora.be, same
# output as lora/ttn_decoder.js). On the bridge:
#   LoRaWanDecoder<n> LwDecoLpSml.be   and   load("LwDecode.be") in autoexec.be
#
# Output: {"Version":1,"Period":3600,"T0":"<UTC>","Partial":false,"Columns":[{"obis","kind","scaler"}],
#          "Periods":[{"Start":"<UTC>","<obis>":{"d":..,"v":..} | {"mean":..,"min":..,"max":..} | null}]}
# Counter: d = consumption in the period, v = meter value at its end (only when the
# uplink carries absolute values). Units: the meter's (Wh, W, ...).

import strict
import global
import string

global.LpSmlNodes = {}

class LwDecoLpSml
  static IDS = ["1.8.0", "2.8.0", "16.7.0", "1.8.1", "1.8.2", "2.8.1", "2.8.2", "15.7.0",
                "36.7.0", "56.7.0", "76.7.0", "32.7.0", "52.7.0", "72.7.0", "31.7.0", "51.7.0",
                "71.7.0", "14.7.0", "3.8.0", "4.8.0"]

  static def scale(n, sc)
    if n == nil return nil end
    if sc >= 0
      for i:1..sc n *= 10 end
      return n
    end
    var d = 1
    for i:1..-sc d *= 10 end
    return real(n) / d
  end

  static def utc(t) return tasmota.time_str(t) + "Z" end

  static def decodeUplink(Name, Node, RSSI, FPort, Bytes)
    var data = {"Device": "LP UART SML history"}
    if FPort != 10 return data end
    var b = Bytes
    var pos = [0]
    def u8()
      if pos[0] >= size(b) raise "value_error", "payload too short" end
      pos[0] += 1
      return b[pos[0] - 1]
    end
    def uv()
      var v = 0
      var m = 1
      var x = 0x80
      while x & 0x80
        x = u8()
        v += (x & 0x7f) * m
        m *= 128
      end
      return v
    end
    def unzig(z) return z % 2 ? -(z + 1) / 2 : z / 2 end
    def nv() var z = uv() return z == 0 ? nil : unzig(z - 1) end

    var ver = u8()
    if ver != 1 data["Error"] = f"unknown format version {ver}" return data end
    var fl = u8()
    var period = (fl & 3) == 2 ? 86400 : ((fl & 3) == 1 ? 3600 : 0)
    if period == 0 data["Error"] = f"unknown period code {fl & 3}" return data end
    var t0 = (u8() << 24) | (u8() << 16) | (u8() << 8) | u8()
    var nc = u8()
    var cols = []
    for k:0..nc-1
      var id = u8()
      var obis
      if id == 0
        obis = f"{u8()}.{u8()}.{u8()}"
      else
        obis = id <= size(LwDecoLpSml.IDS) ? LwDecoLpSml.IDS[id - 1] : f"id{id}"
      end
      var d = u8()
      cols.push({"obis": obis, "kind": (d & 0x80) ? "profile" : "counter", "scaler": (d & 0x0f) - 8})
    end
    var abs = {}
    if fl & 4
      for c:cols
        if c["kind"] == "counter" var a = uv() abs[c["obis"]] = a == 0 ? nil : a - 1 end
      end
    end
    var periods = []
    var start = t0
    while pos[0] < size(b)
      var p = {"Start": LwDecoLpSml.utc(start)}
      for c:cols
        var o = c["obis"]
        if c["kind"] == "counter"
          var dv = nv()
          var e = {"d": LwDecoLpSml.scale(dv, c["scaler"])}
          if fl & 4
            if size(periods) > 0 abs[o] = (abs[o] == nil || dv == nil) ? nil : abs[o] + dv end
            e["v"] = LwDecoLpSml.scale(abs[o], c["scaler"])
          end
          p[o] = e
        else
          var mean = nv()
          if mean == nil
            p[o] = nil
          else
            var lo = uv()
            var hi = uv()
            p[o] = {"mean": LwDecoLpSml.scale(mean, c["scaler"]), "min": LwDecoLpSml.scale(mean - lo, c["scaler"]),
                    "max": LwDecoLpSml.scale(mean + hi, c["scaler"])}
          end
        end
      end
      periods.push(p)
      start += period
    end
    data["Version"] = ver
    data["Period"] = period
    data["T0"] = LwDecoLpSml.utc(t0)
    data["Partial"] = (fl & 8) != 0
    data["Columns"] = cols
    data["Periods"] = periods
    global.LpSmlNodes[Node] = [Name, size(periods), start, tasmota.rtc()["local"]]
    return data
  end

  static def HAssSensors() return {} end
  static def deviceInfo() return {"manufacturer": "tasmota-extras", "model": "lp_uart_sml history"} end

  static def add_web_sensor()
    var msg = ""
    for n:global.LpSmlNodes
      msg += f"{{s}}{n[0]} SML history{{m}}{n[1]} period(s) to {LwDecoLpSml.utc(n[2])}{{e}}"
    end
    return msg
  end
end

global.LwDeco = LwDecoLpSml
