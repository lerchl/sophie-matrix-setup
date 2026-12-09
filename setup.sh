#!/bin/bash
set -euo pipefail

# Must be run as root
if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root (sudo)." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REBOOT_NEEDED=0
NEW_PASSWORD=""

# --- 0. Install packages ---
echo "Installing packages..."
apt-get update -qq
apt-get install -y jq
if command -v podman &>/dev/null; then
    echo "podman already installed."
else
    apt-get install -y podman
    echo "Installed podman."
fi

# --- 1. isolcpus=3 in /boot/firmware/cmdline.txt ---
CMDLINE="/boot/firmware/cmdline.txt"
if grep -Eq '(^|[[:space:]])isolcpus=3([[:space:]]|$)' "$CMDLINE"; then
    echo "isolcpus=3 already present in $CMDLINE, skipping."
else
    # cmdline.txt must stay a single line, so append with a space
    sed -i 's/$/ isolcpus=3/' "$CMDLINE"
    REBOOT_NEEDED=1
    echo "Added isolcpus=3 to $CMDLINE."
fi

# --- 2. Disable snd_bcm2835 ---
MODPROBE_CONF="/etc/modprobe.d/blacklist-snd-bcm2835.conf"
MODULES_FILE="/etc/modules"
if [[ -f "$MODPROBE_CONF" ]] && grep -q "blacklist snd_bcm2835" "$MODPROBE_CONF"; then
    echo "snd_bcm2835 already blacklisted, skipping."
else
    {
        echo "blacklist snd_bcm2835"
        echo "install snd_bcm2835 /bin/false"
    } > "$MODPROBE_CONF"
    echo "Blacklisted snd_bcm2835 via $MODPROBE_CONF."
fi
# Remove it from /etc/modules if it's listed there
if grep -q "snd_bcm2835" "$MODULES_FILE" 2>/dev/null; then
    sed -i '/snd_bcm2835/d' "$MODULES_FILE"
    echo "Removed snd_bcm2835 from $MODULES_FILE."
fi
# Unload the module from the running kernel if it's currently loaded
if lsmod | grep -q "^snd_bcm2835"; then
    modprobe -r snd_bcm2835 \
        && echo "Unloaded snd_bcm2835 from running kernel." \
        || echo "Could not unload snd_bcm2835 (in use?); it will be gone after a reboot."
fi

# --- 3. Ensure /var/lib/sophie-matrix exists and is owned by daemon ---
DATA_DIR="/var/lib/sophie-matrix"
mkdir -p "$DATA_DIR"
chown -R daemon:daemon "$DATA_DIR"
echo "$DATA_DIR ready (owner daemon:daemon)."

# --- 4. Version tracker config ---
VERSION_TRACKER_CONFIG_DIR="/etc/version-tracker"
VERSION_TRACKER_CONFIG_SRC="$SCRIPT_DIR/version-tracker-config.toml"
VERSION_TRACKER_CONFIG="$VERSION_TRACKER_CONFIG_DIR/services.toml"

mkdir -p "$VERSION_TRACKER_CONFIG_DIR"
if cmp -s "$VERSION_TRACKER_CONFIG_SRC" "$VERSION_TRACKER_CONFIG"; then
    echo "$VERSION_TRACKER_CONFIG is up to date."
else
    install -m 644 -o root -g root "$VERSION_TRACKER_CONFIG_SRC" "$VERSION_TRACKER_CONFIG"
    echo "Installed $VERSION_TRACKER_CONFIG."
fi

# --- 5. Polkit rule: allow power-off ---
POLKIT_SRC="$SCRIPT_DIR/50-sophie-matrix-shutdown.rules"
POLKIT_RULE="/etc/polkit-1/rules.d/50-sophie-matrix-shutdown.rules"

mkdir -p "$(dirname "$POLKIT_RULE")"
if cmp -s "$POLKIT_SRC" "$POLKIT_RULE"; then
    echo "$POLKIT_RULE is up to date."
else
    install -m 644 -o root -g root "$POLKIT_SRC" "$POLKIT_RULE"
    echo "Installed $POLKIT_RULE."
fi

# --- 6. SSH access with a generated password ---
SSH_USER="${SSH_USER:-${SUDO_USER:-pi}}"
PW_MARKER="$DATA_DIR/.ssh-password-set"

if ! id "$SSH_USER" &>/dev/null; then
    echo "User '$SSH_USER' does not exist." >&2
    exit 1
fi

# Make sure sshd is running and accepts passwords.
# "00-" sorts first, and sshd uses the first value it sees for a keyword.
mkdir -p /etc/ssh/sshd_config.d
SSH_DROPIN="/etc/ssh/sshd_config.d/00-password-auth.conf"
SSH_TMP="$(mktemp)"
echo "PasswordAuthentication yes" > "$SSH_TMP"
if ! cmp -s "$SSH_TMP" "$SSH_DROPIN"; then
    install -m 644 -o root -g root "$SSH_TMP" "$SSH_DROPIN"
    sshd -t   # abort (set -e) before reloading if the config is broken
    SSH_RELOAD=1
fi
rm -f "$SSH_TMP"
systemctl enable ssh
systemctl is-active --quiet ssh || systemctl start ssh
[[ "${SSH_RELOAD:-0}" -eq 1 ]] && systemctl reload ssh

# Generate the password only once, so re-runs don't lock anyone out
if [[ -f "$PW_MARKER" ]]; then
    echo "SSH password for '$SSH_USER' was already set by an earlier run, leaving it alone."
else
    # cut (not head) avoids a SIGPIPE failure under pipefail
    NEW_PASSWORD="$(openssl rand -base64 36 | tr -dc 'A-Za-z0-9' | cut -c1-20)"
    echo "$SSH_USER:$NEW_PASSWORD" | chpasswd
    touch "$PW_MARKER"
    echo "Set a new SSH password for '$SSH_USER'."
fi

# --- 7. Copy deploy scripts and services over and enable services and start ---
for f in deploy-binary deploy-image; wait-for-internet; do
    if [[ -e "/usr/local/bin/$f" ]]; then
        # Don't clobber a real binary the version tracker may have deployed
        echo "/usr/local/bin/$f already exists, skipping."
    else
        install -m 755 "$SCRIPT_DIR/$f" "/usr/local/bin/$f"
        echo "Installed /usr/local/bin/$f."
    fi
done

UNITS_CHANGED=0
for u in sophie-matrix-rgb.service sophie-matrix-ui.service; version-tracker.service; do
    if cmp -s "$SCRIPT_DIR/$u" "/etc/systemd/system/$u"; then
        echo "/etc/systemd/system/$u is up to date."
    else
        install -m 644 "$SCRIPT_DIR/$u" "/etc/systemd/system/$u"
        UNITS_CHANGED=1
        echo "Installed /etc/systemd/system/$u."
    fi
done

if [[ $UNITS_CHANGED -eq 1 ]]; then
    systemctl daemon-reload
fi
# enable is a no-op if already enabled
systemctl enable sophie-matrix-rgb.service sophie-matrix-ui.service version-tracker.service

deploy-binary sophie-matrix-rgb
deploy-image sophie-matrix-ui
deploy-binary version-tracker 1

echo "Done."
if [[ $REBOOT_NEEDED -eq 1 ]]; then
    echo "A reboot is required for isolcpus=3 to take effect."
fi

if [[ -n "$NEW_PASSWORD" ]]; then
    echo
    echo "=============================================="
    echo " SSH login:  ssh $SSH_USER@$(hostname).local"
    echo " Password:   $NEW_PASSWORD"
    echo " Write it down, it will not be shown again."
    echo "=============================================="
    echo
fi

# --- 8. Clean up: remove this script's folder (only reached if everything above succeeded) ---
# set -e guarantees we only get here when every step worked.
CLEANUP_DIR="$(realpath "$SCRIPT_DIR")"

case "$CLEANUP_DIR" in
    / | /root | /home | /home/* | /usr | /usr/* | /etc | /etc/* | /var | /var/* \
    | /boot | /boot/* | /tmp | /opt | /mnt | /srv | "$HOME")
        # Allow a dedicated subfolder like /home/pi/provision or /tmp/provision,
        # but never the top-level directories themselves.
        case "$CLEANUP_DIR" in
            /home/*/*|/tmp/*|/opt/*|/srv/*|/mnt/*|/var/tmp/*) ;;
            *)
                echo "Refusing to delete $CLEANUP_DIR (looks like a system or home directory). Remove it manually." >&2
                exit 0
                ;;
        esac
        ;;
esac

if [[ "$CLEANUP_DIR" == "$HOME" ]]; then
    echo "Refusing to delete \$HOME." >&2
    exit 0
fi

echo "Removing $CLEANUP_DIR ..."
cd /
rm -rf -- "$CLEANUP_DIR"
echo "Cleaned up."
