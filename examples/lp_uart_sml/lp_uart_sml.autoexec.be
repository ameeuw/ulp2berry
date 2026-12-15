print("target: {{buildTarget}}")
print("ULP architecture: {{ulpArch}}")
var app
var wd = tasmota.wd
import sys
if size(wd) sys.path().push(wd) end
print("{{projectName}}/autoexec.be")
print(wd)
import ulp2berry
import {{projectName}}
import {{projectName}}_config
# battery flow (lp_uart_sml_battery.be, leave the file out to not use it): send the
# history over LoRaWAN and deep sleep. Any error here leaves the board awake.
try
  import {{projectName}}_battery
except .. as e, m
  print("BAT: battery flow not started: " + str(e) + " " + str(m))
end
if size(wd) sys.path().pop() end