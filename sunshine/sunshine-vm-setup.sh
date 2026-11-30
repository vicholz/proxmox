#!/usr/bin/env bash
# Proxmox Ubuntu VM Sunshine + Steam Remote Play Setup
set -euo pipefail

LOG_FILE="/tmp/sunshine-vm-$(date +%Y%m%d-%H%M%S).log"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log() { echo -e "${GREEN}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
error() { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; exit 1; }
prompt() { echo -e "${BLUE}[?]${NC} $*"; }

declare -A NVIDIA_DRIVERS=(
    ["1"]="620.70.06" ["2"]="595.112.07" ["3"]="580.196.07"
    ["4"]="615.71.10" ["5"]="615.78.08"
)

check_root() { [[ $EUID -eq 0 ]] || error "Run as root on the Proxmox host."; }
confirm() { local a; read -rp "$1 [y/N]: " a; [[ "${a,,}" == y* ]]; }

select_from_list() {
    local -n arr=$1
    local title=$2
    echo ""
    prompt "$title"
    for key in $(echo "${!arr[@]}" | tr ' ' '\n' | sort -n); do
        echo "  $key) ${arr[$key]}"
    done
    local choice
    read -rp "Select: " choice
    SELECTED="${arr[$choice]}"
    [[ -n "$SELECTED" ]] || error "Invalid."
}

select_vm() {
    mapfile -t configs < <(ls /etc/pve/qemu-server/*.conf 2>/dev/null | xargs -I{} basename {} .conf)
    if [[ ${#configs[@]} -eq 0 ]]; then error "No VMs found."; fi
    echo ""
    prompt "Select VM:"
    local i=1
    declare -A map
    for vmid in "${configs[@]}"; do
        local name
        name=$(grep -E '^name:' "/etc/pve/qemu-server/${vmid}.conf" 2>/dev/null | awk '{print $2}' || echo "")
        [[ -n "$name" ]] && echo "  $i) $vmid - $name" || echo "  $i) $vmid"
        map[$i]=$vmid
        ((i++))
    done
    local choice
    read -rp "Select: " choice
    VMID="${map[$choice]}"
    [[ -n "$VMID" ]] || error "Invalid."
    log "Selected VM $VMID"
}

configure_passthrough() {
    log "Configuring PCI passthrough..."
    local gpu audio
    gpu=$(lspci -nn | grep -i nvidia | grep -E 'VGA|3D' | head -1 | awk '{print $1}')
    audio=$(lspci -nn | grep -i nvidia | grep -i audio | head -1 | awk '{print $1}')
    [[ -z "$gpu" ]] && error "No NVIDIA GPU found."
    log "GPU: $gpu  Audio: ${audio:-none}"

    if qm status "$VMID" | grep -q running; then
        qm stop "$VMID"
        sleep 3
    fi
    qm set "$VMID" --machine q35 || true
    qm set "$VMID" --bios ovmf || true
    qm set "$VMID" --hostpci0 "${gpu},pcie=1,x-vga=1" || warn "GPU failed"
    [[ -n "$audio" ]] && qm set "$VMID" --hostpci1 "${audio},pcie=1" || true
    log "Passthrough configured."
}

get_vm_ip() {
    local ip
    ip=$(qm guest cmd "$VMID" network-get-interfaces 2>/dev/null | grep -oP '"ip-address"\s*:\s*"\K[0-9.]+' | grep -v 127. | head -1 || true)
    if [[ -n "$ip" ]]; then echo "$ip"; return; fi
    read -rp "Enter VM IP: " ip
    echo "$ip"
}

guest_common() {
    local ip="$1"
    ssh -o StrictHostKeyChecking=no root@"$ip" bash -s << 'EOF'
set -e
apt-get update -qq
apt-get install -y wget curl build-essential dkms xserver-xorg-video-dummy xserver-xorg-input-all xinput pulseaudio steam-installer || true
if ! id steamuser &>/dev/null; then
    adduser --disabled-password --gecos "" steamuser
    echo "steamuser:steamuser" | chpasswd
fi
usermod -aG video,render,input,audio,pulse-access steamuser || true
EOF
}

install_nvidia() {
    local ip="$1" version="$2"
    local url="https://us.download.nvidia.com/XFree86/Linux-x86_64/${version}/NVIDIA-Linux-x86_64-${version}.run"
    local dest="/tmp/NVIDIA-Linux-x86_64-${version}.run"
    [[ -f "$dest" ]] || wget -q --show-progress -O "$dest" "$url"
    scp -o StrictHostKeyChecking=no "$dest" root@"$ip":/tmp/nvidia-driver.run
    ssh -o StrictHostKeyChecking=no root@"$ip" 'chmod +x /tmp/nvidia-driver.run && /tmp/nvidia-driver.run --dkms --silent || true'
}

setup_sunshine() {
    local ip="$1"
    ssh -o StrictHostKeyChecking=no root@"$ip" bash -s << 'EOF'
SUNSHINE_URL=$(curl -sL https://api.github.com/repos/LizardByte/Sunshine/releases/latest | grep -oP 'browser_download_url.*ubuntu.*amd64\.deb' | head -1 | cut -d\" -f4 || true)
[[ -z "$SUNSHINE_URL" ]] && SUNSHINE_URL="https://github.com/LizardByte/Sunshine/releases/latest/download/sunshine-ubuntu-24.04-amd64.deb"
wget -q -O /tmp/sunshine.deb "$SUNSHINE_URL" || true
apt-get install -y /tmp/sunshine.deb || dpkg -i /tmp/sunshine.deb || true
mkdir -p /home/steamuser/.config/sunshine
cat > /home/steamuser/.config/sunshine/sunshine.conf << CONF
csrf_allowed_origins = *
origin_web_ui_allowed = wan
address_family = both
CONF
chown -R steamuser:steamuser /home/steamuser/.config
EOF
}

setup_steam_remote_play() {
    local ip="$1"
    ssh -o StrictHostKeyChecking=no root@"$ip" bash -s << 'EOF'
cat > /etc/systemd/system/xorg-dummy.service << 'UNIT'
[Unit]
Description=Xorg Dummy
After=network.target
[Service]
ExecStart=/usr/bin/Xorg :10 -config /etc/X11/xorg-dummy.conf -noreset -novtswitch
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
mkdir -p /run/user/1001
chown steamuser:steamuser /run/user/1001 || true
cat > /etc/systemd/system/steam-bigpicture.service << 'UNIT'
[Unit]
Description=Steam Big Picture
After=xorg-dummy.service
Requires=xorg-dummy.service
[Service]
User=steamuser
Environment=DISPLAY=:10
Environment=XDG_RUNTIME_DIR=/run/user/1001
ExecStart=/usr/games/steam -bigpicture
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now xorg-dummy steam-bigpicture || true
EOF
}

main() {
    check_root
    select_vm
    configure_passthrough
    if ! confirm "Start VM and continue with guest setup?"; then
        log "Passthrough done. Exiting."
        exit 0
    fi
    qm start "$VMID"
    sleep 20
    local ip
    ip=$(get_vm_ip)
    guest_common "$ip"

    echo ""
    prompt "What to install in the guest?"
    echo "  1) NVIDIA drivers + Sunshine"
    echo "  2) NVIDIA drivers + Steam Remote Play"
    echo "  3) Both"
    local choice
    read -rp "Select: " choice
    select_from_list NVIDIA_DRIVERS "NVIDIA driver version:"
    local version="$SELECTED"
    install_nvidia "$ip" "$version"

    case $choice in
        1) setup_sunshine "$ip" ;;
        2) setup_steam_remote_play "$ip" ;;
        3) setup_sunshine "$ip"; setup_steam_remote_play "$ip" ;;
        *) warn "Nothing else installed." ;;
    esac
    log "Done. VM IP: $ip"
}

main "$@"
