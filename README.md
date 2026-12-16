# EcoFlow NUT for Proxmox VE

Install the EcoFlow USB driver, NUT server and PVE-UPS dashboard together in one container. No separate PVE-UPS install is needed.

## Install on Proxmox

1. Connect the DELTA 3 Plus to your x86-64 Proxmox node with a **USB-C data cable**. In the Proxmox web UI, select **your node → Shell**. Run the following as `root` on the **host**, not inside a VM or container.
2. Download this repo and start the installer:

   ```sh
   git clone --branch validation --single-branch https://github.com/jasonjgeiger/ecoflowNUTLXC.git &&
   cd ecoflowNUTLXC &&
   COMMUNITY_SCRIPTS_ROOT="$PWD" var_version=12 bash ct/ecoflow-nut.sh
   ```

   If `git` is missing, run `apt update && apt install -y git`, then retry. At the prompts, confirm **Debian 12**, a **privileged** container, and your storage and network bridge. If the installer warns that USB device `3746:ffff` is missing, check the cable and USB ID before relying on any readings.
3. Open the **`http://<container-IP>:8080`** address printed by the installer. Set a dashboard password and check that `nutdev1` shows the DELTA's battery charge. **Leave dry-run on.** This setup has not been tested end to end on Proxmox 8.2.4 with a DELTA 3 Plus; see the [assessment](#validation-assessment) before giving it a shutdown token.

## Check the installation

From the host, replace `123` with the new container ID. `lsusb` confirms the USB device is visible; `upsc` confirms NUT can actually read it.

   ```sh
   CTID=123
   pct config "$CTID"
   pct exec "$CTID" -- lsusb -d 3746:ffff
   pct exec "$CTID" -- systemctl is-active nut-ecoflow-driver nut-ecoflow-server pve-usv
   pct exec "$CTID" -- sh -c 'r=/opt/ecoflow-nut/x86_64-pc-linux-gnu-nut-server; LD_LIBRARY_PATH="$r/lib" "$r/bin/upsc" nutdev1@127.0.0.1:3493'
   ```

   Expect three `active` results and fresh `ups.status` and battery telemetry. If the driver or server is inactive, inspect `pct exec "$CTID" -- journalctl -b -u nut-ecoflow-driver -u nut-ecoflow-server`. Once USB is available, start both services explicitly and repeat the query. If the device is missing, verify the host ID, cable, CT bind mount and device permissions first.

The dashboard's NUT source is `nutdev1` at `127.0.0.1:3493`. NUT credentials are in `/root/ecoflow-nut.creds` **inside the CT**; do not publish them. For later managed shutdown, PVE-UPS documents a dedicated API token with `Sys.PowerMgmt` scoped to the intended node; do not use a root token.

## Correct a DELTA 3 Plus runtime that is 60× too short

The default installation uses EcoFlow's Synology 1.0.3 package. Its USB driver can publish the DELTA's **minutes** as NUT `battery.runtime`, which clients interpret as **seconds**. For example, `3960` on the vendor driver displays as 66 minutes instead of 66 hours. A fixed `override.battery.runtime` would freeze the reading, not fix its units.

On an **already working container** you can opt into just the [NUT 2.8.5 USB driver](https://github.com/networkupstools/nut/blob/v2.8.5/drivers/ecoflow-hid.c). EcoFlow's `upsd`, its clients, both ports, the dashboard, tokens, and settings stay in place. No second USB driver service is installed. `tools/runtime-driver.sh` builds the checksum-pinned driver inside the CT before switching. The build needs outbound HTTPS, Debian build packages and temporary disk space. Switching briefly interrupts UPS readings; do it on mains.

The helper includes [upstream’s fix for a per-poll memory leak](https://github.com/networkupstools/nut/commit/b1c991f277c1c93e363705295bcc6869b228918c) in the runtime conversion. Other USB variables may differ between drivers; this change does not add `ups.load`.

1. In **Terminal on your Mac**, from this repo, copy the local helper to your account on the Proxmox host (use the host's address if `mina` doesn't resolve):

   ```sh
   scp tools/runtime-driver.sh mina@mina:ecoflow-runtime-driver.sh
   ```

2. In the **Proxmox web UI → mina → Shell** (root host shell), find the EcoFlow container ID and run:

   ```sh
   pct list
   read -rp 'EcoFlow container ID from pct list: ' CTID
   pct push "$CTID" /home/mina/ecoflow-runtime-driver.sh /root/ecoflow-runtime-driver.sh
   pct exec "$CTID" -- bash /root/ecoflow-runtime-driver.sh apply
   ```

The helper checks the vendor subdriver and model, then locates `usbhid-ups-nutdev1` in the working `upsd` process's socket directory. In the Synology package that can be the package root, **not** `var/state/ups`, even though the PID files are under `var/state/ups`. A persistent systemd drop-in starts the corrected driver there and waits for its socket before the server starts. If the helper cannot read fresh DELTA runtime, charge and status through the server, it restores the vendor driver.

**Already built, then rolled back?** Copy the **updated** helper into the CT as above and replace `apply` with `retry`. This uses the existing 2.8.5 binary without downloading or building anything; it performs the same socket detection, telemetry checks and rollback. It prints the selected socket path and raw runtime.

In the PVE-UPS browser UI open **Settings → UPS devices → EcoFlow → Test UPS → Details per object**. For the same `3960`-minute device sample you should now see **`3960 min (237600 s)`**. Verify an on-battery sample before relying on a runtime threshold: an estimate on mains is not measured backup time at your load. Existing history is not rewritten.

To undo the switch, run this from the same **host shell**; no rebuild or container reboot is needed:

```sh
pct exec "$CTID" -- bash /root/ecoflow-runtime-driver.sh rollback
```

Verified on a disposable Debian 12 arm64 guest: the built driver accepts the installer's `ups.conf` and its conversion returns `237600` for `3960`. With an emulated x86-64 EcoFlow `upsd` and `upsc` and a simulated UPS data source, the client returned `Driver not connected` for the socket under `var/state/ups` and `237600` for the socket at the package root. `tests/runtime-driver.sh` exercises the service handoff, retry and rollback using real systemd units and Unix sockets. The final USB reading still needs verification on the live DELTA.

## How this uses the Community Scripts PVE-UPS installer

The [Community Scripts PVE-UPS appliance](https://community-scripts.org/scripts/pve-ups) **consumes** an existing NUT server; its install command does not create one for the DELTA. Choose one installation path:

| | PVE-UPS with an existing NUT server | This project with a USB-attached DELTA |
|---|---|---|
| Install on the Proxmox host | Use the install command on the PVE-UPS page. The default CT is unprivileged, with 1 vCPU, 512 MiB RAM and 4 GiB disk. | Follow the steps above **instead**. They create one privileged CT with the driver, NUT server and PVE-UPS. Do not run both launchers for this layout. |
| First-access wizard on port 8080 | Choose NUT, enter the reachable **NUT server's address**, port 3493 and the UPS name. `127.0.0.1` would refer to the PVE-UPS CT itself. | The installer seeds `nutdev1` at `127.0.0.1:3493`, leaves the wizard incomplete and enables dry-run. Confirm the readings before configuring shutdown. |

Compared against the upstream [host launcher](https://github.com/community-scripts/ProxmoxVE/blob/d3e475ea0a7625210667b6c3d17bf00e51b06f4b/ct/pve-ups.sh) and [guest installer](https://github.com/community-scripts/ProxmoxVE/blob/d3e475ea0a7625210667b6c3d17bf00e51b06f4b/install/pve-ups-install.sh): this project uses the same `start` / `build_container` / `description` lifecycle, release helper, `uv` environment and four upstream PVE-UPS systemd units. The update routine refreshes the PVE-UPS application and units, **not** the EcoFlow driver. These steps are maintained locally rather than calling the upstream installer, so changes to the Community Scripts recipe do not automatically carry over. The generated NUT source fields match the [PVE-UPS v4.5.1 configuration model](https://github.com/ffind-dev/pve-ups/blob/v4.5.1/app/config.py).

## Validation assessment

The [source walkthrough](https://www.reddit.com/r/Ecoflow_community/comments/1vygqjh/running_an_ecoflow_as_a_real_ups_for_proxmox_with/) reports working battery readings from a **RIVER 3 Max Plus**, not a DELTA 3 Plus, in a privileged Debian 12 guest, including after container and host reboots. It does not name the Proxmox host version. Debian 12 is recommended above to match that setup, not because Debian 13 was shown to fail. DELTA 3 Plus compatibility with this extracted driver remains unverified until the telemetry checks below pass on that model.

The scripts follow the walkthrough for reading the UPS: they extract EcoFlow's Synology driver rather than installing a competing Debian NUT driver, match USB ID `3746:ffff` instead of a changing device number, and recreate the config symlinks the vendor binaries expect. The walkthrough mounts the UPS's bus (e.g. `/dev/bus/usb/001`); the launcher mounts **all** buses. Both tolerate device renumbering, but the latter exposes more devices to the guest.

Shutdown is a separate implementation. The walkthrough starts `upsmon` with a local shutdown command inside the guest. This installer intentionally leaves it off: PVE-UPS reads NUT on port 3493 and decides whether to request shutdown of the **Proxmox node** via its API. Port 3496 remains available for the EcoFlow app. The author's reboot results support the driver setup, not the PVE-UPS decision or API path.

**Result: syntax and limited launcher checks passed; end-to-end operation on 8.2.4 is unverified.** On macOS arm64, `bash -n` passed for both scripts. With a disposable helper stub, the real launcher rejected an unprivileged CT before creation (exit 1), requested Debian 13 by default, and requested Debian 12 with the documented override. The [reviewed helper](https://github.com/community-scripts/core/blob/ff5c06dd04845d0c660670963508468c4297bec2/core/core.func) accepts the 8.2 host version; that check does not exercise the installed `pve-container` package. The vendor ZIP downloaded successfully and its nested SPK contained executable `upsdrvctl`, `usbhid-ups`, `upsd` and `upsc` at the expected paths. The launcher check did not run those binaries; the separate runtime check above exercised `upsd` and `upsc`.

| Priority | Finding and operational impact |
|---|---|
| High | Both install and update recursively give `pveusv` ownership of `/opt/pve-usv`. The [v4.5.1 root agent](https://github.com/ffind-dev/pve-ups/blob/v4.5.1/deploy/pve-usv-agent.service) executes a script from that tree. The web-service account can therefore modify code that runs as root in a privileged CT. Keep agent code **and its parent directories** root-owned and non-writable by the service user across installs and updates before production use. |
| High | The launcher checks IPv4 and USB enumeration after reboot, not successful NUT reads. The installer only **enables** the NUT units; if the mount already exists the launcher skips the reboot. If USB is absent at boot, the driver's failed start can also leave the dependent server stopped after USB returns. The success banner is not a readiness check. |
| Important | The full USB bus is exposed, both NUT ports bind to `0.0.0.0`, and the UI uses HTTP. Restrict network access and avoid co-locating unrelated sensitive USB devices. The driver's pre-start cleanup can also terminate unrelated `usbhid-ups` processes; use a dedicated guest. |
| Important | Remote helper and application versions float, and the installer does not authenticate the vendor ZIP with a pinned digest or signature. Record and review exact artifacts before repeat deployments. A custom password is interpolated into both NUT and YAML without escaping; the generated alphanumeric default avoids this parsing issue. |

**Acceptance on the actual node:** keep dry-run on and use noncritical equipment. On an isolated UPS test load, use the `upsc` command above to check that `ups.status` changes from `OL` (line power) to `OB` (on battery, possibly `OB DISCHRG`) and back. Confirm the UI agrees and its event log records the expected dry-run decision. Repeat the telemetry check after a CT reboot, after USB disconnect/reconnect, and during a planned test-node reboot. Readings should return without manually starting either NUT service; while USB is absent, stale data should not be treated as healthy. These hardware checks and the actual Proxmox API shutdown action have not been performed as part of this review.
