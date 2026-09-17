#!/usr/bin/env bash
#
# Automation script to prepare base OS for OpenStack Lab Nodes
# Change mode and permissions of the script
#   sudo chown root:root harden-node.sh
#   sudo chmod 744 harden-node.sh 
# Run this LOCALLY on each node (as root or with sudo), 
#
#   sudo ./harden-node.sh <hostname>
#
# Example:
#   sudo ./harden-node.sh ctrl-node-01
#
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Must be run as root (use sudo)." >&2
  exit 1
fi

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <hostname>   e.g. $0 ctrl-node-01" >&2
  exit 1
fi

NODE_NAME="$1"
VALID_NAMES=("ctrl-node-01" "comp-node-01" "comp-node-02" "ceph-mon-01")

if [[ ! " ${VALID_NAMES[*]} " =~ " ${NODE_NAME} " ]]; then
  echo "Warning: '${NODE_NAME}' isn't one of the expected lab node names (${VALID_NAMES[*]})." >&2
  read -rp "Continue anyway? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "==> [1/6] Updating and upgrading packages..."
apt-get update
apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" full-upgrade

echo "==> [2/6] Setting hostname to ${NODE_NAME}..."
hostnamectl set-hostname "${NODE_NAME}"

echo "==> [3/6] Writing /etc/hosts entries..."
HOSTS_BLOCK_START="# --- openstack-lab-nodes (managed by harden-node.sh) ---"
HOSTS_BLOCK_END="# --- end openstack-lab-nodes ---"

# Remove any previously inserted block, so re-runs stay idempotent
sed -i "/${HOSTS_BLOCK_START}/,/${HOSTS_BLOCK_END}/d" /etc/hosts

cat >> /etc/hosts <<EOF
${HOSTS_BLOCK_START}
10.10.10.11   ctrl-node-01
10.10.10.21   comp-node-01
10.10.10.22   comp-node-02
192.168.50.10 ceph-mon-01
${HOSTS_BLOCK_END}
EOF

echo "==> [4/6] Installing and enabling chrony for time sync..."
apt-get -y install chrony
systemctl enable --now chrony

echo "==> [5/6] Granting passwordless sudo to the invoking user..."
# Required for later steps: kolla-ansible (via Ansible's become) and the
# ceph-mon-01 automation script both run sudo over non-interactive SSH,
# which fails without this. SUDO_USER is the real login user this script
# was invoked by (via sudo), not root.
if [[ -n "${SUDO_USER:-}" ]]; then
  SUDOERS_FILE="/etc/sudoers.d/90-${SUDO_USER}-nopasswd"
  echo "${SUDO_USER} ALL=(ALL) NOPASSWD:ALL" > "$SUDOERS_FILE"
  chmod 440 "$SUDOERS_FILE"
  if visudo -c -f "$SUDOERS_FILE" >/dev/null 2>&1; then
    echo "    Passwordless sudo enabled for ${SUDO_USER}."
  else
    echo "    WARNING: syntax check failed — removing ${SUDOERS_FILE} to avoid a broken sudoers state." >&2
    rm -f "$SUDOERS_FILE"
  fi
else
  echo "    Skipped — could not determine the invoking user (run this via 'sudo', not as root directly)."
fi

echo "==> [6/6] Checking chrony sync status (may take a few seconds to lock)..."
sleep 5
chronyc tracking || echo "chrony not yet synced — check again shortly with: chronyc tracking"

echo
echo "Done. A kernel/package upgrade may require a reboot to take effect."
read -rp "Reboot now? [y/N] " do_reboot
if [[ "$do_reboot" =~ ^[Yy]$ ]]; then
  reboot
else
  echo "Remember to reboot!!"
fi
