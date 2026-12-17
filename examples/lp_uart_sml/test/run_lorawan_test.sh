#!/bin/sh
# Host test of lora/lp_uart_sml_lorawan.be against a mocked LoRaWAN app (lorawan.tapp of ameeuw/tasmota-extras).
# Needs a native Berry interpreter: BERRY=/path/to/berry (Tasmota's lib/libesp32/berry, `make`).
set -e
D=$(cd "$(dirname "$0")" && pwd)
BERRY=${BERRY:-berry}
W=${TMPDIR:-/tmp}/lp_uart_sml_lorawan_test; rm -rf "$W"; mkdir -p "$W"
sed "s#\"/lp_uart_sml_lorawan.json\"#\"$W/lp_uart_sml_lorawan.json\"#" "$D/../lora/lp_uart_sml_lorawan.be" > "$W/lp_uart_sml_lorawan.be"
{ echo "import global"; echo "global._SRC='$W'"; echo "global._OUT='$W'"; echo "global._STUB='$D/berry/lorawan_stub'"
  echo "var _f=open(\"$D/berry/test_lorawan_api.be\") var _s=_f.read() _f.close() compile(_s)()"; } > "$W/run.be"
echo "== test_lorawan_api.be"
out=$(cd "$W" && "$BERRY" "$W/run.be" 2>&1) || true
echo "$out" | grep -v '^ok: '
echo "$out" | grep -q '^all passed$'
