#!/usr/bin/env bash
_cs_boot="${COMMUNITY_SCRIPTS_CORE_DIR:-$(dirname "${BASH_SOURCE[0]}")/../../core}/core/build.func"
source "$_cs_boot" 2>/dev/null || source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/core/build.func")
# Source: https://www.reddit.com/r/Ecoflow_community/comments/1vygqjh/running_an_ecoflow_as_a_real_ups_for_proxmox_with/
# Web UI: https://github.com/ffind-dev/pve-ups | https://community-scripts.org/scripts/pve-ups
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
#
# Run on the Proxmox host from a copy of this folder:
#   bash ct/ecoflow-nut.sh

APP="EcoFlow NUT"
var_tags="${var_tags:-proxmox;ups;monitoring;usb}"
var_cpu="${var_cpu:-1}"
var_ram="${var_ram:-1024}"
var_disk="${var_disk:-6}"
var_os="${var_os:-debian}"
var_version="${var_version:-13}"
var_arm64="${var_arm64:-no}"
var_unprivileged="${var_unprivileged:-0}"
export var_nut_password="${var_nut_password:-}"

header_info "$APP"
variables
NSAPP="ecoflow-nut"
var_install="${NSAPP}-install"
color
catch_errors

function update_script() {
  header_info
  check_container_storage
  check_container_resources

  if [[ ! -d /opt/pve-usv || ! -x /opt/ecoflow-nut/x86_64-pc-linux-gnu-nut-server/sbin/upsd ]]; then
    msg_error "No ${APP} Installation Found!"
    exit
  fi

  if check_for_gh_release "pve-usv" "ffind-dev/pve-ups"; then
    msg_info "Stopping Services"
    systemctl stop pve-usv pve-usv-agent.path pve-usv-agent.timer
    msg_ok "Stopped Services"

    CLEAN_INSTALL=1 fetch_and_deploy_gh_release "pve-usv" "ffind-dev/pve-ups" "tarball"

    msg_info "Updating Application"
    cd /opt/pve-usv
    $STD uv venv --clear --seed venv
    $STD uv pip install --python venv/bin/python .
    chown -R pveusv:pveusv /opt/pve-usv
    chmod 0755 deploy/pve-usv-agent.sh
    install -m 0644 deploy/pve-usv.service /etc/systemd/system/pve-usv.service
    install -m 0644 deploy/pve-usv-agent.service /etc/systemd/system/pve-usv-agent.service
    install -m 0644 deploy/pve-usv-agent.path /etc/systemd/system/pve-usv-agent.path
    install -m 0644 deploy/pve-usv-agent.timer /etc/systemd/system/pve-usv-agent.timer
    systemctl daemon-reload
    msg_ok "Updated Application"

    msg_info "Starting Services"
    systemctl start pve-usv pve-usv-agent.path pve-usv-agent.timer
    msg_ok "Started Services"
    msg_ok "Updated ${APP}"
  fi
  exit
}

start
if [[ "${CT_TYPE:-1}" != "0" ]]; then
  msg_error "EcoFlow NUT needs a privileged container so the USB HID device can be passed through"
  exit 1
fi

if command -v lsusb >/dev/null 2>&1 && ! lsusb -d 3746:ffff >/dev/null 2>&1; then
  msg_warn "No EcoFlow USB device (3746:ffff) is plugged into this host yet. The driver retries until it appears"
fi

build_container

# Privileged containers already receive serial-device mounts. EcoFlow is a USB HID
# device under /dev/bus/usb, and that path number changes across reboots, so the
# whole bus directory has to be bind-mounted before the driver starts.
LXC_CONFIG="/etc/pve/lxc/${CTID}.conf"
if [[ -f "$LXC_CONFIG" ]] && ! grep -Fq 'dev/bus/usb dev/bus/usb' "$LXC_CONFIG"; then
  msg_info "Passing the USB bus into the container"
  printf '%s\n' 'lxc.mount.entry: /dev/bus/usb dev/bus/usb none bind,optional,create=dir' >>"$LXC_CONFIG"
  pct reboot "$CTID"
  ready=0
  for _ in $(seq 1 60); do
    if [[ "$(pct status "$CTID" 2>/dev/null)" == "status: running" ]] && pct exec "$CTID" -- true >/dev/null 2>&1; then
      ip_now="$(pct exec "$CTID" -- ip -4 -o addr show dev eth0 2>/dev/null | awk '{print $4; exit}' || true)"
      if [[ -n "$ip_now" ]]; then
        ready=1
        break
      fi
    fi
    sleep 2
  done
  if [[ "$ready" == "1" ]]; then
    msg_ok "Passed the USB bus into the container"
  else
    msg_warn "USB bus is configured, but container ${CTID} has no IPv4 address yet"
  fi
  if pct exec "$CTID" -- lsusb -d 3746:ffff >/dev/null 2>&1; then
    msg_ok "EcoFlow USB device is visible in the container"
  else
    msg_warn "EcoFlow USB device is not visible in the container yet. Plug it into the host and the driver will retry"
  fi
fi

description

msg_ok "Completed successfully!\n"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW}Access it using the following URL:${CL}"
echo -e "${GATEWAY}${BGN}http://${IP}:8080${CL}"
echo -e "${INFO}${YW}The setup wizard already has the EcoFlow source: NUT, 127.0.0.1, port 3493, UPS name nutdev1.${CL}"
echo -e "${INFO}${YW}Set a UI password and a Proxmox API token with Sys.PowerMgmt. Dry-run stays on until you turn it off.${CL}"
echo -e "${INFO}${YW}NUT credentials are in the container at /root/ecoflow-nut.creds${CL}"
