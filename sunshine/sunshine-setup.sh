#!/usr/bin/env bash
# Proxmox Sunshine Interactive Setup & Repair Script
# Handles host drivers, privileged CT creation, NVIDIA/input/audio passthrough,
# Xorg dummy, Sunshine, PulseAudio, Steam, resolution changes, and repairs.
# All configs are written to disk (LXC conf, systemd units, Xorg conf, scripts)
# so they persist across CT reboots. All CT actions use pct exec from the host.
# Incorporates working fixes: privileged CT, Xorg dummy, input node creation,
# PulseAudio system mode + NVIDIA sink, proper permissions.
set -euo pipefail

LOG_FILE="/tmp/sunshine-setup-$(date +%Y%m%d-%H%M%S).log"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log() { echo -e "${GREEN}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
error() { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; exit 1; }
prompt() { echo -e "${BLUE}[?]${NC} $*"; }

# Latest known NVIDIA driver versions (update as needed)
declare -A NVIDIA_DRIVERS=(
    ["1"]="620.70.06"
    ["2"]="595.112.07"
    ["3"]="580.196.07"
    ["4"]="615.71.10"
    ["5"]="615.78.08"
)

# Resolutions with descriptions (standard and ultrawide at 60 Hz)
declare -A RESOLUTIONS=(
    ["1"]="1920x1080 (1080p)"
    ["2"]="2560x1440 (2K / 1440p)"
    ["3"]="3840x2160 (4K)"
    ["4"]="7680x4320 (8K)"
    ["5"]="2560x1080 (Ultrawide 1080p)"
    ["6"]="3440x1440 (Ultrawide 1440p / 2K UW)"
    ["7"]="5120x2160 (Ultrawide 4K)"
)

# Modelines for common modes (60 Hz) — keyed by base resolution
declare -A MODELINES=(
    ["1920x1080"]='Modeline "1920x1080_60"  148.50  1920 2008 2052 2200  1080 1084 1089 1125 +hsync +vsync'
    ["2560x1440"]='Modeline "2560x1440_60"  312.25  2560 2752 3024 3488  1440 1443 1448 1493 -hsync +vsync'
    ["3840x2160"]='Modeline "3840x2160_60"  533.25  3840 3888 3920 4000  2160 2163 2168 2222 +hsync -vsync'
    ["7680x4320"]='Modeline "7680x4320_60"  2376.00 7680 8360 9192 10752  4320 4323 4333 4500 +hsync -vsync'
    ["2560x1080"]='Modeline "2560x1080_60"  185.58  2560 2624 2688 2784  1080 1083 1093 1111 +hsync -vsync'
    ["3440x1440"]='Modeline "3440x1440_60"  319.75  3440 3488 3520 3600  1440 1443 1453 1481 +hsync -vsync'
    ["5120x2160"]='Modeline "5120x2160_60"  742.50  5120 5208 5248 5376  2160 2163 2173 2222 +hsync -vsync'
)

check_root() { [[ $EUID -eq 0 ]] || error "Must run as root on the Proxmox host."; }

# Fixed select_from_list: sets global SELECTED instead of echoing (avoids subshell read issues)
select_from_list() {
    local -n arr=$1
    local title=$2
    echo ""
    prompt "$title"
    for key in $(echo "${!arr[@]}" | tr ' ' '\n' | sort -n); do
        echo "  $key) ${arr[$key]}"
    done
    local choice
    while true; do
        read -rp "Select (number): " choice
        if [[ -n "${arr[$choice]:-}" ]]; then
            SELECTED="${arr[$choice]}"
            # Strip description if present for internal use
            SELECTED="${SELECTED%% (*}"
            return 0
        fi
        warn "Invalid selection. Try again."
    done
}


check_service() {
    local svc="$1"
    local ctid="${2:-}"
    if [[ -n "$ctid" ]]; then
        if pct exec "$ctid" -- systemctl is-active --quiet "$svc"; then
            log "Service $svc is active in CT $ctid"
        else
            warn "Service $svc is NOT active in CT $ctid"
            pct exec "$ctid" -- systemctl status "$svc" --no-pager || true
        fi
    else
        if systemctl is-active --quiet "$svc"; then
            log "Service $svc is active"
        else
            warn "Service $svc is NOT active"
            systemctl status "$svc" --no-pager || true
        fi
    fi
}

confirm() {
    local ans
    read -rp "$1 [y/N]: " ans
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

get_ctid() {
    if [[ -n "${CTID:-}" ]]; then return; fi
    mapfile -t configs < <(ls /etc/pve/lxc/*.conf 2>/dev/null | xargs -I{} basename {} .conf)
    if [[ ${#configs[@]} -eq 0 ]]; then error "No containers found."; fi
    echo ""
    prompt "Select container:"
    local i=1
    declare -A ct_map
    for ctid in "${configs[@]}"; do
        local hostname desc
        hostname=$(grep -E '^hostname:' "/etc/pve/lxc/${ctid}.conf" 2>/dev/null | awk '{print $2}' || echo "")
        desc=$(grep -E '^description:' "/etc/pve/lxc/${ctid}.conf" 2>/dev/null | cut -d: -f2- | xargs || echo "")
        if [[ -n "$desc" ]]; then
            echo "  $i) $ctid - $desc"
        elif [[ -n "$hostname" ]]; then
            echo "  $i) $ctid - $hostname"
        else
            echo "  $i) $ctid"
        fi
        ct_map[$i]=$ctid
        ((i++))
    done
    local choice
    while true; do
        read -rp "Select: " choice
        if [[ -n "${ct_map[$choice]:-}" ]]; then
            CTID="${ct_map[$choice]}"
            log "Using CT $CTID"
            return 0
        fi
        warn "Invalid selection. Try again."
    done
}

# ---------------------------------------------------------------------------
# 1. Host NVIDIA drivers + device prep
# ---------------------------------------------------------------------------
install_host_drivers() {
    log "=== Install / Update NVIDIA drivers on host ==="
    select_from_list NVIDIA_DRIVERS "Select NVIDIA driver version:"
    local version="$SELECTED"
    local url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${version}/NVIDIA-Linux-x86_64-${version}.run"
    local dest="/tmp/NVIDIA-Linux-x86_64-${version}.run"
    log "Downloading $url"
    wget -q --show-progress -O "$dest" "$url" || error "Download failed."
    chmod +x "$dest"
    apt-get update -qq
    apt-get install -y build-essential "pve-headers-$(uname -r)" dkms 2>/dev/null || apt-get install -y build-essential dkms
    if [[ ! -f /etc/modprobe.d/blacklist-nouveau.conf ]]; then
        echo -e "blacklist nouveau\noptions nouveau modeset=0" > /etc/modprobe.d/blacklist-nouveau.conf
        update-initramfs -u
    fi
    log "Running installer..."
    "$dest" --dkms --no-x-check --no-nouveau-check --silent || warn "Installer returned non-zero (check logs)."
    nvidia-modprobe -c 0 -m 2>/dev/null || true
    modprobe nvidia-drm modeset=1 2>/dev/null || true
    modprobe uinput 2>/dev/null || true
    if command -v nvidia-smi &>/dev/null; then
        nvidia-smi
        log "Host NVIDIA drivers installed/updated."
    else
        warn "nvidia-smi not found. A reboot may be required."
    fi
}

# ---------------------------------------------------------------------------
# 2. Create new privileged CT + full stack
# ---------------------------------------------------------------------------
create_new_ct() {
    log "=== Create new privileged Ubuntu CT ==="
    mapfile -t templates < <(pveam list local 2>/dev/null | awk 'NR>1 {print $1}' | grep -i ubuntu | head -20)
    if [[ ${#templates[@]} -eq 0 ]]; then
        warn "No Ubuntu templates found. Download one first (pveam download local ubuntu-...). "
        read -rp "Enter full template name: " tmpl
    else
        echo "Available Ubuntu templates:"
        local j=1
        for t in "${templates[@]}"; do echo "  $j) $t"; ((j++)); done
        local tchoice
        while true; do
            read -rp "Select template number: " tchoice
            if [[ -n "${templates[$((tchoice-1))]:-}" ]]; then
                tmpl="${templates[$((tchoice-1))]}"
                break
            fi
            warn "Invalid selection. Try again."
        done
    fi
    read -rp "CT ID (e.g. 100): " CTID
    read -rp "Hostname: " hostname
    read -rp "Root password: " -s rootpass; echo
    read -rp "Memory (MB, default 8192): " mem; mem=${mem:-8192}
    read -rp "Disk (GB, default 64): " disk; disk=${disk:-64}
    pct create "$CTID" "local:vztmpl/${tmpl}" \
        --hostname "$hostname" \
        --password "$rootpass" \
        --memory "$mem" \
        --rootfs "local-lvm:${disk}" \
        --net0 "name=eth0,bridge=vmbr0,ip=dhcp" \
        --features "nesting=1,keyctl=1" \
        --unprivileged 0 \
        --ostype ubuntu \
        --description "Steam Sunshine Ubuntu"
    log "Privileged CT $CTID created."
    apply_passthrough
    install_ct_stack
}

apply_passthrough() {
    log "=== Apply NVIDIA + input + sound passthrough ==="
    # Stop the CT so device changes can be applied cleanly
    if pct status "$CTID" 2>/dev/null | grep -q running; then
        log "Stopping CT $CTID to apply device changes..."
        if pct stop "$CTID"; then
            log "CT $CTID stopped successfully."
        else
            warn "pct stop returned non-zero (continuing)"
        fi
        sleep 2
    fi
    nvidia-modprobe -c 0 -m 2>/dev/null || true
    modprobe nvidia-drm modeset=1 2>/dev/null || true
    modprobe uinput 2>/dev/null || true
    sed -i '/^dev[0-9]*:/d' "/etc/pve/lxc/${CTID}.conf" 2>/dev/null || true
    local idx=0
    for dev in /dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools /dev/nvidia-modeset /dev/uinput; do
        if [[ -e "$dev" ]]; then
            log "Passing through $dev as dev$idx"
            pct set "$CTID" --dev${idx} "${dev},mode=0666" || warn "Failed to set $dev (continuing)"
            ((idx++))
        fi
    done
    if [[ -e /dev/dri/renderD128 ]]; then
        log "Passing through /dev/dri/renderD128 as dev$idx"
        pct set "$CTID" --dev${idx} "/dev/dri/renderD128,mode=0666" || warn "Failed to set renderD128 (continuing)"
        ((idx++))
    fi
    for dev in /dev/snd/controlC1 /dev/snd/pcmC1D3p /dev/snd/pcmC1D7p /dev/snd/pcmC1D8p /dev/snd/pcmC1D9p \
               /dev/snd/controlC0 /dev/snd/pcmC0D0p /dev/snd/pcmC0D0c /dev/snd/timer; do
        if [[ -e "$dev" ]]; then
            log "Passing through $dev as dev$idx"
            pct set "$CTID" --dev${idx} "${dev},mode=0666" || warn "Failed to set $dev (continuing)"
            ((idx++))
        fi
    done
    local conf="/etc/pve/lxc/${CTID}.conf"
    grep -q "^unprivileged: 0" "$conf" || echo "unprivileged: 0" >> "$conf"
    grep -q "lxc.mount.auto: sys:rw" "$conf" || echo "lxc.mount.auto: sys:rw" >> "$conf"
    grep -q "lxc.apparmor.profile: unconfined" "$conf" || echo "lxc.apparmor.profile: unconfined" >> "$conf"
    grep -q "^lxc.cap.drop:" "$conf" || echo "lxc.cap.drop:" >> "$conf"
    grep -q "lxc.cgroup2.devices.allow: c 195:\*" "$conf" || echo "lxc.cgroup2.devices.allow: c 195:* rwm" >> "$conf"
    grep -q "lxc.cgroup2.devices.allow: c 10:223" "$conf" || echo "lxc.cgroup2.devices.allow: c 10:223 rwm" >> "$conf"
    grep -q "lxc.cgroup2.devices.allow: c 13:\*" "$conf" || echo "lxc.cgroup2.devices.allow: c 13:* rwm" >> "$conf"
    grep -q "lxc.cgroup2.devices.allow: c 116:\*" "$conf" || echo "lxc.cgroup2.devices.allow: c 116:* rwm" >> "$conf"
    log "Passthrough applied. Starting CT $CTID..."
    if pct start "$CTID"; then
        log "CT $CTID started successfully."
    else
        warn "pct start returned non-zero (continuing)"
    fi
    sleep 4
    log "CT $CTID is ready."
}

install_ct_stack() {
    log "=== Install NVIDIA userspace, Xorg dummy, Sunshine, PulseAudio, Steam ==="
    select_from_list NVIDIA_DRIVERS "Select NVIDIA driver version for CT (should match host):"
    local version="$SELECTED"
    select_from_list RESOLUTIONS "Select virtual display resolution (only one will be active):"
    local res="$SELECTED"
    RESOLUTION="$res"

    local url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${version}/NVIDIA-Linux-x86_64-${version}.run"
    local dest="/tmp/NVIDIA-Linux-x86_64-${version}.run"
    [[ -f "$dest" ]] || { wget -q --show-progress -O "$dest" "$url"; chmod +x "$dest"; }
    pct push "$CTID" "$dest" /tmp/nvidia-driver.run

    pct exec "$CTID" -- bash -c '
        set -e
        apt-get update -qq
        apt-get install -y wget curl xserver-xorg-video-dummy xserver-xorg-input-all xinput dbus-x11 pulseaudio \
            libegl1:i386 libgbm1:i386 libgl1-mesa-dri:i386 libgl1:i386 steam-installer steam-libs-i386:i386 \
            xdg-desktop-portal xdg-desktop-portal-gtk || true
        dpkg --add-architecture i386 || true
        apt-get update -qq || true
        apt-get -f install -y || true

        /tmp/nvidia-driver.run --no-kernel-module --no-dkms --silent || true

        if ! id steamuser &>/dev/null; then
            adduser --disabled-password --gecos "" steamuser
            echo "steamuser:steamuser" | chpasswd
        fi
        usermod -aG video,render,input,audio,pulse-access steamuser || true
        chmod 666 /dev/nvidia* /dev/dri/renderD* /dev/uinput /dev/snd/* 2>/dev/null || true
        mkdir -p /run/user/1001
        chown steamuser:steamuser /run/user/1001
        loginctl enable-linger steamuser 2>/dev/null || true

        SUNSHINE_URL=$(curl -sL https://api.github.com/repos/LizardByte/Sunshine/releases/latest | \
            grep -oP "browser_download_url.*ubuntu.*amd64\\.deb" | head -1 | cut -d\" -f4 || true)
        [[ -z "$SUNSHINE_URL" ]] && SUNSHINE_URL="https://github.com/LizardByte/Sunshine/releases/latest/download/sunshine-ubuntu-24.04-amd64.deb"
        wget -q -O /tmp/sunshine.deb "$SUNSHINE_URL" || true
        apt-get install -y /tmp/sunshine.deb || dpkg -i /tmp/sunshine.deb || true
        apt-get -f install -y || true
        mkdir -p /home/steamuser/.config/sunshine
        cat > /home/steamuser/.config/sunshine/sunshine.conf << EOF
csrf_allowed_origins = *
origin_web_ui_allowed = wan
address_family = both
EOF
        chown -R steamuser:steamuser /home/steamuser/.config
    '

    setup_xorg_and_services "$RESOLUTION"
    setup_pulseaudio
    log "CT stack installed. Sunshine web UI: https://<ct-ip>:47990"
    log "Default steamuser password: steamuser (change it)."
}

setup_xorg_and_services() {
    local res="$1"
    local modeline="${MODELINES[$res]:-Modeline \"${res}_60\"  148.50  1920 2008 2052 2200  1080 1084 1089 1125 +hsync +vsync}"
    pct exec "$CTID" -- bash -c "
        cat > /etc/X11/xorg-dummy.conf << 'EOF'
Section \"Device\"
    Identifier \"dummy\"
    Driver \"dummy\"
    VideoRam 256000
    Option \"IgnoreEDID\" \"true\"
    Option \"NoDDC\" \"true\"
EndSection
Section \"Monitor\"
    Identifier \"dummy_mon\"
    HorizSync 28.0-80.0
    VertRefresh 48.0-75.0
    ${modeline}
EndSection
Section \"Screen\"
    Identifier \"screen\"
    Device \"dummy\"
    Monitor \"dummy_mon\"
    DefaultDepth 24
    SubSection \"Display\"
        Depth 24
        Modes \"${res}_60\"
    EndSubSection
EndSection
Section \"ServerLayout\"
    Identifier \"layout\"
    Screen \"screen\"
    Option \"AutoAddDevices\" \"true\"
    Option \"AutoAddGPU\" \"false\"
EndSection
Section \"ServerFlags\"
    Option \"DontVTSwitch\" \"true\"
    Option \"AllowMouseOpenFail\" \"true\"
    Option \"AutoAddDevices\" \"true\"
EndSection
EOF

        cat > /usr/local/bin/create-input-nodes.sh << 'EOF'
#!/bin/bash
for sys in /sys/class/input/event*/dev; do
  [[ -f \"\$sys\" ]] || continue
  name=\$(basename \$(dirname \"\$sys\"))
  IFS=: read major minor < \"\$sys\"
  mknod /dev/input/\$name c \"\$major\" \"\$minor\" 2>/dev/null || true
  chmod 666 /dev/input/\$name 2>/dev/null || true
done
EOF
        chmod +x /usr/local/bin/create-input-nodes.sh

        cat > /usr/local/bin/start-sunshine.sh << 'EOF'
#!/bin/bash
# Resilient startup for Xorg dummy + Sunshine
mount -o remount,rw /sys || true
/lib/systemd/systemd-udevd --daemon || true
sleep 1
udevadm trigger --subsystem-match=input || true
/usr/local/bin/create-input-nodes.sh || true

# Clean any leftover Xorg on :99
killall Xorg 2>/dev/null || true
rm -f /tmp/.X99-lock /tmp/.X11-unix/X99
sleep 1

# Start Xorg dummy
Xorg :99 -config /etc/X11/xorg-dummy.conf -noreset -novtswitch >/tmp/xorg99.log 2>&1 &
sleep 2

# Start Sunshine as steamuser without full login (avoids "cannot set groups")
mkdir -p /run/user/1001
chown steamuser:steamuser /run/user/1001 || true
su -s /bin/bash steamuser -c 'export DISPLAY=:99; export XDG_RUNTIME_DIR=/run/user/1001; nohup sunshine > /tmp/sunshine.log 2>&1 &' || true
EOF
        chmod +x /usr/local/bin/start-sunshine.sh

        cat > /etc/systemd/system/sunshine.service << 'EOF'
[Unit]
Description=Sunshine Game Streaming Host
After=network.target pulseaudio-system.service

[Service]
Type=forking
ExecStart=/usr/local/bin/start-sunshine.sh
RemainAfterExit=yes
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        echo "Enabling and restarting sunshine service..."
        systemctl enable sunshine || true
        if systemctl restart sunshine; then
            echo "Sunshine service restarted."
        else
            echo "Sunshine restart returned non-zero."
        fi
        sleep 2
        if systemctl is-active --quiet sunshine; then
            echo "Sunshine is active."
        else
            echo "Sunshine is NOT active."
            systemctl status sunshine --no-pager || true
        fi
    "
}

setup_pulseaudio() {
    pct exec "$CTID" -- bash -c '
        mkdir -p /var/lib/pulse /var/run/pulse
        chown -R pulse:pulse /var/lib/pulse /var/run/pulse || true
        usermod -aG pulse-access root steamuser 2>/dev/null || true
        cat > /etc/systemd/system/pulseaudio-system.service << EOF
[Unit]
Description=PulseAudio System Mode
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/pulseaudio --system --daemonize=false --disallow-exit
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        mkdir -p /etc/systemd/system/pulseaudio-system.service.d
        cat > /etc/systemd/system/pulseaudio-system.service.d/load-sink.conf << EOF
[Service]
ExecStartPost=/bin/sleep 3
ExecStartPost=/usr/bin/pactl load-module module-alsa-sink device=hw:1,0
EOF
        systemctl daemon-reload
        echo "Enabling and starting pulseaudio-system service..."
        systemctl enable --now pulseaudio-system || true
        sleep 2
        if systemctl is-active --quiet pulseaudio-system; then
            echo "PulseAudio is active."
        else
            echo "PulseAudio is NOT active."
            systemctl status pulseaudio-system --no-pager || true
        fi
    '
}

# ---------------------------------------------------------------------------
# 3. Update drivers
# ---------------------------------------------------------------------------
update_drivers() {
    get_ctid
    log "=== Update NVIDIA drivers ==="
    if confirm "Update host drivers?"; then
        install_host_drivers
    fi
    if confirm "Update CT userspace drivers?"; then
        select_from_list NVIDIA_DRIVERS "Select version for CT:"
        local version="$SELECTED"
        local url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${version}/NVIDIA-Linux-x86_64-${version}.run"
        local dest="/tmp/NVIDIA-Linux-x86_64-${version}.run"
        [[ -f "$dest" ]] || { wget -q --show-progress -O "$dest" "$url"; chmod +x "$dest"; }
        pct push "$CTID" "$dest" /tmp/nvidia-driver.run
        pct exec "$CTID" -- /tmp/nvidia-driver.run --no-kernel-module --no-dkms --silent || true
        log "CT userspace updated."
    fi
}

# ---------------------------------------------------------------------------
# 4. Repair
# ---------------------------------------------------------------------------
repair() {
    get_ctid
    log "=== Repair configs, services, permissions ==="
    local was_running=false
    if pct status "$CTID" 2>/dev/null | grep -q running; then
        was_running=true
    fi
    apply_passthrough
    # Always ensure the CT is running at the end of repair
    log "Ensuring CT $CTID is running after repairs..."
    if pct status "$CTID" 2>/dev/null | grep -q running; then
        log "CT $CTID is already running."
    else
        log "Starting CT $CTID..."
        if pct start "$CTID"; then
            log "CT $CTID started successfully."
        else
            warn "pct start returned non-zero. Check 'pct status $CTID' and 'pct start $CTID' manually."
        fi
        sleep 4
    fi
    pct exec "$CTID" -- bash -c '
        chown -R steamuser:steamuser /home/steamuser 2>/dev/null || true
        mkdir -p /var/lib/pulse /var/run/pulse /run/user/1001
        chown -R pulse:pulse /var/lib/pulse /var/run/pulse || true
        chown steamuser:steamuser /run/user/1001 || true
        usermod -aG video,render,input,audio,pulse-access steamuser || true
        chmod 666 /dev/nvidia* /dev/uinput /dev/snd/* 2>/dev/null || true
        echo "Restarting pulseaudio-system..."
        if systemctl restart pulseaudio-system; then
            echo "pulseaudio-system restarted."
        else
            echo "pulseaudio-system restart returned non-zero."
        fi
        sleep 2
        if systemctl is-active --quiet pulseaudio-system; then
            echo "PulseAudio is active."
        else
            echo "PulseAudio is NOT active."
        fi
        pactl load-module module-alsa-sink device=hw:1,0 || true
        echo "Restarting sunshine..."
        if systemctl restart sunshine; then
            echo "sunshine restarted."
        else
            echo "sunshine restart returned non-zero."
        fi
        sleep 2
        if systemctl is-active --quiet sunshine; then
            echo "Sunshine is active."
        else
            echo "Sunshine is NOT active."
        fi
    '
    log "Repair complete. If inputs still fail, connect Moonlight then run inside the CT:"
    log "  /usr/local/bin/create-input-nodes.sh && killall Xorg; rm -f /tmp/.X99-lock /tmp/.X11-unix/X99; Xorg :99 -config /etc/X11/xorg-dummy.conf -noreset -novtswitch &"
}

# ---------------------------------------------------------------------------
# 5. Change resolution
# ---------------------------------------------------------------------------
change_resolution() {
    get_ctid
    select_from_list RESOLUTIONS "Select new resolution:"
    local res="$SELECTED"
    log "Changing resolution to $res"
    setup_xorg_and_services "$res"
    log "Resolution updated. Restart Moonlight client and match the resolution in Sunshine web UI."
}

# ---------------------------------------------------------------------------
# Main menu
# ---------------------------------------------------------------------------
main_menu() {
    while true; do
        echo ""
        echo "========================================"
        echo " Proxmox Sunshine Setup & Repair"
        echo "========================================"
        echo " 1) Install / Update NVIDIA drivers on host"
        echo " 2) Create new privileged CT + full Sunshine stack"
        echo " 3) Update host and/or CT NVIDIA drivers"
        echo " 4) Repair configs, services, permissions"
        echo " 5) Change virtual display resolution"
        echo " 6) Exit"
        echo ""
        local opt
        while true; do
            read -rp "Select option: " opt
            case "$opt" in
                1) install_host_drivers; break ;;
                2) create_new_ct; break ;;
                3) update_drivers; break ;;
                4) repair; break ;;
                5) change_resolution; break ;;
                6) log "Done."; exit 0 ;;
                *) warn "Invalid option. Try again." ;;
            esac
        done
    done
}

check_root
main_menu
