#!/usr/bin/env bash
# Run inside an existing EcoFlow NUT container: bash runtime-driver.sh apply|retry|rollback
set -euo pipefail

root=/opt/ecoflow-nut/x86_64-pc-linux-gnu-nut-server
version=2.8.5
prefix="/opt/ecoflow-nut/upstream-$version"
driver=nut-ecoflow-driver.service
server=nut-ecoflow-server.service
unit=/etc/systemd/system/$driver
dropin="$unit.d/50-ecoflow-runtime.conf"
lock=/run/ecoflow-runtime-driver.lock
vendor_id='ECOFLOW HID 0.1'
upstream_id='EcoFlow HID 0.01'

override() {
  local dir=$1
  cat <<EOF
[Service]
Type=simple
UnsetEnvironment=LD_LIBRARY_PATH
Environment=NUT_STATEPATH=$dir
ExecStart=
ExecStart=$prefix/bin/usbhid-ups -F -a nutdev1
ExecStop=
EOF
  # With Type=simple, After=driver otherwise means "process spawned", not
  # "ready to accept upsd connections". Keep this ordering on subsequent boots.
  if [[ ${2:-} != legacy ]]; then
    printf "ExecStartPost=/usr/bin/timeout 25 /bin/sh -c 'until test -S %s/usbhid-ups-nutdev1; do sleep 0.2; done'\n" "$dir"
  fi
}

socket_dir() {
  local pid dir
  pid=$(systemctl show -p MainPID --value "$server") && [[ $pid =~ ^[1-9][0-9]*$ ]] &&
    dir=$(readlink -e "/proc/$pid/cwd") && [[ $dir =~ ^/[a-zA-Z0-9_./-]+$ && -S "$dir/usbhid-ups-nutdev1" ]] || {
    echo "Cannot locate the working upsd socket via $server (PID ${pid:-unknown}, cwd ${dir:-unknown}); services untouched." >&2
    return 1
  }
  printf '%s\n' "$dir"
}

managed_override() {
  local dir
  [[ -f "$dropin" && ! -L "$dropin" ]] || return 1
  # Prior helper revisions used a fixed path and no readiness check.
  cmp -s "$dropin" <(override "$root/var/state/ups" legacy) && return 0
  dir=$(sed -n 's/^Environment=NUT_STATEPATH=//p' "$dropin")
  [[ $dir =~ ^/[a-zA-Z0-9_./-]+$ ]] && cmp -s "$dropin" <(override "$dir")
}

snapshot() {
  LD_LIBRARY_PATH="$root/lib" timeout 4 "$root/bin/upsc" nutdev1@127.0.0.1:3493
}

check_reading() {
  local data
  data=$(snapshot) || return 1
  grep -Fxq "driver.version.data: $1" <<<"$data" &&
    grep -Fxq 'device.model: EF-UPS-DELTA 3 Plus' <<<"$data" &&
    grep -Eq '^ups\.status: ([^ ]+ )*(OL|OB)( |$)' <<<"$data" &&
    grep -Eq '^battery\.charge: [0-9]+([.][0-9]+)?$' <<<"$data" &&
    grep -E '^battery\.runtime: [0-9]+$' <<<"$data"
}

start_and_check() {
  local i
  systemctl daemon-reload && systemctl start "$driver" "$server" || return 1
  for ((i=0; i<20; i++)); do
    if check_reading "$1" 2>/dev/null; then return 0; fi
    sleep 1
  done
  echo "No validated reading for '$1'; last upsc response (selected fields):" >&2
  snapshot | grep -E '^(driver\.version(\.data)?|device\.model|ups\.status|battery\.(charge|runtime)):' >&2 || :
  return 1
}

build_driver() (
  local work
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  cd "$work"
  apt-get update
  apt-get install -y --no-install-recommends build-essential pkg-config libusb-1.0-0-dev ca-certificates curl
  curl -fLSs --retry 3 -o source.tgz "https://github.com/networkupstools/nut/releases/download/v$version/nut-$version.tar.gz"
  echo '18bf32e59eb764b13da3c4fa70384926d7fa584cb31d2fe7f137a570633eeec1  source.tgz' | sha256sum -c -
  tar -xzf source.tgz
  cd "nut-$version"
  # Backport just the per-poll leak fix from NUT b1c991f277c1c93e363705295bcc6869b228918c.
  # No change to the HID mappings or to the minutes-to-seconds calculation.
  patch --batch --fuzz=0 drivers/ecoflow-hid.c <<'PATCH'
--- drivers/ecoflow-hid.c
+++ drivers/ecoflow-hid.c
@@ -70,1 +70,1 @@
-	char *converted_value;
+	static char converted_value[HU_INFOSIZE];
@@ -78,3 +78,2 @@
-		/* Allocate memory for string representation */
-		converted_value = (char*)xmalloc(HU_INFOSIZE);
-		snprintf(converted_value, HU_INFOSIZE, "%.0f", converted_runtime);
+		/* Format into the static buffer (no per-poll allocation) */
+		snprintf(converted_value, sizeof(converted_value), "%.0f", converted_runtime);
PATCH
  ./configure --prefix="$prefix" --sysconfdir="$root/etc" \
    --with-statepath="$root/var/state/ups" --with-user=root --with-group=root \
    --with-drivers=usbhid-ups --with-usb=libusb-1.0 --disable-shared-private-libs
  make -C drivers usbhid-ups
  drivers/usbhid-ups -V
  install -d -m 0755 "$prefix/bin"
  install -m 0755 drivers/usbhid-ups "$prefix/bin/usbhid-ups.new"
  mv -f "$prefix/bin/usbhid-ups.new" "$prefix/bin/usbhid-ups"
)

rollback() {
  # Stop under the currently loaded unit, so its matching ExecStop is used.
  systemctl stop "$server" "$driver" || return 1
  rm -f -- "$dropin" || return 1
  start_and_check "$vendor_id" || {
    echo "Vendor configuration restored, but no fresh vendor reading; check journalctl -u $driver -u $server." >&2
    return 1
  }
  echo "Vendor USB driver restored (raw runtime is in minutes again)."
}

main() {
  local dir banner
  case "${1:-}" in apply|retry|rollback) ;; *) echo "Usage: bash runtime-driver.sh apply|retry|rollback" >&2; return 2 ;; esac
  if [[ $EUID != 0 || ! -x "$root/bin/upsc" || ! -f "$unit" ]]; then
    echo "Run as root inside the installed EcoFlow NUT container, not on the Proxmox host." >&2
    return 1
  fi
  exec 9>"$lock"
  flock -n 9 || { echo "Another driver change is in progress." >&2; return 1; }
  if [[ -e "$dropin" || -L "$dropin" ]]; then
    if ! managed_override; then
      echo "Unexpected contents in $dropin; leaving it untouched." >&2
      return 1
    fi
    if [[ $1 == rollback ]]; then rollback; return; fi
    if check_reading "$upstream_id"; then echo "Corrected driver already active."; return; fi
    echo "Override exists without a healthy reading; use rollback before retrying." >&2
    return 1
  fi
  if [[ $1 == rollback ]]; then echo "No runtime override installed."; return; fi
  check_reading "$vendor_id" || { echo "Expected a working vendor driver and DELTA 3 Plus on nutdev1; nothing changed." >&2; return 1; }
  dir=$(socket_dir)
  echo "Using live upsd socket: $dir/usbhid-ups-nutdev1"
  if [[ $1 == retry ]]; then
    if ! banner=$("$prefix/bin/usbhid-ups" -V 2>&1) || [[ $banner != *"Network UPS Tools $version release - Generic HID driver "* ]]; then
      echo "No working locally built $version driver in $prefix/bin; use apply to build it. Services untouched." >&2
      return 1
    fi
  else
    build_driver
  fi
  install -d -m 0755 "${dropin%/*}"
  # Recover even on Ctrl-C/SSH disconnect during the switch. Build failures
  # above this point never stop the monitoring services.
  trap 'echo "Switch incomplete; restoring the vendor driver." >&2; rollback' EXIT
  trap 'exit 1' HUP INT TERM
  systemctl stop "$server" "$driver"
  override "$dir" > "$dropin.new"
  mv -T -- "$dropin.new" "$dropin"
  start_and_check "$upstream_id" || return 1
  trap - EXIT HUP INT TERM
  echo "Corrected USB driver active. battery.runtime is now in seconds."
}

if [[ ${BASH_SOURCE[0]:-} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main "$@"; fi
