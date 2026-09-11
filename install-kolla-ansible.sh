#!/usr/bin/env bash
#
# Install Ansible and Kolla-Ansible setup
# Run install-kolla-ansible.sh ON Controller node ONLY.
#
# Usage:
#   ./install-kolla-ansible.sh [openstack_release]
#   ./install-kolla-ansible.sh 2025.1     # default if omitted
#
set -euo pipefail

RELEASE="${1:-2025.1}"
VENV_DIR="/opt/kolla-venv"

echo "==> [1/6] Installing build dependencies (apt, needs sudo)..."
sudo apt-get update
sudo apt-get -y install python3-dev python3-pip python3-venv libffi-dev gcc libssl-dev

echo
echo "==> [2/6] Creating Python venv at ${VENV_DIR} (skipped if it already exists)..."
if [[ -d "$VENV_DIR" ]]; then
  echo "    ${VENV_DIR} already exists — reusing it."
  sudo chown -R "$USER":"$USER" "$VENV_DIR"
else
  sudo python3 -m venv "$VENV_DIR"
  sudo chown -R "$USER":"$USER" "$VENV_DIR"
fi

# shellcheck disable=SC1091
source "${VENV_DIR}/bin/activate"

echo
echo "==> [3/6] Installing/upgrading pip, ansible-core, and kolla-ansible (${RELEASE})..."
pip install -U pip
pip install 'ansible-core>=2.16,<2.17'

# Prefer installing from the matching stable branch; fall back to PyPI wheel
# if the git ref isn't available (e.g. release not yet branched).
if ! pip install "git+https://opendev.org/openstack/kolla-ansible@stable/${RELEASE}" 2>/tmp/kolla_pip_err; then
  echo "    git install failed, falling back to PyPI package kolla-ansible==18.*"
  cat /tmp/kolla_pip_err >&2
  pip install "kolla-ansible==18.*"
fi

echo
echo "==> [4/6] Creating /etc/kolla and copying example configs (existing files kept)..."
sudo mkdir -p /etc/kolla
sudo chown "$USER":"$USER" /etc/kolla

# -n = do not overwrite files that already exist, so reruns are safe
cp -rn "${VENV_DIR}"/share/kolla-ansible/etc_examples/kolla/* /etc/kolla/ 2>/dev/null || true
cp -n "${VENV_DIR}"/share/kolla-ansible/ansible/inventory/multinode /etc/kolla/multinode 2>/dev/null || true

echo
echo "==> [5/6] Installing Ansible Galaxy dependencies required by Kolla-Ansible..."
kolla-ansible install-deps

echo
echo "==> [6/6] Verifying installation..."
kolla-ansible --version
ansible --version | head -n1

echo
echo "Done. Venv is at ${VENV_DIR} — remember to 'source ${VENV_DIR}/bin/activate'"
echo "in any new shell before running kolla-ansible commands ."
