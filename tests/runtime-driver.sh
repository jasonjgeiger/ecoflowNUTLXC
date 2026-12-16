#!/usr/bin/env bash
# Integration smoke test on a Debian systemd guest, as root. No USB required.
# Uses unique transient units and a simulated reader; never touches EcoFlow units.
set -euo pipefail
source "$(dirname "$0")/../tools/runtime-driver.sh"

if [[ ${1:-} == run ]]; then
  work=$2
  root=$work/vendor
  prefix=$work/upstream
  driver="${work##*/}-driver.service"
  server="${work##*/}-server.service"
  unit=/run/systemd/system/$driver
  dropin=$unit.d/50-ecoflow-runtime.conf
  lock=$work/helper.lock
  build_driver() { [[ ! -e $work/build-fails ]]; }
  main "$3"
  exit
fi

work=$(mktemp -d /opt/ecoflow-test-XXXXXXXX)
driver="${work##*/}-driver.service"
server="${work##*/}-server.service"
units=/run/systemd/system
cleanup() {
  systemctl stop "$server" "$driver" || :
  rm -rf -- "$units/$driver.d" "$units/$server.d" "$units/$server" "$units/$driver" "$work"
  systemctl daemon-reload
}
trap cleanup EXIT
mkdir -p "$work/vendor/bin" "$work/upstream/bin"
cat >"$work/vendor/bin/usbhid-ups" <<'STUB'
#!/usr/bin/python3
import os, signal, socket, sys, time
from pathlib import Path
if sys.argv[1:] == ["-V"]:
    print("Network UPS Tools 2.8.5 release - Generic HID driver 0.71")
    sys.exit(0)
work = Path(os.environ["TEST_WORK"])
vendor = "upstream" not in Path(__file__).parts
if vendor:
    assert os.environ["LD_LIBRARY_PATH"] == str(work / "vendor/lib")
    directory = Path.cwd()
    identity, runtime = "ECOFLOW HID 0.1", "3960"
else:
    assert sys.argv[1:] == ["-F", "-a", "nutdev1"] and "LD_LIBRARY_PATH" not in os.environ
    directory = Path(os.environ["NUT_STATEPATH"])
    identity, runtime = "EcoFlow HID 0.01", "237600"
    time.sleep(1)  # discovery takes time, as on mina
path = directory / "usbhid-ups-nutdev1"
path.unlink(missing_ok=True)
s = socket.socket(socket.AF_UNIX)
s.bind(str(path))
s.listen()
if vendor and os.fork():  # vendor unit is Type=forking; it is now ready
    sys.exit(0)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
try:
    (work / "reading").write_text(identity + "\n")
    while True:
        conn, _ = s.accept()
        with conn:
            while conn.recv(32):
                conn.sendall(f"{identity}\n{runtime}".encode())
finally:
    path.unlink(missing_ok=True)
STUB
cat > "$work/server.py" <<'STUB'
import os, socket
from pathlib import Path
driver = socket.socket(socket.AF_UNIX)
driver.connect("usbhid-ups-nutdev1")  # upsd resolves the socket relative to cwd
path = Path(os.environ["TEST_WORK"]) / "test-upsd.sock"
path.unlink(missing_ok=True)
server = socket.socket(socket.AF_UNIX)
server.bind(str(path))
server.listen()
while True:
    client, _ = server.accept()
    with client:
        driver.sendall(b"poll")
        client.sendall(driver.recv(128))
STUB
chmod +x "$work/vendor/bin/usbhid-ups"
cp "$work/vendor/bin/usbhid-ups" "$work/upstream/bin/usbhid-ups"
cat > "$work/vendor/bin/upsc" <<STUB
#!/bin/bash
set -eu
[[ \$LD_LIBRARY_PATH == '$work/vendor/lib' && \$* == nutdev1@127.0.0.1:3493 ]]
data=\$(python3 -c 'import socket, sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); print(s.recv(128).decode())' '$work/test-upsd.sock')
{ read -r identity; read -r runtime; } <<<"\$data"
if [[ \$identity == 'EcoFlow HID 0.01' && -e '$work/stale' ]]; then exit 1; fi
echo "driver.version.data: \$identity"
echo 'device.model: EF-UPS-DELTA 3 Plus'
echo 'ups.status: OL'
echo 'battery.charge: 99'
echo "battery.runtime: \$runtime"
STUB
chmod +x "$work/vendor/bin/upsc"
cat > "$units/$driver" <<UNIT
[Service]
Type=forking
WorkingDirectory=$work/vendor
Environment=TEST_WORK=$work LD_LIBRARY_PATH=$work/vendor/lib
ExecStart=$work/vendor/bin/usbhid-ups
UNIT
cat > "$units/$server" <<UNIT
[Unit]
Requires=$driver
After=$driver
[Service]
WorkingDirectory=$work/vendor
Environment=TEST_WORK=$work
ExecStart=/usr/bin/python3 $work/server.py
ExecStartPost=/usr/bin/timeout 3 /bin/sh -c 'until test -S $work/test-upsd.sock; do sleep 0.1; done'
UNIT
systemctl daemon-reload
systemctl start "$driver" "$server"
run() { bash "$0" run "$work" "$1"; }
reject() { if run "$1"; then echo "Unexpected success: $1" >&2; exit 1; fi; }

touch "$work/build-fails"
reject apply
[[ ! -e $units/$driver.d/50-ecoflow-runtime.conf ]]
systemctl is-active --quiet "$driver"
rm "$work/build-fails"
mv "$work/vendor/usbhid-ups-nutdev1" "$work/vendor/moved.sock"
reject apply                       # fresh cached connection, but cannot confirm socket
mv "$work/vendor/moved.sock" "$work/vendor/usbhid-ups-nutdev1"
run apply
touch "$work/build-fails"
run apply                          # healthy, no repeat build or conversion
run rollback
run rollback                       # no repeat disruption
run retry                          # reuse without building; build would still fail
run rollback
mv "$work/upstream/bin/usbhid-ups" "$work/upstream/bin/saved"
reject retry                       # missing prior build must not stop services
systemctl is-active --quiet "$driver"
mv "$work/upstream/bin/saved" "$work/upstream/bin/usbhid-ups"
rm "$work/build-fails"
touch "$work/stale"
reject apply                       # starts, but no fresh data; restore vendor
grep -Fxq 'ECOFLOW HID 0.1' "$work/reading"
[[ ! -e $units/$driver.d/50-ecoflow-runtime.conf ]]
rm "$work/stale"
systemctl stop "$server" "$driver"
state=$work/vendor/var/state/ups
mkdir -p "$state" "$units/$server.d"
for service in "$driver" "$server"; do
  printf '[Service]\nWorkingDirectory=%s\n' "$state" > "$units/$service.d/10-cwd.conf"
done
systemctl daemon-reload
systemctl start "$driver" "$server"
run retry                          # non-root socket location follows the live server too
grep -Fxq "Environment=NUT_STATEPATH=$state" "$units/$driver.d/50-ecoflow-runtime.conf"
run rollback
root=$work/vendor prefix=$work/upstream override "$state" legacy > "$units/$driver.d/50-ecoflow-runtime.conf"
run rollback                       # accept a previous-version managed override
echo custom > "$units/$driver.d/50-ecoflow-runtime.conf"
reject rollback                    # leave unrelated edits intact
grep -Fxq custom "$units/$driver.d/50-ecoflow-runtime.conf"
echo 'Runtime driver integration checks passed.'
