!/usr/bin/env bash
#
# Automate script for creating inventory + globals.yml + passwords
#
# Run `configure-kolla-inventory.sh` on the Controller node (ctrl-node-01),
# AFTER `install-kolla-ansible.sh` and passwordless SSH is
# confirmed working on all 4 nodes.
#
# Usage:
#   source /opt/kolla-venv/bin/activate
#   ./configure-kolla-inventory.sh
#
set -euo pipefail

KOLLA_DIR="/etc/kolla"
INVENTORY_FILE="${KOLLA_DIR}/multinode"
GLOBALS_FILE="${KOLLA_DIR}/globals.yml"

if ! command -v kolla-ansible >/dev/null 2>&1; then
  echo "kolla-ansible not found on PATH — activate the venv first:" >&2
  echo "  source /opt/kolla-venv/bin/activate" >&2
  exit 1
fi

echo "==> [1/4] Writing ${INVENTORY_FILE}..."
cat > "$INVENTORY_FILE" <<'EOF'
[control]
ctrl-node-01 ansible_host=10.10.10.11

[network]
ctrl-node-01 ansible_host=10.10.10.11

[compute]
comp-node-01 ansible_host=10.10.10.21
comp-node-02 ansible_host=10.10.10.22

[monitoring]
ctrl-node-01 ansible_host=10.10.10.11

[storage]
# Left empty — Ceph is external, not Kolla-managed

[deployment]
localhost ansible_connection=local
EOF

echo
echo "==> [2/4] Testing Ansible connectivity to all nodes..."
cd "$KOLLA_DIR"
if ! ansible -i multinode all -m ping; then
  echo
  echo "One or more nodes failed to respond to Ansible. Fix SSH/inventory" >&2
  echo "before continuing — see ssh key setup." >&2
  exit 1
fi

echo
echo "==> [3/4] Patching ${GLOBALS_FILE} with lab-specific values..."

if [[ ! -f "$GLOBALS_FILE" ]]; then
  echo "globals.yml not found — did install-kolla-ansible.sh run first?" >&2
  exit 1
fi

cp "$GLOBALS_FILE" "${GLOBALS_FILE}.bak.$(date +%s)"

# set_kv KEY VALUE — replaces an existing (possibly commented-out) top-level
# key, or appends it if not present. Value is inserted as-is (quote it
# yourself when calling if it needs to be a YAML string).
set_kv() {
  local key="$1" value="$2"
  if grep -qE "^#?${key}:" "$GLOBALS_FILE"; then
    sed -i -E "s|^#?${key}:.*|${key}: ${value}|" "$GLOBALS_FILE"
  else
    echo "${key}: ${value}" >> "$GLOBALS_FILE"
  fi
}

set_kv "kolla_base_distro" '"ubuntu"'
set_kv "openstack_release" '"2025.1"'
set_kv "kolla_internal_vip_address" '"10.10.10.100"'

set_kv "network_interface" '"enp0s3"'
set_kv "storage_interface" '"enp0s8"'
set_kv "neutron_external_interface" '"enp0s9"'

set_kv "enable_openstack_core" '"yes"'
set_kv "enable_haproxy" '"yes"'
set_kv "enable_ceph" '"no"'

set_kv "enable_cinder" '"yes"'
set_kv "cinder_backend_ceph" '"yes"'
set_kv "enable_glance" '"yes"'
set_kv "glance_backend_ceph" '"yes"'
set_kv "enable_nova" '"yes"'
set_kv "nova_backend_ceph" '"yes"'

# Modern Kolla-Ansible releases prefer this structured list over the flat
# cinder_backend_ceph boolean for defining the actual RBD backend. Setting
# both is harmless — if your installed version only reads one, the other is
# simply ignored. Verify against your version's external-ceph-guide.rst.
if ! grep -q "^cinder_ceph_backends:" "$GLOBALS_FILE"; then
  cat >> "$GLOBALS_FILE" <<'EOF'
cinder_ceph_backends:
  - name: "rbd-1"
    cluster: "ceph"
    user: "cinder"
    pool: "volumes"
    enabled: "{{ cinder_backend_ceph | bool }}"
EOF
fi

set_kv "enable_prometheus" '"yes"'
set_kv "enable_grafana" '"yes"'

echo "    Patched keys:"
grep -E "^(kolla_base_distro|openstack_release|kolla_internal_vip_address|network_interface|storage_interface|neutron_external_interface|enable_openstack_core|enable_haproxy|enable_ceph|enable_cinder|enable_cinder_backend_ceph|enable_glance|glance_backend_ceph|enable_nova|nova_backend_ceph|enable_prometheus|enable_grafana):" "$GLOBALS_FILE" | sed 's/^/    /'

echo
echo "!! Double-check network_interface / storage_interface / neutron_external_interface"
echo "!! above match YOUR actual NIC names if they"
echo "!! differ from enp0s3 / enp0s8 / enp0s9 — edit ${GLOBALS_FILE} directly if so."

echo
echo "==> [4/4] Generating passwords (safe to re-run — existing passwords are kept)..."
kolla-genpwd

echo
