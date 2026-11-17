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
 
VENV_DIR="/opt/kolla-venv"
PRISTINE_TEMPLATE="${VENV_DIR}/share/kolla-ansible/ansible/inventory/multinode"
 
echo "==> [1/4] Rebuilding ${INVENTORY_FILE} from Kolla-Ansible's real template..."
if [[ ! -f "$PRISTINE_TEMPLATE" ]]; then
  echo "Pristine template not found at ${PRISTINE_TEMPLATE} — did install-kolla-ansible.sh run?" >&2
  exit 1
fi

cp "$PRISTINE_TEMPLATE" "$INVENTORY_FILE"
 
# [control] — 3 placeholder lines (control01/02/03) become one real host
sed -i -e 's/^control01$/ctrl-node-01 ansible_host=10.10.10.11/' \
       -e '/^control02$/d' -e '/^control03$/d' "$INVENTORY_FILE"
 
# [network] — 2 placeholder lines (network01/02) become one real host
sed -i -e 's/^network01$/ctrl-node-01 ansible_host=10.10.10.11/' \
       -e '/^network02$/d' "$INVENTORY_FILE"
 
# [compute] — compute01 becomes both real compute hosts
sed -i 's/^compute01$/comp-node-01 ansible_host=10.10.10.21/' "$INVENTORY_FILE"
sed -i '/^comp-node-01 ansible_host=10.10.10.21$/a comp-node-02 ansible_host=10.10.10.22' "$INVENTORY_FILE"
 
# [monitoring] — monitoring01 becomes ctrl-node-01
sed -i 's/^monitoring01$/ctrl-node-01 ansible_host=10.10.10.11/' "$INVENTORY_FILE"
 
# [storage] — IMPORTANT: this is NOT "where Ceph runs" (Ceph is external and
# unrelated to this group). It's where cinder-volume/cinder-backup/tgtd get
# deployed. Leaving it empty (as the original doc suggested) means Cinder's
# volume manager never runs anywhere. Point it at ctrl-node-01, the only
# available host in this lab's Kolla inventory.
sed -i 's/^storage01$/ctrl-node-01 ansible_host=10.10.10.11/' "$INVENTORY_FILE"
 
echo "    Verifying no placeholder hostnames remain..."
if grep -qE '^(control0[123]|network0[12]|compute01|monitoring01|storage01)$' "$INVENTORY_FILE"; then
  echo "    ERROR: a placeholder host line was not replaced — check the file manually." >&2
  exit 1
fi
 
echo
echo "==> [2/4] Testing Ansible connectivity to all nodes..."
cd "$KOLLA_DIR"
if ! ansible -i multinode all -m ping; then
  echo
  echo "One or more nodes failed to respond to Ansible. Fix SSH/inventory" >&2
  echo "before continuing — see setup-ssh-keys.sh." >&2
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
echo "!! above match YOUR actual NIC names ('ip -brief link show') if they"
echo "!! differ from enp0s3 / enp0s8 / enp0s9 — edit ${GLOBALS_FILE} directly if so."
 
echo
echo "==> [4/4] Generating passwords (safe to re-run — existing passwords are kept)..."
kolla-genpwd
 
echo
