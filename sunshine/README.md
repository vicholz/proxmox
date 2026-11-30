# Proxmox Sunshine Interactive Setup & Repair

Single interactive script that runs **entirely on the Proxmox host**. It lists available containers with descriptions (or hostname/ID), executes all actions remotely via `pct exec`, and writes persistent configs that survive CT reboots.

## Quick start

On the Proxmox host:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vicholz/proxmox/main/sunshine/sunshine-setup.sh)
```

Or with wget:

```bash
bash <(wget -qO- https://raw.githubusercontent.com/vicholz/proxmox/main/sunshine/sunshine-setup.sh)
```

## Features

1. **Install / update NVIDIA drivers on the host** and prepare devices.
2. **Create a new privileged Ubuntu CT** with:
   - Matching NVIDIA userspace drivers (no kernel module)
   - Xorg dummy virtual display
   - Sunshine
   - PulseAudio (system mode + NVIDIA ALSA sink)
   - Steam client + 32-bit dependencies
   - Proper users, groups, permissions, device passthrough, and services
   - Interactive resolution selection (standard and ultrawide 1080p / 2K / 4K / 8K at 60 Hz; only one active at a time)
   - Sets a description such as "Steam Sunshine Ubuntu" for easy identification
3. **Update host and/or CT NVIDIA drivers**.
4. **Repair** configs, services, and permissions.
5. **Change virtual display resolution**.

## Key fixes included

- Privileged container (`unprivileged: 0`) required for reliable uinput / udevd.
- `lxc.mount.auto: sys:rw` + AppArmor unconfined + empty `lxc.cap.drop`.
- Xorg dummy (not Xvfb) so virtual input devices can be hot-plugged.
- Automatic creation of `/dev/input/event*` nodes (required because LXC does not always materialize them).
- PulseAudio system mode with NVIDIA card sink (`hw:1,0` by default).
- Sound devices for both Intel and NVIDIA cards are passed through.
- Resolution modelines for common 60 Hz modes.
- All services, configs, and scripts are written to disk so they persist across reboots.

## Usage

The menu lists existing containers as `100 - Steam Sunshine Ubuntu` (or hostname / just the ID if no description is set).

## After setup

- Find CT IP: `pct exec <CTID> -- ip -4 addr show eth0`
- Open `https://<ct-ip>:47990`
- Log in and pair with Moonlight.
- Default steamuser password: `steamuser` (change it).
- Match the resolution in the Sunshine web UI and Moonlight client.

## Repairing inputs

If keyboard/mouse stop working after a Moonlight reconnect:

1. Connect from Moonlight.
2. Inside the CT (or via `pct exec`) run the node creation script, then restart Xorg + Sunshine.
   Or use menu option 4 (Repair).

## Requirements

- Proxmox VE host with NVIDIA GPU
- Internet access
- Ubuntu LXC template available (or download one with `pveam`)
