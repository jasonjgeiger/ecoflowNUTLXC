#!/usr/bin/env bash

# Source: https://www.reddit.com/r/Ecoflow_community/comments/1vygqjh/running_an_ecoflow_as_a_real_ups_for_proxmox_with/
# Web UI: https://github.com/ffind-dev/pve-ups | https://community-scripts.org/scripts/pve-ups
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE

source /dev/stdin <<<"$FUNCTIONS_FILE_PATH"
color
verb_ip6
catch_errors
setting_up_container
network_check
update_os

NUT_ROOT="/opt/ecoflow-nut/x86_64-pc-linux-gnu-nut-server"
ECOFLOW_ZIP_URL="https://ecoflow-ups-us.oss-us-west-1.aliyuncs.com/PowerManager/2025/08/05/PowerManagerNUT-x86_64-1.0.3-SynologyDS923%2B.zip"
ECOFLOW_SPK="PowerManagerNUT-x86_64-1.0.3-SynologyDS923+.spk"
NUT_UPS_NAME="nutdev1"
NUT_USER="pveups"
NUT_PORT="3493"
NUT_APP_PORT="3496"

if [[ "$(uname -m)" != "x86_64" ]]; then
  msg_error "EcoFlow's NUT build is x86_64 only"
  exit 1
fi

msg_info "Installing Dependencies"
$STD apt install -y \
  libusb-1.0-0 \
  unzip \
  usbutils \
  xz-utils
msg_ok "Installed Dependencies"

msg_info "Installing EcoFlow NUT"
workdir="$(mktemp -d)"
$STD curl -fsSL -o "$workdir/ecoflow-power-manager.zip" "$ECOFLOW_ZIP_URL"
$STD unzip -q -j "$workdir/ecoflow-power-manager.zip" "$ECOFLOW_SPK" -d "$workdir"
mkdir -p "$workdir/spk" "$workdir/package"
$STD tar -xf "$workdir/$ECOFLOW_SPK" -C "$workdir/spk"
$STD tar -xf "$workdir/spk/package.tgz" -C "$workdir/package"
nut_src="$workdir/package/usr/local/bin/nas/x86_64-pc-linux-gnu-nut-server"
if [[ ! -x "$nut_src/sbin/upsdrvctl" || ! -x "$nut_src/bin/usbhid-ups" ]]; then
  msg_error "EcoFlow package did not contain the NUT server tree"
  exit 1
fi
mkdir -p "$NUT_ROOT"
cp -a "$nut_src"/. "$NUT_ROOT"/
mkdir -p "$NUT_ROOT/var/state/ups"
chown -R root:root /opt/ecoflow-nut
rm -rf "$workdir"
msg_ok "Installed EcoFlow NUT"

if [[ -z "${var_nut_password:-}" ]]; then
  var_nut_password="$(random_password 24)"
fi

msg_info "Configuring EcoFlow NUT"
# Debian nut, nut-server, and nut-client are intentionally absent. Their
# enumerator grabs this USB device with a driver that has no ECOFLOW HID subdriver.
cat >"$NUT_ROOT/etc/ups.conf" <<EOF
driverpath = ${NUT_ROOT}/bin
maxretry = 3

[${NUT_UPS_NAME}]
driver = usbhid-ups
pollfreq = 1
port = auto
vendorid = 3746
productid = ffff
usb_hid_ep_in = 1
usb_hid_ep_out = 1
ignorelb
override.battery.runtime.low = -1
EOF

cat >"$NUT_ROOT/etc/nut.conf" <<EOF
MODE=standalone
EOF

cat >"$NUT_ROOT/etc/upsd.conf" <<EOF
LISTEN 0.0.0.0 ${NUT_PORT}
LISTEN 0.0.0.0 ${NUT_APP_PORT}
EOF

cat >"$NUT_ROOT/etc/upsd.users" <<EOF
[${NUT_USER}]
    password = ${var_nut_password}
    upsmon secondary
EOF

# upsmon is not enabled. PVE-UPS is the shutdown brain; a local upsmon shutdown
# would power this container off and take the appliance with it.
cat >"$NUT_ROOT/etc/upsmon.conf" <<EOF
RUN_AS_USER root
MINSUPPLIES 1
EOF

chmod 600 "$NUT_ROOT/etc/upsd.users" "$NUT_ROOT/etc/upsmon.conf"
chmod 640 "$NUT_ROOT/etc/ups.conf" "$NUT_ROOT/etc/nut.conf" "$NUT_ROOT/etc/upsd.conf"
msg_ok "Configured EcoFlow NUT"

msg_info "Creating NUT Services"
cat >/etc/systemd/system/nut-ecoflow-driver.service <<EOF
[Unit]
Description=NUT EcoFlow UPS driver (usbhid-ups, subdriver ECOFLOW HID)
After=local-fs.target

[Service]
Type=forking
WorkingDirectory=${NUT_ROOT}
Environment=NUT_CONFPATH=${NUT_ROOT}/etc
Environment=LD_LIBRARY_PATH=${NUT_ROOT}/lib

ExecStartPre=/bin/sh -c 'for i in \$(seq 1 30); do lsusb -d 3746:ffff >/dev/null 2>&1 && exit 0; sleep 1; done; echo "EcoFlow USB not detected"; exit 1'
ExecStartPre=/bin/mkdir -p ${NUT_ROOT}/x86_64-pc-linux-gnu-nut-server
ExecStartPre=/bin/ln -sfn ${NUT_ROOT}/etc ${NUT_ROOT}/x86_64-pc-linux-gnu-nut-server/etc
ExecStartPre=/bin/ln -sfn ${NUT_ROOT}/var ${NUT_ROOT}/x86_64-pc-linux-gnu-nut-server/var
ExecStartPre=-/usr/bin/pkill -9 -f usbhid-ups
ExecStartPre=-/bin/rm -f ${NUT_ROOT}/var/state/ups/usbhid-ups-${NUT_UPS_NAME}.pid

ExecStart=${NUT_ROOT}/sbin/upsdrvctl start
ExecStop=${NUT_ROOT}/sbin/upsdrvctl stop
Restart=on-failure
RestartSec=10
TimeoutStartSec=60

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/nut-ecoflow-server.service <<EOF
[Unit]
Description=NUT EcoFlow upsd
Requires=nut-ecoflow-driver.service
After=nut-ecoflow-driver.service

[Service]
Type=simple
User=root
WorkingDirectory=${NUT_ROOT}
Environment=NUT_CONFPATH=${NUT_ROOT}/etc
Environment=LD_LIBRARY_PATH=${NUT_ROOT}/lib
ExecStart=${NUT_ROOT}/sbin/upsd -F
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable -q nut-ecoflow-driver nut-ecoflow-server
msg_ok "Created NUT Services"

setup_uv
fetch_and_deploy_gh_release "pve-usv" "ffind-dev/pve-ups" "tarball"

msg_info "Setting up PVE-UPS"
useradd --system --home /opt/pve-usv --shell /usr/sbin/nologin pveusv
install -d -o pveusv -g pveusv -m 0750 \
  /etc/pve-usv \
  /var/lib/pve-usv \
  /var/lib/pve-usv/agent \
  /var/lib/pve-usv/agent/queue \
  /var/lib/pve-usv/updates
chown -R pveusv:pveusv /opt/pve-usv
cd /opt/pve-usv
$STD uv venv --clear --seed venv
$STD uv pip install --python venv/bin/python .
chmod 0755 deploy/pve-usv-agent.sh
msg_ok "Set up PVE-UPS"

msg_info "Configuring PVE-UPS"
session_secret="$(cat /proc/sys/kernel/random/uuid)$(cat /proc/sys/kernel/random/uuid)"
session_secret="${session_secret//-/}"
cat >/etc/pve-usv/config.yaml <<EOF
configured: false
dry_run: true
session_secret: "${session_secret}"
ups:
  - id: ecoflow
    name: EcoFlow
    type: nut
    host: 127.0.0.1
    port: ${NUT_PORT}
    ups_name: ${NUT_UPS_NAME}
    username: ${NUT_USER}
    password: "${var_nut_password}"
history:
  enabled: true
  retention_days: 90
EOF
chown pveusv:pveusv /etc/pve-usv/config.yaml
chmod 600 /etc/pve-usv/config.yaml
msg_ok "Configured PVE-UPS"

msg_info "Creating PVE-UPS Services"
install -m 0644 /opt/pve-usv/deploy/pve-usv.service /etc/systemd/system/pve-usv.service
install -m 0644 /opt/pve-usv/deploy/pve-usv-agent.service /etc/systemd/system/pve-usv-agent.service
install -m 0644 /opt/pve-usv/deploy/pve-usv-agent.path /etc/systemd/system/pve-usv-agent.path
install -m 0644 /opt/pve-usv/deploy/pve-usv-agent.timer /etc/systemd/system/pve-usv-agent.timer
systemctl daemon-reload
systemctl enable -q --now pve-usv pve-usv-agent.path pve-usv-agent.timer
msg_ok "Created PVE-UPS Services"

local_ip="$(ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4; exit}' || true)"
local_ip="${local_ip%%/*}"
cat >/root/ecoflow-nut.creds <<EOF
UI: http://${local_ip}:8080
NUT UPS name: ${NUT_UPS_NAME}
NUT host: 127.0.0.1
NUT port: ${NUT_PORT}
EcoFlow app port: ${NUT_APP_PORT}
NUT username: ${NUT_USER}
NUT password: ${var_nut_password}
EOF
chmod 600 /root/ecoflow-nut.creds

motd_ssh
customize
cleanup_lxc
