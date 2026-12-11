# EcoFlow NUT for Proxmox VE

This project creates a privileged Debian LXC on an x86-64 Proxmox node. An EcoFlow USB HID driver supplies telemetry to Network UPS Tools (NUT); [PVE-UPS](https://github.com/ffind-dev/pve-ups) reads it and can request a node shutdown through the Proxmox API. The guest does not run `upsmon`. **Proxmox VE 8.2.4 is a lab target, not a verified production deployment.** In particular, address the root-agent ownership issue below before trusting the appliance with a real shutdown token.

## Install on a test node

1. The target is an **EcoFlow DELTA 3 Plus**. Its [user manual](https://www.ecoflow.ie/wp-content/uploads/2025/03/EcoFlow-DELTA-3-Plus-Portable-Power-Station-User-Manual.pdf) describes wired UPS communication with a PC or NAS using a USB 2.0 data cable via USB-C. Before creating a container, run `lsusb` on the Proxmox host with the USB data cable disconnected, then again with it connected. Check the ID of the new entry. If nothing appears, check the cable and port. If the ID differs from `3746:ffff`, stop here: the launcher, driver startup check and NUT configuration all expect that exact ID. A match means the scripts will look for the right device, not that the driver can read it.

   Use a disposable CT on that node with template and container storage, outbound HTTPS, DNS, and a management-network IPv4 address. Defaults are 1 vCPU, 1 GiB RAM and 6 GiB disk. From the **host** shell as root, check:

   ```sh
   pveversion -v
   uname -m                         # x86_64
   lsusb -d 3746:ffff               # install usbutils if lsusb is unavailable
   pvesm status
   pveam update
   pveam available --section system | grep debian-12-standard
   ```

2. Copy this **whole project directory** to the node. The host launcher uses community-scripts to run the sibling `install/` script inside the CT; do not run the guest installer directly on the host. From the project root:

   ```sh
   COMMUNITY_SCRIPTS_ROOT="$PWD" var_version=12 bash ct/ecoflow-nut.sh
   ```

   Verify the displayed settings before creation: Debian **12** (the script defaults to **13**), **privileged**, unused CT ID, correct storage and network bridge. Use the generated NUT password. The launcher normally downloads helper code from `main` and the installer fetches the latest PVE-UPS release; review those inputs before running as root. The CT gets the entire host USB bus, not just the UPS. Use an isolated management network; deny untrusted access to TCP 8080 (HTTP UI), 3493 and 3496 (NUT).

3. Check the running appliance from the host, replacing `123` with the created CT ID. `lsusb` alone is not proof that the driver can claim the device.

   ```sh
   CTID=123
   pct config "$CTID"
   pct exec "$CTID" -- lsusb -d 3746:ffff
   pct exec "$CTID" -- systemctl is-active nut-ecoflow-driver nut-ecoflow-server pve-usv
   pct exec "$CTID" -- sh -c 'r=/opt/ecoflow-nut/x86_64-pc-linux-gnu-nut-server; LD_LIBRARY_PATH="$r/lib" "$r/bin/upsc" nutdev1@127.0.0.1:3493'
   ```

   Expect three `active` results and fresh `ups.status` and battery telemetry. If the driver or server is inactive, inspect `pct exec "$CTID" -- journalctl -b -u nut-ecoflow-driver -u nut-ecoflow-server`. Once USB is available, start both services explicitly and repeat the query. If the device is missing, verify the host ID, cable, CT bind mount and device permissions first.

4. Open `http://<CT-IP>:8080` over a trusted connection, set the UI password, and confirm the source is `nutdev1` at `127.0.0.1:3493`. NUT credentials are in `/root/ecoflow-nut.creds` **inside the CT**; do not publish them. Keep **dry-run enabled**. For later managed shutdown, PVE-UPS documents a dedicated API token with `Sys.PowerMgmt` scoped to the intended node; do not use a root token.

## Validation assessment

The [source walkthrough](https://www.reddit.com/r/Ecoflow_community/comments/1vygqjh/running_an_ecoflow_as_a_real_ups_for_proxmox_with/) reports working battery readings from a **RIVER 3 Max Plus**, not a DELTA 3 Plus, in a privileged Debian 12 guest, including after container and host reboots. It does not name the Proxmox host version. Debian 12 is recommended above to match that setup, not because Debian 13 was shown to fail. DELTA 3 Plus compatibility with this extracted driver remains unverified until the telemetry checks below pass on that model.

The scripts follow the walkthrough for reading the UPS: they extract EcoFlow's Synology driver rather than installing a competing Debian NUT driver, match USB ID `3746:ffff` instead of a changing device number, and recreate the config symlinks the vendor binaries expect. The walkthrough mounts the UPS's bus (e.g. `/dev/bus/usb/001`); the launcher mounts **all** buses. Both tolerate device renumbering, but the latter exposes more devices to the guest.

Shutdown is a separate implementation. The walkthrough starts `upsmon` with a local shutdown command inside the guest. This installer intentionally leaves it off: PVE-UPS reads NUT on port 3493 and decides whether to request shutdown of the **Proxmox node** via its API. Port 3496 remains available for the EcoFlow app. The author's reboot results support the driver setup, not the PVE-UPS decision or API path.

**Result: syntax and limited launcher checks passed; end-to-end operation on 8.2.4 is unverified.** On macOS arm64, `bash -n` passed for both scripts. With a disposable helper stub, the real launcher rejected an unprivileged CT before creation (exit 1), requested Debian 13 by default, and requested Debian 12 with the documented override. The [reviewed helper](https://github.com/community-scripts/core/blob/ff5c06dd04845d0c660670963508468c4297bec2/core/core.func) accepts the 8.2 host version; that check does not exercise the installed `pve-container` package. The vendor ZIP downloaded successfully and its nested SPK contained executable `upsdrvctl`, `usbhid-ups`, `upsd` and `upsc` at the expected paths. The binaries were not executed.

| Priority | Finding and operational impact |
|---|---|
| High | Both install and update recursively give `pveusv` ownership of `/opt/pve-usv`. The [v4.5.1 root agent](https://github.com/ffind-dev/pve-ups/blob/v4.5.1/deploy/pve-usv-agent.service) executes a script from that tree. The web-service account can therefore modify code that runs as root in a privileged CT. Keep agent code **and its parent directories** root-owned and non-writable by the service user across installs and updates before production use. |
| High | The launcher checks IPv4 and USB enumeration after reboot, not successful NUT reads. The installer only **enables** the NUT units; if the mount already exists the launcher skips the reboot. If USB is absent at boot, the driver's failed start can also leave the dependent server stopped after USB returns. The success banner is not a readiness check. |
| Important | The full USB bus is exposed, both NUT ports bind to `0.0.0.0`, and the UI uses HTTP. Restrict network access and avoid co-locating unrelated sensitive USB devices. The driver's pre-start cleanup can also terminate unrelated `usbhid-ups` processes; use a dedicated guest. |
| Important | Remote helper and application versions float, and the installer does not authenticate the vendor ZIP with a pinned digest or signature. Record and review exact artifacts before repeat deployments. A custom password is interpolated into both NUT and YAML without escaping; the generated alphanumeric default avoids this parsing issue. |

**Acceptance on the actual node:** keep dry-run on and use noncritical equipment. On an isolated UPS test load, use the `upsc` command above to check that `ups.status` changes from `OL` (line power) to `OB` (on battery, possibly `OB DISCHRG`) and back. Confirm the UI agrees and its event log records the expected dry-run decision. Repeat the telemetry check after a CT reboot, after USB disconnect/reconnect, and during a planned test-node reboot. Readings should return without manually starting either NUT service; while USB is absent, stale data should not be treated as healthy. These hardware checks and the actual Proxmox API shutdown action have not been performed as part of this review.
