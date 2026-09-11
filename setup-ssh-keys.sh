#!/usr/bin/env bash
#
# Automate passwordless SSH from Deployment/Controller node
#
# Run setup-ssh-keys.sh script ON ctrl-node-01.
#
# Usage:
#   ./setup-ssh-keys.sh <username>
#
set -euo pipefail
 
declare -A NODES=(
  ["ctrl-node-01"]="10.10.10.11"
  ["comp-node-01"]="10.10.10.21"
  ["comp-node-02"]="10.10.10.22"
  ["ceph-mon-01"]="192.168.50.10"   # storage-net only, no mgmt IP
)
 
REMOTE_USER="${1:-root}" # Non admin user, default is root
KEY_PATH="$HOME/.ssh/id_ed25519"
 
echo "==> [1/3] Generating SSH keypair (if not already present)..."
if [[ -f "$KEY_PATH" ]]; then
  echo "    Key already exists at $KEY_PATH — reusing it."
else
  ssh-keygen -t ed25519 -C "kolla-deploy" -f "$KEY_PATH" -N ""
fi
 
echo
echo "==> [2/3] Copying public key to each node."
echo "    You'll be asked for the '${REMOTE_USER}' password on each host once."
echo "    (If sshpass is installed and you export SSHPASS, this runs unattended.)"
echo
 
USE_SSHPASS=false
if command -v sshpass >/dev/null 2>&1 && [[ -n "${SSHPASS:-}" ]]; then
  USE_SSHPASS=true
fi
 
for name in "${!NODES[@]}"; do
  ip="${NODES[$name]}"
  echo "--- ${name} (${ip}) ---"
  if $USE_SSHPASS; then
    sshpass -e ssh-copy-id -o StrictHostKeyChecking=accept-new \
      -i "${KEY_PATH}.pub" "${REMOTE_USER}@${ip}"
  else
    ssh-copy-id -o StrictHostKeyChecking=accept-new \
      -i "${KEY_PATH}.pub" "${REMOTE_USER}@${ip}"
  fi
done
 
echo
echo "==> [3/3] Verifying passwordless login to every node..."
FAILED=()
for name in "${!NODES[@]}"; do
  ip="${NODES[$name]}"
  if ssh -o BatchMode=yes -o ConnectTimeout=5 "${REMOTE_USER}@${ip}" 'hostname' >/tmp/ssh_check_$$ 2>/dev/null; then
    echo "  OK   ${name} (${ip}) -> $(cat /tmp/ssh_check_$$)"
  else
    echo "  FAIL ${name} (${ip})"
    FAILED+=("$name")
  fi
  rm -f /tmp/ssh_check_$$
done
 
echo
if [[ ${#FAILED[@]} -eq 0 ]]; then
  echo "All nodes reachable without a password."
else
  echo "The following nodes still need attention: ${FAILED[*]}" >&2
  exit 1
fi
