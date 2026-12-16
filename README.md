# ulp2berry

ulp2berry turns an ESP-IDF build of a ULP program (ULP-FSM, ULP-RISC-V or the LP core of the ESP32-C6/C5/P4)
into Berry code for [Tasmota](https://tasmota.github.io/docs/): the ULP binary as a base64 string, the addresses of
its global variables, and optionally a ready-to-upload Tasmota app (`.tapp`).

It is a Node.js variant of the parsing script from the Tasmota docs (https://tasmota.github.io/docs/ULP/).
It is a bit more flexible: it reads Berry templates from the project directory, fills in the binary and the symbol
addresses, and writes the rendered files back to the project's `build/berry` directory.

The Docker image bundles ESP-IDF (v5.5), Node.js and the script, so a ULP project can be built and rendered without a
local toolchain.

## Quick start with the Docker image

```sh
docker pull ghcr.io/ameeuw/ulp2berry:latest

# build the LP core program of an example and render its Berry files
cd examples/lp_uart_sml
docker run --rm -v "$PWD":/project -w /project -u "$(id -u)" -e HOME=/tmp \
  -e PROJECT_NAME=lp_uart_sml ghcr.io/ameeuw/ulp2berry \
  bash -c 'idf.py set-target esp32c6 && idf.py build && node /opt/ulp2berry.js /project -r -w'
```

- The rendered Berry files are in `build/berry/*.be`, the ULP binary in `build/esp-idf/main/`.
- `PROJECT_NAME` names the project. Without it the project is called `project` (the mount point) and the autoexec
  imports `project`.
- `idf.py set-target` regenerates the tracked `sdkconfig`. Build in a copy of the example if you want a clean tree.
- Tags: `latest` (the `main` branch), `vX.Y.Z` (releases), `sha-<commit>`.

For an interactive session use `run_docker.sh` (`-p <project dir>`, `-n <project name>`); inside the container the
script is available as the alias `ulp2berry`:

```sh
./run_docker.sh -p examples/lp_uart_echo
idf.py set-target esp32c6     # if necessary
idf.py build
ulp2berry -r -w
```

To build the image yourself: `docker build -t ulp2berry .` (ESP-IDF version: `--build-arg IDF_VERSION=v5.5`).

## Options

`node ulp2berry.js [options] <project directory>` (in the image: `ulp2berry [options]`, the directory is `/project`)

- `-r`: read the Berry template files (`*.be`) from the project directory
- `-w`: write the rendered Berry files to `build/berry` in the project directory
- `-v`: verbose output
- `-t`: pack the rendered files (run `-r -w` first) as a Tasmota app `build/berry/<project>-<target>-<arch>.tapp`:
  every `<project>*.be`, `ulp2berry.be` and the files listed in an optional `tapp.include`
  (paths relative to the project, one per line; they are rendered by `-r -w` too)

To get closest to the script from the Tasmota docs, use just `-v`:

```sh
ulp2berry -v
```

Without Docker: Node.js >= 14 and `npm ci`, then `node ulp2berry.js -r -w <project directory>` on a project that was
built with ESP-IDF.

## Layout

```
.
├── ulp2berry.js        the script
├── templates/          shared Berry templates (ulp2berry.be, the .tapp autoexec)
├── Dockerfile          ESP-IDF + Node.js + ulp2berry
├── run_docker.sh       interactive session in the image
├── examples/           ESP-IDF projects with Berry templates
└── legacy/fsm/         older MicroPython-based assembler flow for the ULP-FSM (separate tool)
```

## Examples

| Example | Coprocessor (targets) | What it does |
|---|---|---|
| [`lp_uart_sml`](examples/lp_uart_sml) | LP core (ESP32-C6, C5, P4) | Reads SML telegrams from a smart meter's IR head on the LP UART, keeps the values of configured OBIS codes and a history ring in LP RAM; Berry driver with web UI. Has host tests. |
| [`lp_uart_echo`](examples/lp_uart_echo) | LP core (ESP32-C6, C5, P4) | Echoes what it reads on the LP UART while the main core sleeps. |
| [`lp_uart_print`](examples/lp_uart_print) | LP core (ESP32-C6, C5, P4) | Prints from the LP core on the LP UART. |
| [`lp_vars`](examples/lp_vars) | LP core (ESP32-C6, C5, P4) | Shares variables between the LP core and Berry. |
| [`riscv_uart_print`](examples/riscv_uart_print) | ULP-RISC-V (ESP32-S2, S3) | Bit-bangs a UART TX line from the ULP. |
| [`fsm_adc`](examples/fsm_adc) | ULP-FSM (ESP32, ESP32-S3) | Polls an ADC channel in deep sleep and wakes the chip outside two thresholds. |

Most examples started from the ESP-IDF examples of the same name; each has its own README.

`legacy/fsm` is not an ulp2berry project: it assembles ULP-FSM code with
[micropython-esp32-ulp](https://github.com/micropython/micropython-esp32-ulp) and has its own Dockerfile and README.
It is kept for reference.

## Relation to Tasmota

The generated code uses Tasmota's Berry `ULP` module (`ULP.load`, `ULP.run`, `ULP.get_mem`, `ULP.set_mem`, ...), see
https://tasmota.github.io/docs/ULP/. The firmware has to be built with ULP support for the chip. The ULP binary is
self-contained; what has to match the firmware is described in the comment at the top of the `Dockerfile`.

## History

This repository was split out of [ameeuw/tasmota-extras](https://github.com/ameeuw/tasmota-extras) (its `ulp/`
directory) with the commit history preserved.
