#!/usr/bin/env bash
#
# Automate OpenStack deployment: bootstrap, precheck, deploy, verify
#
# Run this on Controller node (ctrl-node-01), with the Kolla venv
# activated:
#   source /opt/kolla-venv/bin/activate
#   ./deploy-openstack.sh
#
set -euo pipefail

KOLLA_DIR="/etc/kolla"

if ! command -v kolla-ansible >/dev/null 2>&1; then
  echo "kolla-ansible not found on PATH — activate the venv first:" >&2
  echo "  source /opt/kolla-venv/bin/activate" >&2
  exit 1
fi

cd "$KOLLA_DIR"

# Guard: cephadm's ceph.conf has tab-indented keys, which Kolla's oslo.config
# merge rejects ("Unexpected continuation line"). Strip leading whitespace
# from every ceph.conf under /etc/kolla/config on each run, so a stale or
# re-run copy of deploy-ceph-external.sh can't reintroduce the problem.
# Idempotent and safe on already-clean files.
if [[ -d "${KOLLA_DIR}/config" ]]; then
  find "${KOLLA_DIR}/config" -name ceph.conf -exec sed -i 's/^[[:space:]]*//' {} +
fi

confirm() {
  read -rp "$1 [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]]
}

echo "==> [1/6] bootstrap-servers (installs Docker etc. on all nodes)..."
kolla-ansible -i multinode bootstrap-servers

echo
echo "    If this installed/updated Docker or the kernel on any node, reboot"
echo "    that node now and re-run this script before continuing — bootstrap-servers"
echo "    is idempotent and safe to repeat."
if ! confirm "Continue to prechecks now?"; then
  echo "Stopping here as requested. Re-run this script after any needed reboots."
  exit 0
fi

echo
echo "==> [2/6] prechecks..."
if ! kolla-ansible -i multinode prechecks; then
  echo
  echo "Prechecks failed — resolve the issues shown above (disk space, package" >&2
  echo "conflicts, connectivity) before re-running this script." >&2
  exit 1
fi

echo
echo "Prechecks passed."
if ! confirm "Proceed with 'kolla-ansible deploy'? This installs the full control plane and can take a long time."; then
  echo "Stopping before deploy, as requested. Re-run this script when ready."
  exit 0
fi

# Deployment Fix:
echo "==> [3a/6] pull (pre-fetch every image on every node, separately from"
echo "    container creation — avoids image-pull/Docker-API lock contention"
echo "    that can cause 'deploy' to hit Docker socket read timeouts on"
echo "    resource-constrained lab VMs)..."
kolla-ansible pull -i multinode


echo "==> [3b/6] deploy..."
kolla-ansible -i multinode deploy

echo
echo "==> [4/6] post-deploy (generates admin-openrc.sh etc.)..."
kolla-ansible -i multinode post-deploy

echo
echo "==> [5/6] Ensuring python-openstackclient is installed in this venv..."
pip show python-openstackclient >/dev/null 2>&1 || pip install python-openstackclient

echo
echo "==> [6/6] Verifying the deployment..."
source "${KOLLA_DIR}/admin-openrc.sh"

echo "--- openstack service list ---"
openstack service list

echo
echo "--- openstack compute service list ---"
openstack compute service list

echo
echo "--- openstack network agent list ---"
openstack network agent list

echo
echo "If all three lists above returned clean output with no down/failed"
echo "services, your control plane and both compute nodes are up and talking"
echo "to the external Ceph cluster."
