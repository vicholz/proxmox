#!/usr/bin/env bash
# Proxmox Ubuntu VM Sunshine Setup
set -euo pipefail

LOG_FILE="/tmp/sunshine-vm-$(date +%Y%m%d-%H%M%S).log"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log() { echo -e "${GREEN}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
error() { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; exit 1; }
prompt() { echo -e "${BLUE}[?]${NC} $*"; }

check_root() { [[ $EUID -eq 0 ]] || error "Run as root on the Proxmox host."; }
confirm() { local a; read -rp "$1 [y/N]: " a; [[ "${a,,}" == y* ]]; }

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
    [[ -n "$VMID" ]] || error "Invalid selection."
    log "Selected VM $VMID"
}

configure_passthrough() {
    log "Configuring PCI passthrough..."
    local gpu audio
    gpu=$(lspci -nn | grep -i nvidia | grep -E 'VGA|3D' | head -1 | awk '{print $1}')
    audio=$(lspci -nn | grep -i nvidia | grep -i audio | head -1 | awk '{print $1}')
    [[ -z "$gpu" ]] && error "No NVIDIA GPU found."
    log "GPU: $gpu"
    [[ -n "$audio" ]] && log "Audio: $audio"

    if qm status "$VMID" | grep -q running; then
        log "Stopping VM..."
        qm stop "$VMID"
        sleep 3
    fi

    qm set "$VMID" --machine q35 || true
    qm set "$VMID" --bios ovmf || true
    qm set "$VMID" --hostpci0 "${gpu},pcie=1,x-vga=1" || warn "GPU passthrough failed"
    if [[ -n "$audio" ]]; then
        qm set "$VMID" --hostpci1 "${audio},pcie=1" || warn "Audio passthrough failed"
    fi
    log "PCI passthrough configured."
}

get_vm_ip() {
    log "Trying guest agent for IP..."
    local ip
    ip=$(qm guest cmd "$VMID" network-get-interfaces 2>/dev/null | grep -oP '"ip-address"\s*:\s*"\K[0-9.]+' | grep -v '^127\.' | head -1 || true)
    if [[ -n "$ip" ]]; then
        echo "$ip"
        return
    fi
    warn "Could not auto-detect IP."
    read -rp "Enter VM IP: " ip
    echo "$ip"
}

guest_setup() {
    local ip="$1"
    log "SSHing to $ip for guest setup..."
    ssh -o StrictHostKeyChecking=no root@"$ip" bash -s << 'GUEST_EOF'
set -e
apt-get update -qq
apt-get install -y wget curl xserver-xorg-video-dummy xserver-xorg-input-all xinput pulseaudio || true
if ! id steamuser &>/dev/null; then
    adduser --disabled-password --gecos "" steamuser
    echo "steamuser:steamuser" | chpasswd
fi
usermod -aG video,render,input,audio steamuser || true
echo "Guest base packages and user ready."
echo "Install NVIDIA driver and Sunshine manually or extend this script."
GUEST_EOF
    log "Guest commands finished."
}

main() {
    check_root
    select_vm
    configure_passthrough
    if confirm "Start VM and run guest setup via SSH?"; then
        qm start "$VMID"
        log "Waiting for boot..."
        sleep 20
        local ip
        ip=$(get_vm_ip)
        guest_setup "$ip"
    else
        log "Passthrough done. Start VM and finish guest setup manually."
    fi
    log "Complete."
}

main "$@"
