#!/usr/bin/env bash
# Proxmox Sunshine Interactive Setup & Repair Script
# Runs entirely on the Proxmox host. Lists CTs with descriptions.
# All CT actions use pct exec. Configs persist across reboots.
# Fixes: privileged CT, Xorg dummy on :10, sudo -u, NVIDIA HDMI sink hw:1,3,
# input node creation, proper Xorg socket cleanup, sudo ownership repair.
set -euo pipefail

LOG_FILE="/tmp/sunshine-setup-$(date +%Y%m%d-%H%M%S).log"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log() { echo -e "${GREEN}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
error() { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; exit 1; }
prompt() { echo -e "${BLUE}[?]${NC} $*"; }

declare -A NVIDIA_DRIVERS=(
    ["1"]="620.70.06"
    ["2"]="595.112.07"
    ["3"]="580.196.07"
    ["4"]="615.71.10"
    ["5"]="615.78.08"
)

declare -A RESOLUTIONS=(
    ["1"]="1920x1080 (1080p)"
    ["2"]="2560x1440 (2K / 1440p)"
    ["3"]="3840x2160 (4K)"
    ["4"]="7680x4320 (8K)"
    ["5"]="2560x1080 (Ultrawide 1080p)"
    ["6"]="3440x1440 (Ultrawide 1440p / 2K UW)"
    ["7"]="5120x2160 (Ultrawide 4K)"
)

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
            SELECTED="${SELECTED%% (*}"
            return 0
        fi
        warn "Invalid selection. Try again."
    done
}


# Multi-select with arrow keys + space to toggle. All selected by default.
# Sets SELECTED_OPTS to space-separated chosen keys. Returns 1 on exit.
multi_select() {
    local -n opts=$1
    local title=$2
    local -a keys=()
    local -A chosen
    for k in $(echo "${!opts[@]}" | tr ' ' '\n' | sort -n); do
        keys+=("$k")
        chosen[$k]=1
    done
    local count=${#keys[@]}
    local cursor=0
    local redraw=1

    # Hide cursor
    tput civis 2>/dev/null || true
    trap 'tput cnorm 2>/dev/null || true' EXIT

    while true; do
        if [[ $redraw -eq 1 ]]; then
            clear
            echo -e "${BLUE}[?]${NC} $title (arrow keys to move, space to toggle, Enter to confirm, x to exit)"
            echo ""
            for i in "${!keys[@]}"; do
                local k="${keys[$i]}"
                local mark="[ ]"
                [[ -n "${chosen[$k]:-}" ]] && mark="[x]"
                if [[ $i -eq $cursor ]]; then
                    echo -e "  ${GREEN}> $k) $mark ${opts[$k]}${NC}"
                else
                    echo "    $k) $mark ${opts[$k]}"
                fi
            done
            echo ""
            echo "  Enter = confirm selection    x = exit without changes"
            redraw=0
        fi

        # Read a key
        IFS= read -rsn1 key
        if [[ "$key" == $'\x1b' ]]; then
            read -rsn2 rest
            key+="$rest"
        fi

        case "$key" in
            $'\x1b[A'|$'\x1b[B')  # Up / Down
                if [[ "$key" == $'\x1b[A' ]]; then
                    ((cursor--))
                    [[ $cursor -lt 0 ]] && cursor=$((count-1))
                else
                    ((cursor++))
                    [[ $cursor -ge $count ]] && cursor=0
                fi
                redraw=1
                ;;
            ' ')  # Space to toggle
                local k="${keys[$cursor]}"
                if [[ -n "${chosen[$k]:-}" ]]; then
                    unset "chosen[$k]"
                else
                    chosen[$k]=1
                fi
                redraw=1
                ;;
            '')  # Enter
                SELECTED_OPTS=""
                for k in "${!chosen[@]}"; do
                    [[ -n "${chosen[$k]:-}" ]] && SELECTED_OPTS+="$k "
                done
                tput cnorm 2>/dev/null || true
                clear
                return 0
                ;;
            'x'|'X')
                SELECTED_OPTS=""
                tput cnorm 2>/dev/null || true
                clear
                return 1
                ;;
        esac
    done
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
    "$dest" --dkms --no-x-check --no-nouveau-check --silent || warn "Installer returned non-zero."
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

create_new_ct() {
    log "=== Create new privileged Ubuntu CT ==="
    mapfile -t templates < <(pveam list local 2>/dev/null | awk 'NR>1 {print $1}' | grep -i ubuntu | head -20)
    if [[ ${#templates[@]} -eq 0 ]]; then
        warn "No Ubuntu templates found."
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
            warn "Invalid selection."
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
    set +e
    local idx=0
    for dev in /dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools /dev/nvidia-modeset /dev/uinput; do
        if [[ -e "$dev" ]]; then
            log "Passing through $dev as dev$idx"
            pct set "$CTID" --dev${idx} "${dev},mode=0666" || warn "Failed to set $dev"
            ((idx++))
        fi
    done
    if [[ -e /dev/dri/renderD128 ]]; then
        log "Passing through /dev/dri/renderD128 as dev$idx"
        pct set "$CTID" --dev${idx} "/dev/dri/renderD128,mode=0666" || warn "Failed to set renderD128"
        ((idx++))
    fi
    for dev in /dev/snd/controlC1 /dev/snd/pcmC1D3p /dev/snd/pcmC1D7p /dev/snd/pcmC1D8p /dev/snd/pcmC1D9p \
               /dev/snd/controlC0 /dev/snd/pcmC0D0p /dev/snd/pcmC0D0c /dev/snd/timer; do
        if [[ -e "$dev" ]]; then
            log "Passing through $dev as dev$idx"
            pct set "$CTID" --dev${idx} "${dev},mode=0666" || warn "Failed to set $dev"
            ((idx++))
        fi
    done
    set -e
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
        warn "pct start returned non-zero"
    fi
    sleep 4
    log "CT $CTID is ready."
}

install_ct_stack() {
    log "=== Install NVIDIA userspace, Xorg dummy, Sunshine, PulseAudio, Steam ==="
    select_from_list NVIDIA_DRIVERS "Select NVIDIA driver version for CT (should match host):"
    local version="$SELECTED"
    select_from_list RESOLUTIONS "Select virtual display resolution:"
    local res="$SELECTED"
    RESOLUTION="$res"

    local url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${version}/NVIDIA-Linux-x86_64-${version}.run"
    local dest="/tmp/NVIDIA-Linux-x86_64-${version}.run"
    [[ -f "$dest" ]] || { wget -q --show-progress -O "$dest" "$url"; chmod +x "$dest"; }
    pct push "$CTID" "$dest" /tmp/nvidia-driver.run

    pct exec "$CTID" -- bash -c '
        set -e
        apt-get update -qq
        apt-get install -y wget curl sudo xserver-xorg-video-dummy xserver-xorg-input-all xinput dbus-x11 pulseaudio \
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
        # Fix sudo ownership (common after privilege conversion)
        chown root:root /usr/bin/sudo /etc/sudoers 2>/dev/null || true
        chmod 4755 /usr/bin/sudo 2>/dev/null || true
        chmod 440 /etc/sudoers 2>/dev/null || true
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
    log "Package step finished (exit code ignored)."
    set -e
    setup_xorg_and_services "$RESOLUTION"
    setup_pulseaudio
    log "CT stack installed. Sunshine web UI: https://<ct-ip>:47990"
    log "Default steamuser password: steamuser"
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
mount -o remount,rw /sys || true
/lib/systemd/systemd-udevd --daemon || true
sleep 1
udevadm trigger --subsystem-match=input || true
/usr/local/bin/create-input-nodes.sh || true
pkill -9 -f \"Xorg\" || true
rm -f /tmp/.X*-lock /tmp/.X11-unix/X* || true
mkdir -p /tmp/.X11-unix
chmod 1777 /tmp/.X11-unix
sleep 1
Xorg :10 -config /etc/X11/xorg-dummy.conf -noreset -novtswitch > /tmp/xorg10.log 2>&1 &
sleep 2
mkdir -p /run/user/1001
chown steamuser:steamuser /run/user/1001 || true
chown root:root /usr/bin/sudo /etc/sudoers 2>/dev/null || true
chmod 4755 /usr/bin/sudo 2>/dev/null || true
chmod 440 /etc/sudoers 2>/dev/null || true
sudo -u steamuser env DISPLAY=:10 XDG_RUNTIME_DIR=/run/user/1001 nohup sunshine > /tmp/sunshine.log 2>&1 &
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
        systemctl enable sunshine || true

        # Input watcher service
        cat > /usr/local/bin/input-watcher.sh << 'EOF'
#!/bin/bash
DISPLAY_NUM=10
XORG_CONF=/etc/X11/xorg-dummy.conf
LOG=/tmp/input-watcher.log
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
create_nodes() {
    local created=0
    for sys in /sys/class/input/event*/dev; do
        [[ -f "$sys" ]] || continue
        local name major minor
        name=$(basename "$(dirname "$sys")")
        IFS=: read -r major minor < "$sys"
        if [[ ! -e /dev/input/$name ]]; then
            mknod /dev/input/$name c "$major" "$minor" 2>/dev/null && chmod 666 /dev/input/$name
            log "Created /dev/input/$name"
            created=1
        fi
    done
    echo $created
}
restart_xorg() {
    log "Restarting Xorg"
    pkill -9 -f "Xorg :$DISPLAY_NUM" || true
    rm -rf /tmp/.X11-unix
    mkdir -p /tmp/.X11-unix
    chmod 1777 /tmp/.X11-unix
    rm -f /tmp/.X${DISPLAY_NUM}-lock
    sleep 1
    Xorg :$DISPLAY_NUM -config "$XORG_CONF" -noreset -novtswitch > /tmp/xorg${DISPLAY_NUM}.log 2>&1 &
    sleep 2
}
log "Watcher started"
while true; do
    if grep -q libvirtualhid /proc/bus/input/devices 2>/dev/null; then
        if [[ $(create_nodes) -eq 1 ]]; then
            restart_xorg
        fi
    fi
    sleep 2
done
EOF
        chmod +x /usr/local/bin/input-watcher.sh

        cat > /etc/systemd/system/input-watcher.service << 'EOF'
[Unit]
Description=Sunshine Input Node Watcher
After=sunshine.service

[Service]
ExecStart=/usr/local/bin/input-watcher.sh
Restart=always

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now input-watcher || true

        systemctl restart sunshine || true
        sleep 2
        systemctl is-active --quiet sunshine && echo \"Sunshine active\" || echo \"Sunshine NOT active\"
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
ExecStartPost=/usr/bin/pactl load-module module-alsa-sink device=hw:1,3
EOF
        systemctl daemon-reload
        systemctl enable --now pulseaudio-system || true
        sleep 2
        systemctl is-active --quiet pulseaudio-system && echo \"PulseAudio active\" || echo \"PulseAudio NOT active\"
    '
}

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

repair() {
    get_ctid
    log "=== Repair configs, services, permissions, packages ==="
    declare -A REPAIR_OPTS=(
        ["1"]="Re-apply NVIDIA/input/sound device passthrough"
        ["2"]="Ensure required packages are installed and fix ownerships"
        ["3"]="Recreate Xorg dummy + Sunshine service files"
        ["4"]="Recreate PulseAudio system service (NVIDIA HDMI sink)"
        ["5"]="Start/restart the CT if needed"
    )
    if ! multi_select REPAIR_OPTS "Select repair steps"; then
        log "Repair cancelled."
        return 0
    fi
    local do_passthrough=false do_packages=false do_xorg=false do_pulse=false do_start=false
    for opt in $SELECTED_OPTS; do
        case $opt in
            1) do_passthrough=true ;;
            2) do_packages=true ;;
            3) do_xorg=true ;;
            4) do_pulse=true ;;
            5) do_start=true ;;
        esac
    done

    if $do_passthrough; then
        apply_passthrough
    fi

    if $do_start; then
        log "Ensuring CT $CTID is running..."
        if ! pct status "$CTID" 2>/dev/null | grep -q running; then
            log "Starting CT $CTID..."
            pct start "$CTID" || warn "pct start failed"
            sleep 4
        else
            log "CT $CTID is already running."
        fi
    fi

    if $do_packages; then
        log "Ensuring required packages are installed..."
        set +e
        pct exec "$CTID" -- bash -c '
            apt-get update -qq || true
            apt-get install -y sudo xserver-xorg-video-dummy xserver-xorg-input-all xinput pulseaudio || true
            chown root:root /usr/bin/sudo /etc/sudoers 2>/dev/null || true
            chmod 4755 /usr/bin/sudo 2>/dev/null || true
            chmod 440 /etc/sudoers 2>/dev/null || true
            chown -R steamuser:steamuser /home/steamuser 2>/dev/null || true
            mkdir -p /var/lib/pulse /var/run/pulse /run/user/1001
            chown -R pulse:pulse /var/lib/pulse /var/run/pulse || true
            chown steamuser:steamuser /run/user/1001 || true
            usermod -aG video,render,input,audio,pulse-access steamuser || true
            chmod 666 /dev/nvidia* /dev/uinput /dev/snd/* 2>/dev/null || true
        '
        set -e
        log "Package step finished."
    fi

    if $do_xorg; then
        log "Recreating Xorg and Sunshine service files..."
        set +e
        setup_xorg_and_services "${RESOLUTION:-2560x1440}"
        set -e
        log "Xorg/Sunshine service recreation finished."
    fi

    if $do_pulse; then
        log "Recreating PulseAudio service..."
        set +e
        setup_pulseaudio
        set -e
        log "PulseAudio service recreation finished."
    fi

    log "Repair complete."
    log "If inputs fail after Moonlight connect, run inside the CT:"
    log "  /usr/local/bin/create-input-nodes.sh && pkill -9 -f Xorg; rm -rf /tmp/.X11-unix; mkdir -p /tmp/.X11-unix; chmod 1777 /tmp/.X11-unix; Xorg :10 -config /etc/X11/xorg-dummy.conf -noreset -novtswitch &"
}


change_resolution() {
    get_ctid
    select_from_list RESOLUTIONS "Select new resolution:"
    local res="$SELECTED"
    log "Changing resolution to $res"
    setup_xorg_and_services "$res"
    log "Resolution updated. Match it in the Sunshine web UI and Moonlight client."
}


setup_steam_remote_play() {
    get_ctid
    log "=== Setting up Steam Remote Play (Xorg dummy + Big Picture) ==="
    # Ensure packages
    pct exec "$CTID" -- bash -c 'apt-get install -y steam-installer xserver-xorg-video-dummy || true'
    # Xorg service
    pct exec "$CTID" -- bash -c '
        cat > /etc/systemd/system/xorg-dummy.service << EOF
[Unit]
Description=Xorg Dummy Display
After=network.target

[Service]
ExecStart=/usr/bin/Xorg :10 -config /etc/X11/xorg-dummy.conf -noreset -novtswitch
Restart=always

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now xorg-dummy || true
    '
    # Steam Big Picture service
    pct exec "$CTID" -- bash -c '
        mkdir -p /run/user/1001
        chown steamuser:steamuser /run/user/1001 || true
        cat > /etc/systemd/system/steam-bigpicture.service << EOF
[Unit]
Description=Steam Big Picture Mode
After=xorg-dummy.service
Requires=xorg-dummy.service

[Service]
User=steamuser
Environment=DISPLAY=:10
Environment=XDG_RUNTIME_DIR=/run/user/1001
ExecStart=/usr/games/steam -bigpicture
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now steam-bigpicture || true
    '
    log "Steam Remote Play services created."
    log "Enable Remote Play in Steam settings once it starts."
    log "Connect from another Steam client on the same network."
}

main_menu() {
    while true; do
        echo ""
        echo "========================================"
        echo " Proxmox Sunshine Setup & Repair"
        echo "========================================"
        echo " 1) Install / Update NVIDIA drivers on host"
        echo " 2) Create new privileged CT + full Sunshine stack"
        echo " 3) Update host and/or CT NVIDIA drivers"
        echo " 4) Repair configs, services, permissions, packages"
        echo " 5) Change virtual display resolution"
        echo " 6) Setup Steam Remote Play (Xorg + Big Picture)"
        echo " 7) Exit"
        echo " x) Exit"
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
                6) setup_steam_remote_play; break ;;
                7|x|X) log "Done."; exit 0 ;;
                *) warn "Invalid option." ;;
            esac
        done
    done
}

check_root
main_menu
