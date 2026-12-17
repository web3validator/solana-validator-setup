#!/bin/bash

#############################################################################
# Jito-Solana Validator — Complete Setup Script
# Run as: sudo bash jito-full-setup.sh [JITO_TAG] [NETWORK]
#
# Examples:
#   sudo bash jito-full-setup.sh v3.1.9-jito mainnet
#   sudo bash jito-full-setup.sh v3.1.9-jito testnet
#
# Env overrides:
#   JITO_USER          — system user to create (default: ubuntu)
#   JITO_REPO          — git repo to clone (default: official jito-foundation)
#   BAM_REGION         — Jito BAM region: frankfurt|amsterdam|ny|dallas|london|singapore|tokyo|slc|dublin|sqq (siauliai)
#   ENABLE_LTO         — set to "true" for LTO build (slower, ~5-10% faster binary)
#   JITO_PREBUILT      — path to a tarball of prebuilt validator binaries. When
#                        set, STEP 6 (Rust) and the STEP 14 build are skipped and
#                        the tarball is unpacked into the bin dir instead. Turns
#                        a 20-30 minute compile into about a minute, which is the
#                        difference between fitting a one-hour turnaround and not.
#                        Build it once elsewhere:
#                          tar -C <jito-solana>/bin -czf jito-<tag>.tar.gz .
#   FAST               — "true" for a hot-swap spare that must be synced within the
#                        hour: no apt upgrade, runtime deps only when prebuilt,
#                        xfs for accounts (mkfs is instant), no GRUB change
#                        and no reboot -- the validator is started at the end.
#   AUTHORIZED_KEYS_FILE — file of ssh public keys installed (append + dedupe) for
#                        both root and the validator user BEFORE root login is
#                        disabled. Cherry only injects its key into root, so
#                        without this the validator user is unreachable.
#   KEY_DIR            — e.g. /mnt/ramdisk: keep ALL validator keys in tmpfs. No
#                        keypair is generated or written to disk; the staked key
#                        arrives later (keydrop) and --authorized-voter is only
#                        set if it is already present.
#   IDENTITY_FILE      — unstaked (spare) identity to install into KEY_DIR; the
#                        source file is shredded afterwards.
#   VOTE_ACCOUNT       — vote account PUBKEY; no vote-account keypair needed.
#   VOTE_OPTIMIZER_CONFIG — contents of ./mostly_confirmed_threshold for the
#                        FireBAM threshold045 build (e.g. "0.45 4 0 24"). The
#                        file is read relative to the unit's WorkingDirectory.
#   KEYDROP_AUTHORIZED_KEY — ssh public key allowed to upload keys through the
#                        SFTP-only chrooted "solana-keydrop" user; uploads land in
#                        a tmpfs, never on disk.
#   BAM_URL_OVERRIDE / BLOCK_ENGINE_URL_OVERRIDE / SHRED_RECEIVER_OVERRIDE
#   COMMISSION_BPS     — MEV commission (default 0)
#   DZ_MULTICAST       — "false" to drop the DoubleZero multicast shred receiver
#                        on hosts that are not on DoubleZero (default true)
#   TELEGRAM_BOT_TOKEN — optional Telegram bot token for sync alerts
#   TELEGRAM_CHAT_ID   — optional Telegram chat ID for sync alerts
#
# Requires: Ubuntu 22.04+ or Debian 11+, root/sudo
#############################################################################

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()    { echo -e "${GREEN}[INFO]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }
log_section() {
    echo -e "\n${BLUE}========================================${NC}"
    echo -e "${BLUE}$1${NC}"
    echo -e "${BLUE}========================================${NC}\n"
}

if [[ $EUID -ne 0 ]]; then
    log_error "This script must be run as root (use sudo)"
    exit 1
fi

#############################################################################
# CONFIGURATION — edit or override via env before running
#############################################################################

NEW_USER="${JITO_USER:-ubuntu}"
JITO_TAG="${1:?Usage: sudo bash jito-full-setup.sh <version> <network>  e.g. v3.1.9-jito mainnet}"
NETWORK="${2:-mainnet}"

# Official Jito-Foundation repo (override with JITO_REPO env var if needed)
JITO_REPO="${JITO_REPO:-https://github.com/jito-foundation/jito-solana.git}"
JITO_REPO_DIR="jito-solana"

# LTO build: slower (~30 min) but ~5-10% faster binary
ENABLE_LTO="${ENABLE_LTO:-false}"

FAST="${FAST:-false}"
AUTHORIZED_KEYS_FILE="${AUTHORIZED_KEYS_FILE:-}"
KEY_DIR="${KEY_DIR:-}"
IDENTITY_FILE="${IDENTITY_FILE:-}"
VOTE_ACCOUNT="${VOTE_ACCOUNT:-}"
VOTE_OPTIMIZER_CONFIG="${VOTE_OPTIMIZER_CONFIG:-}"
KEYDROP_AUTHORIZED_KEY="${KEYDROP_AUTHORIZED_KEY:-}"
DZ_MULTICAST="${DZ_MULTICAST:-true}"
if [ "$FAST" = "true" ]; then ACCOUNTS_FS="${ACCOUNTS_FS:-xfs}"; else ACCOUNTS_FS="${ACCOUNTS_FS:-ext4}"; fi

if [[ "$NETWORK" != "testnet" && "$NETWORK" != "mainnet" ]]; then
    log_error "NETWORK must be 'testnet' or 'mainnet', got: $NETWORK"
    exit 1
fi

log_info "Jito-Solana tag : $JITO_TAG"
log_info "Repo            : $JITO_REPO"
log_info "Network         : $NETWORK"
log_info "User            : $NEW_USER"

# --- SSH public keys ---
# Add your own SSH public key(s) here before running.
# Example: "ssh-ed25519 AAAA... user@host"
SSH_PUBLIC_KEYS=(
    # "ssh-ed25519 AAAA... your-key-here"
)

# Solana keypairs — paste your JSON key content to skip throwaway generation
# Example: STAKED_IDENTITY_KEY='[1,2,3,...,64]'
STAKED_IDENTITY_KEY="${STAKED_IDENTITY_KEY:-}"
SECONDARY_IDENTITY_KEY="${SECONDARY_IDENTITY_KEY:-}"
VOTE_ACCOUNT_KEY="${VOTE_ACCOUNT_KEY:-}"

# Optional SSH private key. The script derives and authorizes its public key,
# then shreds the private key by default.
SSH_PRIVATE_KEY="${SSH_PRIVATE_KEY:-}"
SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL="${SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL:-true}"

# --- Telegram alerts (optional) ---
# Set via env: export TELEGRAM_BOT_TOKEN=... TELEGRAM_CHAT_ID=...
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"

send_telegram() {
    local message="$1"
    if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            -d chat_id="${TELEGRAM_CHAT_ID}" \
            -d text="${message}" \
            -d parse_mode="HTML" > /dev/null 2>&1
    fi
}

# --- Network-specific config ---
if [ "$NETWORK" = "testnet" ]; then
    ENTRYPOINTS=(
        "entrypoint.testnet.solana.com:8001"
        "entrypoint2.testnet.solana.com:8001"
        "entrypoint3.testnet.solana.com:8001"
    )
    KNOWN_VALIDATORS=(
        "5D1fNXzvv5NjV1ysLjirC4WY92RNsVH18vjmcszZd8on"
        "dDzy5SR3AXdYWVqbDEkVFdvSPCtS9ihF5kJkHCtXoFs"
        "Ft5fbkqNa76vnsjYNwjDZUXoTWpP7VYm3mtsaQckQADN"
        "eoKpUABi59aT4rR9HGS3LcMecfut9x7zJyodWWP43YQ"
        "9QxCLckBiJc783jnMvXZubK4wH86Eqqvashtrwvcsgkv"
    )
    GENESIS_HASH="4uhcVJyU9pJkvQyS88uRDiswHXSCkY3zQawwpjk2NsNY"
    METRICS_DB="tds"
    METRICS_USER="testnet_write"
    METRICS_PASS="c4fa841aa918bf8274e3e2a44d77568d9861b3ea"
    BAM_REGION="${BAM_REGION:-dallas}"
    BAM_URL="http://${BAM_REGION}.testnet.bam.jito.wtf"
    BLOCK_ENGINE_URL="https://${BAM_REGION}.testnet.block-engine.jito.wtf"
    TIP_PAYMENT_PUBKEY="GJHtFqM9agxPmkeKjHny6qiRKrXZALvvFGiKf11QE7hy"
    TIP_DISTRIBUTION_PUBKEY="DzvGET57TAgEDxvm3ERUM4GNcsAJdqjDLCne9sdfY4wf"
    MERKLE_ROOT_AUTHORITY="7T4inmPmtNBX3MhLwJ9hFsSMnGJYYkKioVABSNTWVRuS"
    declare -A NTP_SERVERS=(
        ["dallas"]="ntp.dallas.jito.wtf"
        ["ny"]="ntp.dallas.jito.wtf"
        ["slc"]="ntp.slc.jito.wtf"
    )
    NTP_SERVER="${NTP_SERVERS[$BAM_REGION]:-ntp.dallas.jito.wtf}"
    declare -A SHRED_RECEIVERS=(
        ["dallas"]="141.98.218.12:1002"
        ["ny"]="64.130.35.224:1002"
        ["slc"]="64.130.53.8:1002"
    )
    SHRED_RECEIVER="${SHRED_RECEIVERS[$BAM_REGION]}"
    COMMISSION_BPS="${COMMISSION_BPS:-0}"
else
    ENTRYPOINTS=(
        "entrypoint.mainnet-beta.solana.com:8001"
        "entrypoint2.mainnet-beta.solana.com:8001"
        "entrypoint3.mainnet-beta.solana.com:8001"
        "entrypoint4.mainnet-beta.solana.com:8001"
        "entrypoint5.mainnet-beta.solana.com:8001"
    )
    KNOWN_VALIDATORS=(
        "7Np41oeYqPefeNQEHSv1UDhYrehxin3NStELsSKCT4K2"
        "GdnSyH3YtwcxFvQrVVJMm1JhTS4QVX7MFsX56uJLUfiZ"
        "DE1bawNcRJB9rVm3buyMVfr8mBEoyyu73NBovf2oXJsJ"
        "CakcnaRDHka2gXyfbEd2d3xsvkJkqsLw2akB3zsN1D2S"
    )
    GENESIS_HASH="5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d"
    METRICS_DB="mainnet-beta"
    METRICS_USER="mainnet-beta_write"
    METRICS_PASS="password"
    BAM_REGION="${BAM_REGION:-frankfurt}"
    BAM_URL="http://${BAM_REGION}.mainnet.bam.jito.wtf"
    BLOCK_ENGINE_URL="https://${BAM_REGION}.mainnet.block-engine.jito.wtf"
    TIP_PAYMENT_PUBKEY="T1pyyaTNZsKv2WcRAB8oVnk93mLJw2XzjtVYqCsaHqt"
    TIP_DISTRIBUTION_PUBKEY="4R3gSG8BpU4t19KYj8CfnbtRpnT8gtk4dvTHxVRwc2r7"
    MERKLE_ROOT_AUTHORITY="8F4jGUmxF36vQ6yabnsxX6AQVXdKBhs8kGSUuRKSg8Xt"
    declare -A NTP_SERVERS=(
        ["amsterdam"]="ntp.amsterdam.jito.wtf"
        ["dublin"]="ntp.dublin.jito.wtf"
        ["dallas"]="ntp.dallas.jito.wtf"
        ["frankfurt"]="ntp.frankfurt.jito.wtf"
        ["sqq"]="ntp.frankfurt.jito.wtf"
        ["london"]="ntp.london.jito.wtf"
        ["ny"]="ntp.dallas.jito.wtf"
        ["slc"]="ntp.slc.jito.wtf"
        ["singapore"]="ntp.singapore.jito.wtf"
        ["tokyo"]="ntp.tokyo.jito.wtf"
    )
    NTP_SERVER="${NTP_SERVERS[$BAM_REGION]:-ntp.frankfurt.jito.wtf}"
    declare -A SHRED_RECEIVERS=(
        ["amsterdam"]="74.118.140.240:1002"
        ["dublin"]="64.130.61.8:1002"
        ["dallas"]="141.98.218.12:1002"
        ["frankfurt"]="64.130.50.14:1002"
        ["sqq"]="64.130.50.14:1002"
        ["london"]="64.130.46.153:1002"
        ["ny"]="141.98.216.96:1002"
        ["slc"]="64.130.53.8:1002"
        ["singapore"]="202.8.11.224:1002"
        ["tokyo"]="202.8.9.160:1002"
    )
    SHRED_RECEIVER="${SHRED_RECEIVERS[$BAM_REGION]}"
    # sqq (Siauliai) has a BAM node but no block engine: sqq.mainnet.block-engine
    # does not resolve. Use Frankfurt's, like its NTP and shred receiver above.
    if [ "$BAM_REGION" = "sqq" ]; then
        BLOCK_ENGINE_URL="https://frankfurt.mainnet.block-engine.jito.wtf"
    fi
    COMMISSION_BPS="${COMMISSION_BPS:-0}"
fi

[ -n "${BAM_URL_OVERRIDE:-}" ]          && BAM_URL="$BAM_URL_OVERRIDE"
[ -n "${BLOCK_ENGINE_URL_OVERRIDE:-}" ] && BLOCK_ENGINE_URL="$BLOCK_ENGINE_URL_OVERRIDE"
[ -n "${SHRED_RECEIVER_OVERRIDE:-}" ]   && SHRED_RECEIVER="$SHRED_RECEIVER_OVERRIDE"

if [ -z "$SHRED_RECEIVER" ]; then
    log_error "Unknown BAM_REGION: $BAM_REGION"
    log_info "Valid regions: amsterdam, dublin, dallas, frankfurt, london, ny, slc, singapore, tokyo, sqq"
    exit 1
fi

HOME_DIR="/home/$NEW_USER"
SOLANA_DIR="$HOME_DIR/solana"
JITO_DIR="$HOME_DIR/$JITO_REPO_DIR"
BIN_DIR="$JITO_DIR/bin"

#############################################################################
# STEP 1: System Update + Disable apt auto-updates
#############################################################################

log_section "STEP 1: System Update"

export DEBIAN_FRONTEND=noninteractive
if [ "$FAST" = "true" ]; then
    # A full upgrade costs minutes and may pull a kernel we would not reboot into.
    apt-get update -qq
else
    apt update && apt upgrade -y
fi

systemctl disable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
systemctl disable --now apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
systemctl mask apt-daily.service apt-daily.timer apt-daily-upgrade.service apt-daily-upgrade.timer 2>/dev/null || true
systemctl disable --now unattended-upgrades 2>/dev/null || true
systemctl mask unattended-upgrades 2>/dev/null || true

if [ -f /etc/apt/apt.conf.d/20auto-upgrades ]; then
    sed -i 's/^APT::Periodic::Update-Package-Lists.*/APT::Periodic::Update-Package-Lists "0";/' /etc/apt/apt.conf.d/20auto-upgrades
    sed -i 's/^APT::Periodic::Unattended-Upgrade.*/APT::Periodic::Unattended-Upgrade "0";/' /etc/apt/apt.conf.d/20auto-upgrades
fi

log_info "apt auto-updates disabled"

#############################################################################
# STEP 2: Create User with SSH Access
#############################################################################

log_section "STEP 2: Creating User '$NEW_USER'"

if id "$NEW_USER" &>/dev/null; then
    log_info "User $NEW_USER already exists"
else
    adduser "$NEW_USER" --disabled-password --gecos "" -q
fi

mkdir -p "$HOME_DIR/.ssh"

for key in "${SSH_PUBLIC_KEYS[@]}"; do
    if ! grep -qF "$key" "$HOME_DIR/.ssh/authorized_keys" 2>/dev/null; then
        echo "$key" >> "$HOME_DIR/.ssh/authorized_keys"
    fi
done

if [ -n "$AUTHORIZED_KEYS_FILE" ]; then
    [ -r "$AUTHORIZED_KEYS_FILE" ] || { log_error "AUTHORIZED_KEYS_FILE not readable: $AUTHORIZED_KEYS_FILE"; exit 1; }
    # Append and dedupe, never overwrite: the provisioning key we are riding in
    # on has to survive.
    for u_home in /root "$HOME_DIR"; do
        mkdir -p "$u_home/.ssh"; touch "$u_home/.ssh/authorized_keys"
        cat "$u_home/.ssh/authorized_keys" "$AUTHORIZED_KEYS_FILE" | grep -E '^(ssh-|ecdsa-)' | sort -u \
            > "$u_home/.ssh/authorized_keys.new"
        mv "$u_home/.ssh/authorized_keys.new" "$u_home/.ssh/authorized_keys"
        chmod 700 "$u_home/.ssh"; chmod 600 "$u_home/.ssh/authorized_keys"
    done
    log_info "Installed $(grep -cE '^(ssh-|ecdsa-)' "$AUTHORIZED_KEYS_FILE") operator key(s) for root and $NEW_USER"
fi

printf '%s\n' \
    "Host *" \
    "  ControlMaster auto" \
    "  ControlPath ~/.ssh/cm_socket_%r@%h:%p" \
    "  ControlPersist 10m" \
    > "$HOME_DIR/.ssh/config"

chmod 600 "$HOME_DIR/.ssh/config"
chown -R "$NEW_USER:$NEW_USER" "$HOME_DIR/.ssh"
chmod 700 "$HOME_DIR/.ssh"
chmod 600 "$HOME_DIR/.ssh/authorized_keys"

if [ -n "$SSH_PRIVATE_KEY" ]; then
    log_info "Writing provided SSH private key"
    printf '%s\n' "$SSH_PRIVATE_KEY" > "$HOME_DIR/.ssh/id_ed25519"
    chmod 600 "$HOME_DIR/.ssh/id_ed25519"
    ssh-keygen -y -f "$HOME_DIR/.ssh/id_ed25519" > "$HOME_DIR/.ssh/id_ed25519.pub"
    chmod 644 "$HOME_DIR/.ssh/id_ed25519.pub"
    PUB_KEY=$(cat "$HOME_DIR/.ssh/id_ed25519.pub")
    if ! grep -qF "$PUB_KEY" "$HOME_DIR/.ssh/authorized_keys" 2>/dev/null; then
        echo "$PUB_KEY" >> "$HOME_DIR/.ssh/authorized_keys"
    fi
    chown "$NEW_USER:$NEW_USER" "$HOME_DIR/.ssh/id_ed25519" "$HOME_DIR/.ssh/id_ed25519.pub"
    log_info "SSH public key derived and authorized"

    if [ "$SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL" = "true" ]; then
        log_info "Shredding SSH private key after deriving public key"
        if command -v shred >/dev/null 2>&1; then
            shred -u "$HOME_DIR/.ssh/id_ed25519"
        else
            rm -f "$HOME_DIR/.ssh/id_ed25519"
            log_warn "shred command not found; removed SSH private key without secure overwrite"
        fi
    else
        log_warn "SSH private key left on disk because SSH_PRIVATE_KEY_SHRED_AFTER_INSTALL=false"
    fi
fi

if ! grep -q "^$NEW_USER ALL=(ALL) NOPASSWD:ALL" /etc/sudoers; then
    echo "$NEW_USER ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers
fi

#############################################################################
# STEP 3: SSH Hardening
#############################################################################

log_section "STEP 3: SSH Hardening"

if grep -qE '^(ssh-|ecdsa-)' "$HOME_DIR/.ssh/authorized_keys" 2>/dev/null; then
    sed -i 's|^PermitRootLogin.*|PermitRootLogin no|'                               /etc/ssh/sshd_config
else
    # Disabling root login with no key for the validator user would lock the
    # host. Leave root login alone and say so.
    log_warn "$NEW_USER has no authorized ssh key -- NOT disabling root login"
fi
sed -i 's|^ChallengeResponseAuthentication.*|ChallengeResponseAuthentication no|'   /etc/ssh/sshd_config
sed -i 's|^#\?PasswordAuthentication.*|PasswordAuthentication no|'                  /etc/ssh/sshd_config
sed -i 's|^#\?PermitEmptyPasswords.*|PermitEmptyPasswords no|'                      /etc/ssh/sshd_config
sed -i 's|^#\?PubkeyAuthentication.*|PubkeyAuthentication yes|'                     /etc/ssh/sshd_config

rm -f /etc/ssh/sshd_config.d/*
systemctl restart ssh

#############################################################################
# STEP 4: Install Fail2Ban
#############################################################################

log_section "STEP 4: Installing Fail2Ban"

apt install -y fail2ban
cp /etc/fail2ban/jail.conf /etc/fail2ban/jail.local
systemctl start fail2ban
systemctl enable fail2ban

#############################################################################
# STEP 5: Install System Dependencies
#############################################################################

log_section "STEP 5: Installing System Dependencies"

if [ -n "${JITO_PREBUILT:-}" ]; then
    # Nothing is compiled here, so no toolchain: runtime tools only.
    apt-get install -y curl wget ufw chrony numactl ethtool zstd libcap2-bin
else
apt-get install -y \
    libssl-dev libudev-dev pkg-config zlib1g-dev llvm clang cmake make \
    libprotobuf-dev protobuf-compiler lld libclang-dev llvm-dev \
    build-essential git curl wget ufw chrony numactl ethtool zstd libcap2-bin
fi

#############################################################################
# STEP 6: Install Rust
#############################################################################

log_section "STEP 6: Installing Rust"

if [ -n "${JITO_PREBUILT:-}" ]; then
    log_info "JITO_PREBUILT set — skipping Rust, nothing will be compiled"
else
sudo -u "$NEW_USER" bash -c '
if [ ! -d "$HOME/.cargo" ]; then
    curl https://sh.rustup.rs -sSf | sh -s -- -y
fi
source "$HOME/.cargo/env"
rustup update
rustup default stable
rustup component add rustfmt
'
fi

#############################################################################
# STEP 7: Setup NTP with Chrony
#############################################################################

log_section "STEP 7: Configuring Chrony NTP"

systemctl stop ntp 2>/dev/null || true
systemctl disable ntp 2>/dev/null || true
apt remove -y ntp 2>/dev/null || true

printf '%s\n' \
    "server ${NTP_SERVER} iburst" \
    "confdir /etc/chrony/conf.d" \
    "sourcedir /etc/chrony/sources.d" \
    "keyfile /etc/chrony/chrony.keys" \
    "driftfile /var/lib/chrony/chrony.drift" \
    "ntsdumpdir /var/lib/chrony" \
    "logdir /var/log/chrony" \
    "maxupdateskew 100.0" \
    "rtcsync" \
    "makestep 1 3" \
    "leapsectz right/UTC" \
    > /etc/chrony/chrony.conf

systemctl daemon-reload
systemctl enable chrony
systemctl restart chrony

#############################################################################
# STEP 8: Detect Hardware & Setup Disks
# Strategy: accounts → largest NVMe (ext4), ledger → second NVMe (xfs),
#           keys → tmpfs ramdisk
#############################################################################

log_section "STEP 8: Disk Setup"

TOTAL_RAM_GB=$(free -g | awk '/^Mem:/{print $2}')
NUM_CPUS=$(nproc)
NUM_CORES=$(lscpu | awk '/^Core\(s\) per socket:/{print $4}')
NUM_SOCKETS=$(lscpu | awk '/^Socket\(s\):/{print $2}')
PHYSICAL_CORES=$((NUM_CORES * NUM_SOCKETS))
NUM_NUMA=$(lscpu | awk '/^NUMA node\(s\):/{print $2}' | tr -cd '0-9')
if [ -z "$NUM_NUMA" ] || [ "$NUM_NUMA" -eq 0 ] 2>/dev/null; then
    NUM_NUMA=$(numactl --hardware 2>/dev/null | awk '/^available:/{print $2}' | tr -cd '0-9')
fi
NUM_NUMA="${NUM_NUMA:-1}"

log_info "Total RAM: ${TOTAL_RAM_GB}GB"
log_info "CPUs: $NUM_CPUS (${PHYSICAL_CORES} physical cores, ${NUM_SOCKETS} socket(s), ${NUM_NUMA} NUMA node(s))"

swapoff -a
sed -i '/swap/d' /etc/fstab

SYSTEM_DISK=$(df / | tail -1 | awk '{print $1}' | sed 's/[0-9]*$//' | sed 's/p$//')
log_info "System disk: $SYSTEM_DISK"

umount /mnt/accounts 2>/dev/null || true
umount /mnt/ledger   2>/dev/null || true
umount /mnt/ramdisk  2>/dev/null || true

# Find all non-system NVMe disks, sorted by size (largest first)
NVME_DISKS=()
NVME_SIZES=()
for disk in /dev/nvme*n1; do
    [ -b "$disk" ] || continue
    if [[ "$SYSTEM_DISK" == *"$(basename "$disk")"* ]] || [[ "$disk" == *"$SYSTEM_DISK"* ]]; then
        continue
    fi
    SIZE=$(lsblk -bno SIZE "$disk" 2>/dev/null | head -1)
    [ -z "$SIZE" ] && continue
    NVME_DISKS+=("$disk")
    NVME_SIZES+=("$SIZE")
done

# Bubble-sort by size descending
for ((i=0; i<${#NVME_DISKS[@]}; i++)); do
    for ((j=i+1; j<${#NVME_DISKS[@]}; j++)); do
        if [ "${NVME_SIZES[$j]}" -gt "${NVME_SIZES[$i]}" ]; then
            tmp="${NVME_DISKS[$i]}"; NVME_DISKS[$i]="${NVME_DISKS[$j]}"; NVME_DISKS[$j]="$tmp"
            tmp="${NVME_SIZES[$i]}"; NVME_SIZES[$i]="${NVME_SIZES[$j]}"; NVME_SIZES[$j]="$tmp"
        fi
    done
done

log_info "Found ${#NVME_DISKS[@]} non-system NVMe disk(s)"
for ((i=0; i<${#NVME_DISKS[@]}; i++)); do
    log_info "  ${NVME_DISKS[$i]} — $(numfmt --to=iec "${NVME_SIZES[$i]}")"
done

mkdir -p /mnt/accounts /mnt/ledger /mnt/snapshots /mnt/ramdisk

ACCOUNTS_DISK="${NVME_DISKS[0]:-}"
LEDGER_DISK="${NVME_DISKS[1]:-}"

format_and_mount() {
    local disk="$1" mount="$2" fstype="$3"
    umount "$disk" 2>/dev/null || true
    CURRENT_FS=$(blkid -o value -s TYPE "$disk" 2>/dev/null || echo "")
    if [ "$fstype" = "ext4" ]; then
        if [ "$CURRENT_FS" != "ext4" ]; then
            log_info "Formatting $disk as ext4 → $mount"
            mkfs.ext4 -F -E lazy_itable_init=0,lazy_journal_init=0 "$disk"
            sleep 2
        else
            log_info "$disk already ext4, skipping format"
        fi
        mount -o noatime,nodiratime,data=writeback "$disk" "$mount"
    else
        if [ "$CURRENT_FS" != "xfs" ]; then
            log_info "Formatting $disk as XFS → $mount"
            mkfs.xfs -f "$disk"
            sleep 2
        else
            log_info "$disk already XFS, skipping format"
        fi
        mount -o noatime,nodiratime "$disk" "$mount"
    fi
    chown -R "$NEW_USER:$NEW_USER" "$mount"
}

ACCOUNTS_UUID=""
LEDGER_UUID=""

if [ -n "$ACCOUNTS_DISK" ]; then
    log_info "Accounts disk: $ACCOUNTS_DISK → /mnt/accounts"
    format_and_mount "$ACCOUNTS_DISK" /mnt/accounts "$ACCOUNTS_FS"
    ACCOUNTS_UUID=$(blkid -s UUID -o value "$ACCOUNTS_DISK")
else
    log_error "No NVMe disk found for accounts!"
    lsblk -f
    exit 1
fi

if [ -n "$LEDGER_DISK" ]; then
    log_info "Ledger disk: $LEDGER_DISK → /mnt/ledger"
    format_and_mount "$LEDGER_DISK" /mnt/ledger xfs
    LEDGER_UUID=$(blkid -s UUID -o value "$LEDGER_DISK")
else
    log_warn "No second NVMe for ledger — using root filesystem"
fi

chown -R "$NEW_USER:$NEW_USER" /mnt/snapshots

# Small ramdisk for keys only. Owned by the validator user and NOT sticky or
# world-writable: with fs.protected_symlinks=1 a sticky 1777 tmpfs refuses to
# follow a symlink whose owner differs from the directory's -- the
# secondary-identity.json EACCES that has broken this pair's restarts before.
NEW_UID=$(id -u "$NEW_USER"); NEW_GID=$(id -g "$NEW_USER")
mount -t tmpfs -o "size=1G,mode=0700,uid=${NEW_UID},gid=${NEW_GID},nodev,nosuid,noexec" tmpfs /mnt/ramdisk

# Update fstab
cp /etc/fstab "/etc/fstab.backup.$(date +%s)"
sed -i '/# Jito-Solana Validator Disks/,/^$/d' /etc/fstab

printf '\n# Jito-Solana Validator Disks\n' >> /etc/fstab
printf 'UUID=%s  /mnt/accounts  %s  %s  0  2\n' "$ACCOUNTS_UUID" "$ACCOUNTS_FS" \
    "$([ "$ACCOUNTS_FS" = ext4 ] && echo noatime,nodiratime,data=writeback || echo noatime,nodiratime)" >> /etc/fstab
if [ -n "$LEDGER_UUID" ]; then
    printf 'UUID=%s  /mnt/ledger  xfs  noatime,nodiratime  0  2\n' "$LEDGER_UUID" >> /etc/fstab
fi
printf 'tmpfs  /mnt/ramdisk  tmpfs  nodev,nosuid,noexec,nodiratime,size=1G,mode=0700,uid=%s,gid=%s  0  0\n' "$NEW_UID" "$NEW_GID" >> /etc/fstab

log_info "Disk setup complete"

#############################################################################
# STEP 9: Kernel cmdline (GRUB)
# No PoH core isolation: since Alpenglow (mainnet 2026-10-21) agave does not
# start PohService, so isolcpus/nohz_full and PoH pinning only waste a core.
#############################################################################

log_section "STEP 9: Kernel cmdline"

if [ "$FAST" = "true" ]; then
    log_info "FAST: leaving GRUB untouched (needs a reboot)"
else
    GRUB_LINE="quiet amd_pstate=passive nvme_core.default_ps_max_latency_us=0"
    sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"${GRUB_LINE}\"|" /etc/default/grub
    update-grub
    log_info "GRUB updated (no core isolation) — takes effect after reboot"
fi

#############################################################################
# STEP 10: System Tuning (sysctl, limits, CPU governor)
#############################################################################

log_section "STEP 10: System Tuning"

cat > /etc/systemd/system/validator-tuning.service << 'TUNINGSVC'
[Unit]
Description=Validator Linux tuning
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c '\
echo performance | tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null || true; \
echo never > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true; \
echo 0 > /sys/kernel/mm/ksm/run 2>/dev/null || true; \
echo 0 > /proc/sys/kernel/numa_balancing 2>/dev/null || true'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
TUNINGSVC

systemctl daemon-reload
systemctl enable validator-tuning.service
systemctl start validator-tuning.service

cat > /etc/sysctl.d/21-solana-validator.conf << 'SYSCTL'
# TCP buffers
net.ipv4.tcp_rmem=10240 87380 12582912
net.ipv4.tcp_wmem=10240 87380 12582912

# UDP buffers
net.core.rmem_default=134217728
net.core.rmem_max=134217728
net.core.wmem_default=134217728
net.core.wmem_max=134217728

# TCP optimization
net.ipv4.tcp_congestion_control=westwood
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_timestamps=0
net.ipv4.tcp_sack=1
net.ipv4.tcp_low_latency=1
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_no_metrics_save=1
net.ipv4.tcp_moderate_rcvbuf=1
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_window_scaling=1
net.core.netdev_max_backlog=250000
net.core.default_qdisc=fq

# Kernel
kernel.timer_migration=0
kernel.hung_task_timeout_secs=30
kernel.pid_max=49152

# Virtual memory
vm.swappiness=0
vm.max_map_count=2000000
vm.stat_interval=10
vm.dirty_ratio=40
vm.dirty_background_ratio=10
vm.min_free_kbytes=3000000
vm.dirty_expire_centisecs=36000
vm.dirty_writeback_centisecs=3000
vm.dirtytime_expire_seconds=43200

# File descriptors
fs.nr_open=2000000
SYSCTL

sysctl -p /etc/sysctl.d/21-solana-validator.conf

grep -q "DefaultLimitNOFILE=2000000" /etc/systemd/system.conf || \
    echo "DefaultLimitNOFILE=2000000" >> /etc/systemd/system.conf
systemctl daemon-reexec

cat > /etc/security/limits.d/90-solana-nofiles.conf << 'LIMITS'
* - nofile 2000000
LIMITS

log_info "System tuning applied"

#############################################################################
# STEP 11: Configure Firewall (UFW)
# Includes DoubleZero IBRL + Multicast rules
#############################################################################

log_section "STEP 11: Configuring UFW Firewall"

ufw --force reset
ufw default deny incoming
ufw default allow outgoing

ufw limit 22/tcp                                                         comment 'SSH'
ufw allow 8000:8050/tcp                                                  comment 'Validator TCP'
ufw allow 8000:8050/udp                                                  comment 'Validator UDP'
ufw allow 8001                                                           comment 'Gossip'
ufw allow 8003/udp                                                       comment 'QUIC TPU'

# DoubleZero IBRL (GRE tunnel + BGP) + Multicast
ufw allow proto gre from any to any                                      comment 'GRE in (DoubleZero)'
ufw allow out on any to any proto gre                                    comment 'GRE out (DoubleZero)'
ufw allow in  on doublezero0 from 169.254.0.0/16 to 169.254.0.0/16 port 179 proto tcp comment 'BGP in DZ'
ufw allow out on doublezero0 from 169.254.0.0/16 to 169.254.0.0/16 port 179 proto tcp comment 'BGP out DZ'
ufw allow in  on doublezero0 to any port 44880 proto udp                 comment 'DZ routing in'
ufw allow out on doublezero0 to any port 44880 proto udp                 comment 'DZ routing out'

ufw --force enable

#############################################################################
# STEP 12: Configure Logrotate
#############################################################################

log_section "STEP 12: Configuring Logrotate"

mkdir -p "$SOLANA_DIR"
chown -R "$NEW_USER:$NEW_USER" "$SOLANA_DIR"

printf '%s\n' \
    "${SOLANA_DIR}/solana.log {" \
    "  rotate 7" \
    "  daily" \
    "  missingok" \
    "  notifempty" \
    "  copytruncate" \
    "  create 0644 ${NEW_USER} ${NEW_USER}" \
    "}" \
    > /etc/logrotate.d/solana.logrotate

#############################################################################
# STEP 13: Setup Keypairs
# Placeholder keys are generated for initial sync only.
# Replace with your actual keypairs before activating stake!
#############################################################################

log_section "STEP 13: Setting up Keypairs"

mkdir -p "$HOME_DIR/keys" "$SOLANA_DIR"

if [ -n "$KEY_DIR" ]; then
    # Keys live only in tmpfs. Nothing is generated and nothing staked is
    # written anywhere: the staked identity arrives through the keydrop right
    # before a swap, and the vote account is passed by pubkey.
    mountpoint -q "$KEY_DIR" || { log_error "KEY_DIR $KEY_DIR is not a mounted tmpfs"; exit 1; }
    if [ -n "$IDENTITY_FILE" ]; then
        [ -r "$IDENTITY_FILE" ] || { log_error "IDENTITY_FILE not readable: $IDENTITY_FILE"; exit 1; }
        install -m 600 -o "$NEW_USER" -g "$NEW_USER" "$IDENTITY_FILE" "$KEY_DIR/secondary-unstaked-identity.json"
        shred -u "$IDENTITY_FILE" 2>/dev/null || rm -f "$IDENTITY_FILE"
    fi
    [ -s "$KEY_DIR/secondary-unstaked-identity.json" ] || {
        log_error "no unstaked identity in $KEY_DIR -- pass IDENTITY_FILE"; exit 1; }
    ln -sfn secondary-unstaked-identity.json "$KEY_DIR/secondary-identity.json"
    chown -h "$NEW_USER:$NEW_USER" "$KEY_DIR/secondary-identity.json"
    [ -n "$VOTE_ACCOUNT" ] || [ -f "$KEY_DIR/vote-account-keypair.json" ] || {
        log_error "KEY_DIR mode needs VOTE_ACCOUNT=<pubkey>"; exit 1; }
    log_info "Keys: tmpfs only ($KEY_DIR), identity = unstaked spare"
elif [ -n "$STAKED_IDENTITY_KEY" ] && [ -n "$SECONDARY_IDENTITY_KEY" ] && [ -n "$VOTE_ACCOUNT_KEY" ]; then
    log_info "Writing provided keypairs to $SOLANA_DIR/"
    printf '%s' "$STAKED_IDENTITY_KEY" > "$SOLANA_DIR/staked-identity.json"
    printf '%s' "$SECONDARY_IDENTITY_KEY" > "$SOLANA_DIR/secondary-unstaked-identity.json"
    printf '%s' "$VOTE_ACCOUNT_KEY" > "$SOLANA_DIR/vote-account-keypair.json"
elif [ -f "$SOLANA_DIR/secondary-unstaked-identity.json" ]; then
    log_info "Keypairs already exist in $SOLANA_DIR, skipping generation"
else
    log_warn "Generating placeholder keypairs — replace with your real keys before activating!"

    sudo -u "$NEW_USER" bash -c '
        export PATH="$HOME/.local/share/solana/install/active_release/bin:$PATH"
        if command -v solana-keygen &>/dev/null; then
            solana-keygen new --no-bip39-passphrase -s -o '"${SOLANA_DIR}"'/staked-identity.json
            solana-keygen new --no-bip39-passphrase -s -o '"${SOLANA_DIR}"'/secondary-unstaked-identity.json
            solana-keygen new --no-bip39-passphrase -s -o '"${SOLANA_DIR}"'/vote-account-keypair.json
        fi
    '
fi

if [ -z "$KEY_DIR" ]; then
    ln -sf "$SOLANA_DIR/secondary-unstaked-identity.json" "$SOLANA_DIR/secondary-identity.json"
    chmod 600 "$SOLANA_DIR"/*.json 2>/dev/null || true
fi
chown -R "$NEW_USER:$NEW_USER" "$HOME_DIR/keys" "$SOLANA_DIR"

#############################################################################
# STEP 13b: Keydrop -- SFTP-only, chrooted, uploads land in tmpfs
#############################################################################

if [ -n "$KEYDROP_AUTHORIZED_KEY" ]; then
    log_section "STEP 13b: Keydrop channel"
    KD_USER=solana-keydrop; KD_ROOT=/var/lib/solana-keydrop
    id "$KD_USER" &>/dev/null || useradd --system --home-dir "$KD_ROOT" --shell /usr/sbin/nologin \
        --comment "Solana keydrop SFTP-only user" "$KD_USER"
    install -d -o root -g root -m 755 "$KD_ROOT"
    install -d -m 700 "$KD_ROOT/incoming"
    # The upload directory is RAM: a key pushed here never touches a disk.
    mountpoint -q "$KD_ROOT/incoming" || mount -t tmpfs \
        -o "size=16M,mode=0700,uid=$(id -u $KD_USER),gid=$(id -g $KD_USER),nodev,nosuid,noexec" tmpfs "$KD_ROOT/incoming"
    install -d -m 755 /etc/ssh/authorized_keys
    printf '%s\n' "$KEYDROP_AUTHORIZED_KEY" > "/etc/ssh/authorized_keys/$KD_USER"
    chmod 644 "/etc/ssh/authorized_keys/$KD_USER"
    cat > /etc/ssh/sshd_config.d/90-solana-keydrop.conf << 'KDCONF'
# Restricts validator key upload to an SFTP-only chroot user.
Match User solana-keydrop
    AuthorizedKeysFile /etc/ssh/authorized_keys/%u
    ChrootDirectory /var/lib/solana-keydrop
    ForceCommand internal-sftp -d /incoming
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PubkeyAuthentication yes
    PermitTTY no
    AllowTcpForwarding no
    X11Forwarding no
    AllowAgentForwarding no
    PermitTunnel no
KDCONF
    sshd -t && systemctl reload ssh
    # Moves uploaded keys into KEY_DIR with the right owner and mode.
    cat > /usr/local/sbin/stage-keydrop << STAGE
#!/bin/bash
set -euo pipefail
src=$KD_ROOT/incoming; dst=${KEY_DIR:-/mnt/ramdisk}
shopt -s nullglob
n=0
for f in "\$src"/*.json; do
    install -m 600 -o $NEW_USER -g $NEW_USER "\$f" "\$dst/\$(basename "\$f")"
    rm -f "\$f"; n=\$((n+1))
    echo "staged \$(basename "\$f")"
done
[ "\$n" -gt 0 ] || { echo "nothing in \$src" >&2; exit 1; }
STAGE
    chmod 700 /usr/local/sbin/stage-keydrop
    log_info "Keydrop ready: sftp $KD_USER@<host> -> $KD_ROOT/incoming (tmpfs); then: sudo stage-keydrop"
fi

#############################################################################
# STEP 14: Build Jito-Solana
#############################################################################

if [ -n "${JITO_PREBUILT:-}" ]; then
    log_section "STEP 14: Installing prebuilt Jito-Solana ($JITO_PREBUILT)"
    [ -r "$JITO_PREBUILT" ] || { log_error "JITO_PREBUILT not readable: $JITO_PREBUILT"; exit 1; }
    mkdir -p "$BIN_DIR"
    case "$JITO_PREBUILT" in
        *.zst) tar -C "$BIN_DIR" --use-compress-program=unzstd -xf "$JITO_PREBUILT" ;;
        *)     tar -C "$BIN_DIR" -xf "$JITO_PREBUILT" ;;
    esac || { log_error "unpack failed"; exit 1; }
    chown -R "$NEW_USER:$NEW_USER" "$JITO_DIR"
    # Falls through to the same verification the build path uses, so a truncated
    # or wrong-arch tarball fails here rather than at first start.
else

log_section "STEP 14: Building Jito-Solana ($JITO_TAG, LTO=$ENABLE_LTO)"

if [ "$ENABLE_LTO" = "true" ]; then
    log_info "LTO build enabled — this will take 20-30 minutes"
    LTO_SETUP='
if ! grep -q "profile.release-with-lto" Cargo.toml; then
    printf "\n[profile.release-with-lto]\ninherits = \"release\"\nlto = \"fat\"\ncodegen-units = 1\n" >> Cargo.toml
fi
if ! grep -q "release-with-lto" scripts/cargo-install-all.sh; then
    sed -i "/--release)/a\\    elif [[ \$1 = --release-with-lto ]]; then\n      buildProfileArg=\x27--profile release-with-lto\x27\n      buildProfile=\x27release-with-lto\x27\n      shift" scripts/cargo-install-all.sh
fi
'
    LTO_FLAGS='export RUSTFLAGS="-Clink-arg=-fuse-ld=lld -Ctarget-cpu=native"'
    LTO_ARG="--release-with-lto"
else
    LTO_SETUP=""
    LTO_FLAGS=""
    LTO_ARG=""
fi

sudo -u "$NEW_USER" bash -c "
set -e
source \"\$HOME/.cargo/env\"
cd ~

if [ -d ${JITO_REPO_DIR} ]; then
    cd ${JITO_REPO_DIR}
    git fetch --all --tags
else
    git clone ${JITO_REPO} ${JITO_REPO_DIR}
    cd ${JITO_REPO_DIR}
fi

git checkout ${JITO_TAG}
git submodule update --init --recursive

${LTO_SETUP}
${LTO_FLAGS}

CI_COMMIT=${JITO_TAG} scripts/cargo-install-all.sh ${LTO_ARG} --validator-only \"\$HOME/${JITO_REPO_DIR}\"
"

fi

if [ ! -f "$BIN_DIR/agave-validator" ]; then
    log_error "No agave-validator at $BIN_DIR — build or unpack failed"
    exit 1
fi

log_info "Build successful:"
ls -lh "$BIN_DIR/agave-validator"
"$BIN_DIR/agave-validator" --version

# Agave 4.4.2 turns XDP on by default and refuses to start without these
# (restart loop "capabilities ... have not been permitted"). Harmless if XDP is off.
setcap cap_net_raw,cap_net_admin,cap_bpf,cap_perfmon=p "$BIN_DIR/agave-validator" \
    || { log_error "setcap on agave-validator failed"; exit 1; }

#############################################################################
# STEP 15: Compute Thread Counts + Detect XDP Capability
#############################################################################

log_section "STEP 15: Computing optimal thread configuration"

if [ "$PHYSICAL_CORES" -ge 24 ]; then
    BLOCK_PRODUCTION_WORKERS=6
    UNIFIED_SCHEDULER_THREADS=12
    REPLAY_TX_THREADS=16
    TVU_RECEIVE_THREADS=4
    TVU_SIGVERIFY_THREADS=16
    TPU_VOTE_RECEIVE_THREADS=4
    ACCOUNTS_DB_CACHE_MB=4096
elif [ "$PHYSICAL_CORES" -ge 16 ]; then
    BLOCK_PRODUCTION_WORKERS=4
    UNIFIED_SCHEDULER_THREADS=8
    REPLAY_TX_THREADS=12
    TVU_RECEIVE_THREADS=3
    TVU_SIGVERIFY_THREADS=10
    TPU_VOTE_RECEIVE_THREADS=3
    ACCOUNTS_DB_CACHE_MB=2048
elif [ "$PHYSICAL_CORES" -ge 8 ]; then
    BLOCK_PRODUCTION_WORKERS=4
    UNIFIED_SCHEDULER_THREADS=4
    REPLAY_TX_THREADS=8
    TVU_RECEIVE_THREADS=2
    TVU_SIGVERIFY_THREADS=6
    TPU_VOTE_RECEIVE_THREADS=2
    ACCOUNTS_DB_CACHE_MB=1024
else
    BLOCK_PRODUCTION_WORKERS=4
    UNIFIED_SCHEDULER_THREADS=4
    REPLAY_TX_THREADS=4
    TVU_RECEIVE_THREADS=2
    TVU_SIGVERIFY_THREADS=3
    TPU_VOTE_RECEIVE_THREADS=1
    ACCOUNTS_DB_CACHE_MB=512
fi

TOTAL_RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
if   [ "$TOTAL_RAM_MB" -ge 393216 ]; then ACCOUNTS_DB_CACHE_MB=32768
elif [ "$TOTAL_RAM_MB" -ge 262144 ]; then ACCOUNTS_DB_CACHE_MB=16384
elif [ "$TOTAL_RAM_MB" -ge 131072 ]; then ACCOUNTS_DB_CACHE_MB=8192
fi

log_info "Block production workers  : $BLOCK_PRODUCTION_WORKERS"
log_info "Unified scheduler threads : $UNIFIED_SCHEDULER_THREADS"
log_info "Replay TX threads         : $REPLAY_TX_THREADS"
log_info "TVU sigverify threads     : $TVU_SIGVERIFY_THREADS"
log_info "Accounts DB cache         : ${ACCOUNTS_DB_CACHE_MB}MB"

# --- XDP retransmit detection ---
# SFDP requires XDP on mainnet-beta since epoch 988.
# Reference: https://www.anza.xyz/blog/agave-xdp-setup-guide
XDP_FLAGS=""
XDP_IFACE=$(ip route show default | awk '/default/ {print $5}' | head -1)
XDP_SUPPORTED_DRIVERS="mlx5_core|mlx5|i40e|ice|ixgbe|ena|bnxt_en|igb"
# Zero-copy: kernel >= 6.8 required; igb needs >= 6.14; bnxt_en and ice must NOT use it.
XDP_ZC_EXCLUDED_DRIVERS="bnxt_en|ice"

# Agave >= 4.0 renamed the XDP flags; detect what the built binary actually supports.
if "$BIN_DIR/agave-validator" --help 2>/dev/null | grep -q -- '--xdp-interface'; then
    XDP_ARG_CORES="--xdp-cpu-cores"
    XDP_ARG_IFACE="--xdp-interface"
    XDP_ARG_ZC="--xdp-zero-copy"
else
    XDP_ARG_CORES="--experimental-retransmit-xdp-cpu-cores"
    XDP_ARG_IFACE="--experimental-retransmit-xdp-interface"
    XDP_ARG_ZC="--experimental-retransmit-xdp-zero-copy"
fi

if [ -n "$XDP_IFACE" ]; then
    NIC_DRIVER=$(ethtool -i "$XDP_IFACE" 2>/dev/null | awk '/^driver:/{print $2}')

    # XDP cannot attach to a bond; use the active (or first) physical member instead.
    if [ "$NIC_DRIVER" = "bonding" ]; then
        BOND_MEMBER=$(cat "/sys/class/net/${XDP_IFACE}/bonding/active_slave" 2>/dev/null)
        [ -n "$BOND_MEMBER" ] || BOND_MEMBER=$(awk '{print $1}' "/sys/class/net/${XDP_IFACE}/bonding/slaves" 2>/dev/null)
        if [ -n "$BOND_MEMBER" ]; then
            log_info "Bonded interface ${XDP_IFACE} — using member ${BOND_MEMBER} for XDP"
            XDP_IFACE="$BOND_MEMBER"
            NIC_DRIVER=$(ethtool -i "$XDP_IFACE" 2>/dev/null | awk '/^driver:/{print $2}')
        else
            log_warn "Bonded interface ${XDP_IFACE} has no readable members, skipping XDP"
            NIC_DRIVER=""
        fi
    fi

    NIC_NUMA=$(cat "/sys/class/net/${XDP_IFACE}/device/numa_node" 2>/dev/null || echo "-1")
    log_info "XDP NIC: $XDP_IFACE  driver: ${NIC_DRIVER:-none}  NUMA: $NIC_NUMA"

    if [ -n "$NIC_DRIVER" ] && echo "$NIC_DRIVER" | grep -qxE "(${XDP_SUPPORTED_DRIVERS})"; then
        if [ "$PHYSICAL_CORES" -ge 16 ] && [ "$NIC_NUMA" != "-1" ]; then
            NUMA_CPUS=$(lscpu -p=cpu,node 2>/dev/null | grep -v '^#' | awk -F, -v node="$NIC_NUMA" '$2==node {print $1}')
            XDP_CORES=()
            for c in $NUMA_CPUS; do
                [ "$c" -le 1 ] && continue
                [ "${#XDP_CORES[@]}" -ge 4 ] && break
                XDP_CORES+=("$c")
            done
            if [ "${#XDP_CORES[@]}" -ge 2 ]; then
                XDP_CORE_LIST=$(IFS=,; echo "${XDP_CORES[*]}")
                XDP_FLAGS="  ${XDP_ARG_CORES} ${XDP_CORE_LIST} \\
  ${XDP_ARG_IFACE} ${XDP_IFACE}"

                # Zero-copy gating: driver must not be excluded and kernel must be new enough.
                KVER_MAJ=$(uname -r | cut -d. -f1)
                KVER_MIN=$(uname -r | cut -d. -f2)
                ZC_OK=true
                echo "$NIC_DRIVER" | grep -qxE "(${XDP_ZC_EXCLUDED_DRIVERS})" && ZC_OK=false
                if [ "$KVER_MAJ" -lt 6 ] || { [ "$KVER_MAJ" -eq 6 ] && [ "$KVER_MIN" -lt 8 ]; }; then ZC_OK=false; fi
                if [ "$NIC_DRIVER" = "igb" ] && { [ "$KVER_MAJ" -lt 6 ] || { [ "$KVER_MAJ" -eq 6 ] && [ "$KVER_MIN" -lt 14 ]; }; }; then ZC_OK=false; fi
                if [ "$ZC_OK" = "true" ]; then
                    XDP_FLAGS="${XDP_FLAGS} \\
  ${XDP_ARG_ZC}"
                    log_info "XDP zero-copy enabled (driver ${NIC_DRIVER}, kernel $(uname -r))"
                else
                    log_warn "XDP zero-copy disabled for compatibility (driver ${NIC_DRIVER}, kernel $(uname -r))"
                fi

                # Some drivers misbehave with non-power-of-2 ring sizes; normalize to 512.
                RX_RING=$(ethtool -g "$XDP_IFACE" 2>/dev/null | awk '/Current/{f=1} f && /^RX:/{print $2; exit}')
                if [ -n "$RX_RING" ] && [ "$RX_RING" -gt 0 ] && [ $((RX_RING & (RX_RING - 1))) -ne 0 ]; then
                    log_warn "RX ring ${RX_RING} is not a power of 2 — normalizing to 512"
                    ethtool -G "$XDP_IFACE" rx 512 tx 512 2>/dev/null || log_warn "Could not set ring sizes"
                fi

                log_info "XDP retransmit enabled on cores: $XDP_CORE_LIST"
                # NOTE: rerun setcap after EVERY agave-validator rebuild/upgrade.
                setcap 'cap_net_raw,cap_net_admin,cap_bpf,cap_perfmon=p' "$BIN_DIR/agave-validator" 2>/dev/null || \
                    log_warn "Could not set XDP capabilities (may need manual setcap)"
                CURRENT_HP=$(cat /proc/sys/vm/nr_hugepages)
                if [ "$CURRENT_HP" -lt 64 ]; then
                    echo 64 > /proc/sys/vm/nr_hugepages
                fi
            else
                log_warn "Not enough NUMA-local cores for XDP, skipping"
            fi
        else
            log_warn "Not enough cores or no NUMA info for XDP, skipping"
        fi
    else
        log_info "NIC driver ${NIC_DRIVER:-unknown} does not support XDP retransmit"
    fi
fi

#############################################################################
# STEP 16: Create Jito-Solana systemd Service
#############################################################################

log_section "STEP 16: Creating Jito-Solana Service"

KV_LINES=""
for v in "${KNOWN_VALIDATORS[@]}"; do
    KV_LINES="${KV_LINES}  --known-validator ${v} \\
"
done

EP_LINES=""
for e in "${ENTRYPOINTS[@]}"; do
    EP_LINES="${EP_LINES}  --entrypoint ${e} \\
"
done

if [ -n "$KEY_DIR" ]; then
    IDENTITY_ARG="$KEY_DIR/secondary-identity.json"
    VOTE_ACCOUNT_ARG="${VOTE_ACCOUNT:-$KEY_DIR/vote-account-keypair.json}"
    # --authorized-voter must exist at start, and the staked key only arrives
    # for the swap. Without it the node runs as a pure hot spare; the swap adds
    # it live with `agave-validator authorized-voter add`.
    if [ -f "$KEY_DIR/staked-identity.json" ]; then
        AUTH_VOTER_LINE="  --authorized-voter $KEY_DIR/staked-identity.json \\
"
    else
        AUTH_VOTER_LINE=""
    fi
else
    IDENTITY_ARG="${SOLANA_DIR}/secondary-identity.json"
    VOTE_ACCOUNT_ARG="${VOTE_ACCOUNT:-${SOLANA_DIR}/vote-account-keypair.json}"
    AUTH_VOTER_LINE="  --authorized-voter ${SOLANA_DIR}/staked-identity.json \\
"
fi

if [ "$DZ_MULTICAST" = "true" ]; then
    DZ_LINE="  --shred-receiver-address 233.84.178.1:7733 \\
"
else
    DZ_LINE=""
fi

# FireBAM threshold045 builds read ./mostly_confirmed_threshold relative to the
# working directory; without it the vote optimizer silently disables itself.
if [ -n "$VOTE_OPTIMIZER_CONFIG" ]; then
    printf '%s\n' "$VOTE_OPTIMIZER_CONFIG" > "$SOLANA_DIR/mostly_confirmed_threshold"
    chown "$NEW_USER:$NEW_USER" "$SOLANA_DIR/mostly_confirmed_threshold"
    log_info "Vote optimizer config: $VOTE_OPTIMIZER_CONFIG"
fi

NUMA_PREFIX=""
if [ "$NUM_NUMA" -gt 1 ] && command -v numactl &>/dev/null; then
    NUMA_PREFIX="/usr/bin/numactl --membind=0 "
fi

cat > /etc/systemd/system/solana.service << SVCEOF
[Unit]
Description=Jito-Solana Validator ${JITO_TAG} (${NETWORK})
After=network.target
StartLimitIntervalSec=0

[Service]
Type=simple
Restart=always
RestartSec=1
User=${NEW_USER}
WorkingDirectory=${SOLANA_DIR}
LimitMEMLOCK=infinity
LimitNOFILE=2048000
TimeoutStopSec=300

Environment="SOLANA_METRICS_CONFIG=host=https://metrics.solana.com:8086,db=${METRICS_DB},u=${METRICS_USER},p=${METRICS_PASS}"

ExecStart=${NUMA_PREFIX}${BIN_DIR}/agave-validator \\
  --identity ${IDENTITY_ARG} \\
  --vote-account ${VOTE_ACCOUNT_ARG} \\
${AUTH_VOTER_LINE}  --expected-genesis-hash ${GENESIS_HASH} \\
${EP_LINES}${KV_LINES}  --log ${SOLANA_DIR}/solana.log \\
  --ledger /mnt/ledger \\
  --accounts /mnt/accounts \\
  --snapshots /mnt/snapshots \\
  --dynamic-port-range 8000-8050 \\
  --gossip-port 8001 \\
  --rpc-port 8899 \\
  --private-rpc \\
  --full-rpc-api \\
  --rpc-bind-address 127.0.0.1 \\
  --limit-ledger-size 50000000 \\
  --wal-recovery-mode skip_any_corrupted_record \\
  --full-snapshot-interval-slots 50000 \\
  --incremental-snapshot-interval-slots 5000 \\
  --maximum-full-snapshots-to-retain 2 \\
  --maximum-incremental-snapshots-to-retain 2 \\
  --minimal-snapshot-download-speed 31457280 \\
  --no-poh-speed-test \\
  --no-os-network-stats-reporting \\
  --no-os-memory-stats-reporting \\
  --no-os-cpu-stats-reporting \\
  --no-os-disk-stats-reporting \\
  --block-production-num-workers ${BLOCK_PRODUCTION_WORKERS} \\
  --replay-transactions-threads ${REPLAY_TX_THREADS} \\
  --tvu-receive-threads ${TVU_RECEIVE_THREADS} \\
  --tvu-shred-sigverify-threads ${TVU_SIGVERIFY_THREADS} \\
  --tpu-vote-transaction-receive-threads ${TPU_VOTE_RECEIVE_THREADS} \\
  --accounts-db-cache-limit-mb ${ACCOUNTS_DB_CACHE_MB} \\
  --trust-block-engine-packets \\
  --bam-url ${BAM_URL} \\
  --block-engine-url ${BLOCK_ENGINE_URL} \\
  --shred-receiver-address ${SHRED_RECEIVER} \\
${DZ_LINE}  --tip-payment-program-pubkey ${TIP_PAYMENT_PUBKEY} \\
  --tip-distribution-program-pubkey ${TIP_DISTRIBUTION_PUBKEY} \\
  --merkle-root-upload-authority ${MERKLE_ROOT_AUTHORITY} \\
  --commission-bps ${COMMISSION_BPS}$(if [ -n "$XDP_FLAGS" ]; then printf ' \\\n%s' "$XDP_FLAGS"; fi)

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
log_info "Service file created: /etc/systemd/system/solana.service"


#############################################################################
# STEP 17: Install Solana CLI + Aliases
#############################################################################

log_section "STEP 17: Setting up CLI and Aliases"

if [ -x "$BIN_DIR/solana" ]; then
    log_info "Using the bundled solana CLI in $BIN_DIR (skipping the Anza installer)"
else
sudo -u "$NEW_USER" bash -c '
sh -c "$(curl -sSfL https://release.anza.xyz/stable/install)" 2>/dev/null || true
'
fi

BASHRC="$HOME_DIR/.bashrc"
grep -q "alias sc="       "$BASHRC" 2>/dev/null || echo "alias sc='solana catchup --our-localhost 8899'"        >> "$BASHRC"
grep -q "alias logs="     "$BASHRC" 2>/dev/null || echo "alias logs='tail -f ${SOLANA_DIR}/solana.log'"          >> "$BASHRC"
grep -q "alias bamstatus=" "$BASHRC" 2>/dev/null || echo "alias bamstatus='journalctl -u solana -f | grep -i bam'" >> "$BASHRC"
grep -q 'export ledger='  "$BASHRC" 2>/dev/null || echo 'export ledger="/mnt/ledger"'                            >> "$BASHRC"
grep -q 'export snapshots=' "$BASHRC" 2>/dev/null || echo 'export snapshots="/mnt/snapshots"'                    >> "$BASHRC"
grep -q "${JITO_REPO_DIR}/bin" "$BASHRC" 2>/dev/null || \
    echo "export PATH=\"\$HOME/.local/share/solana/install/active_release/bin:${BIN_DIR}:\$PATH\""               >> "$BASHRC"

chown "$NEW_USER:$NEW_USER" "$BASHRC"

#############################################################################
# STEP 18: Create Sync Monitor Service
#############################################################################

log_section "STEP 18: Creating Sync Monitor"

cat > "$HOME_DIR/check-sync.sh" << 'SYNCEOF'
#!/bin/bash

SOLANA_CLI="$(command -v solana || echo "$HOME/.local/share/solana/install/active_release/bin/solana")"
RPC_PORT=8899

TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"

send_telegram() {
    if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            -d chat_id="${TELEGRAM_CHAT_ID}" \
            -d text="$1" \
            -d parse_mode="HTML" > /dev/null 2>&1
    fi
}

HOSTNAME=$(hostname)
send_telegram "🚀 <b>$HOSTNAME</b>: Jito-Solana started, waiting for sync..."

while true; do
    sleep 60
    RESULT=$($SOLANA_CLI catchup --our-localhost $RPC_PORT 2>&1)

    if echo "$RESULT" | grep -q "has caught up"; then
        send_telegram "✅ <b>$HOSTNAME</b>: Node synced!

$RESULT"
        exit 0
    fi

    MINUTE=$(date +%M)
    if [ "$((MINUTE % 10))" -eq 0 ]; then
        SLOTS=$(echo "$RESULT" | grep -oP '\d+ slots? behind' | head -1)
        if [ -n "$SLOTS" ]; then
            send_telegram "⏳ <b>$HOSTNAME</b>: $SLOTS"
        fi
    fi
done
SYNCEOF

chmod +x "$HOME_DIR/check-sync.sh"
chown "$NEW_USER:$NEW_USER" "$HOME_DIR/check-sync.sh"

# Telegram env file (populated if tokens were provided)
printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=%s\n' \
    "$TELEGRAM_BOT_TOKEN" "$TELEGRAM_CHAT_ID" \
    > "$HOME_DIR/.sync-monitor.env"
chmod 600 "$HOME_DIR/.sync-monitor.env"
chown "$NEW_USER:$NEW_USER" "$HOME_DIR/.sync-monitor.env"

cat > /etc/systemd/system/sync-monitor.service << MONEOF
[Unit]
Description=Jito-Solana Sync Monitor
After=solana.service
Requires=solana.service

[Service]
Type=simple
User=${NEW_USER}
EnvironmentFile=${HOME_DIR}/.sync-monitor.env
ExecStart=${HOME_DIR}/check-sync.sh
Restart=no
Environment="PATH=${HOME_DIR}/.local/share/solana/install/active_release/bin:${BIN_DIR}:/usr/bin"

[Install]
WantedBy=multi-user.target
MONEOF

systemctl daemon-reload

#############################################################################
# COMPLETION
#############################################################################

log_section "SETUP COMPLETE!"

echo ""
log_info "Configuration summary:"
echo "  User          : $NEW_USER"
echo "  Network       : $NETWORK"
echo "  Jito version  : $JITO_TAG"
echo "  BAM region    : $BAM_REGION  →  $BAM_URL"
echo "  Block engine  : $BLOCK_ENGINE_URL"
echo "  Shred recv    : $SHRED_RECEIVER  +  233.84.178.1:7733 (DoubleZero)"
echo "  RAM           : ${TOTAL_RAM_GB}GB"
echo "  CPU cores     : $PHYSICAL_CORES physical / $NUM_CPUS threads"
echo "  NUMA nodes    : $NUM_NUMA"
echo ""
log_info "Thread tuning:"
echo "  Block production workers  : $BLOCK_PRODUCTION_WORKERS"
echo "  Replay TX threads         : $REPLAY_TX_THREADS"
echo "  TVU receive threads       : $TVU_RECEIVE_THREADS"
echo "  TVU sigverify threads     : $TVU_SIGVERIFY_THREADS"
echo "  Accounts DB cache         : ${ACCOUNTS_DB_CACHE_MB}MB"
if [ -n "$XDP_FLAGS" ]; then
    echo "  XDP retransmit            : ENABLED ($XDP_CORE_LIST)"
else
    echo "  XDP retransmit            : disabled"
fi
echo ""
log_info "Binary:"
ls -lh "$BIN_DIR/agave-validator"
echo ""
log_info "Keypairs in: $SOLANA_DIR/"
for f in staked-identity.json secondary-identity.json vote-account-keypair.json; do
    if [ -f "$SOLANA_DIR/$f" ]; then echo "  ✅ $f"
    else echo "  ❌ $f — MISSING"; fi
done
echo ""
log_warn "Replace placeholder keypairs with your real ones before activating stake!"
echo ""
log_info "Useful commands after boot:"
echo "  sudo systemctl start solana    # start validator"
echo "  sudo journalctl -u solana -f   # follow logs"
echo "  sc                             # check catchup"
echo "  bamstatus                      # check BAM connection"
echo ""

systemctl enable solana
systemctl enable sync-monitor

send_telegram "🔧 <b>$(hostname)</b>: Jito-Solana ${JITO_TAG} setup complete (${NETWORK}, BAM: ${BAM_REGION})"

if [ "$FAST" = "true" ]; then
    log_info "FAST: starting the validator now (no reboot)"
    systemctl start solana
    systemctl start sync-monitor
    sleep 5
    systemctl --no-pager --lines=0 status solana | head -5
    exit 0
fi

log_warn "IMPORTANT: Test SSH login as '$NEW_USER' before reboot!"
log_info "Rebooting in 30 seconds to apply the GRUB cmdline and kernel updates..."
log_info "Press Ctrl+C to cancel reboot."
sleep 30
/sbin/reboot -f
