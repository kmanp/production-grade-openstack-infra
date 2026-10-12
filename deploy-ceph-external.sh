#!/usr/bin/env bash
#
# Deploy external Ceph using automation script 'deploy-ceph-external.sh'
# Key points:
#   - Add OSD-level CRUSH rule failure domain (single Ceph host)
#   - Explicit OSD provisioning via cephadm orchestrator
#   - Pool size/min_size to fit a single-host lab footprint
#   - Dedicated client.nova keyring (not reused from client.cinder)
#
# Run this ON Controller node(ctrl-node-01), use passwordless SSH to drive
# CEPH/MONITOR NODE (ceph-mon-01) remotely, then pulls the resulting config 
# back locally into Kolla-Ansible's external-Ceph config paths).
#
# Usage:
#   ./deploy-ceph-external.sh
#
set -euo pipefail
 
CEPH_HOST="192.168.50.10"      
CEPH_USER="root"
KOLLA_CONFIG_DIR="/etc/kolla/config"
CRUSH_RULE="cloud_local_rule"
 
echo "==> [1/5] Bootstrapping cephadm on ceph-mon-01 (idempotent)..."
ssh "${CEPH_USER}@${CEPH_HOST}" bash -s <<REMOTE
set -euo pipefail
if ! command -v cephadm >/dev/null 2>&1; then
  sudo apt-get update
  sudo apt-get -y install cephadm
fi
 
if [[ -f /etc/ceph/ceph.conf ]]; then
  echo "    Ceph already bootstrapped on this host — skipping cephadm bootstrap."
else
  sudo cephadm bootstrap --mon-ip ${CEPH_HOST}
  echo "    NOTE: dashboard credentials were printed above — save them now."
fi
REMOTE
 
echo
echo "==> [2/5] Provisioning OSDs on all available devices (idempotent)..."
ssh "${CEPH_USER}@${CEPH_HOST}" bash -s <<'REMOTE'
set -euo pipefail
sudo cephadm shell -- ceph orch apply osd --all-available-devices
REMOTE
 
echo
echo "==> [3/5] Creating OSD-level CRUSH rule (single-host lab, idempotent)..."
ssh "${CEPH_USER}@${CEPH_HOST}" bash -s <<REMOTE
set -euo pipefail
EXISTING_RULES="\$(sudo cephadm shell -- ceph osd crush rule ls 2>/dev/null || true)"
if grep -qx "${CRUSH_RULE}" <<< "\$EXISTING_RULES"; then
  echo "    CRUSH rule '${CRUSH_RULE}' already exists — skipping."
else
  sudo cephadm shell -- ceph osd crush rule create-replicated ${CRUSH_RULE} default osd
fi
REMOTE
 
echo
echo "==> [4/5] Creating pools (size=2/min_size=1, ${CRUSH_RULE}) and keyrings (idempotent)..."
ssh "${CEPH_USER}@${CEPH_HOST}" bash -s <<REMOTE
set -euo pipefail
 
EXISTING_POOLS="\$(sudo cephadm shell -- ceph osd pool ls 2>/dev/null || true)"
 
for pool in images volumes vms; do
  if grep -qx "\$pool" <<< "\$EXISTING_POOLS"; then
    echo "    Pool '\$pool' already exists — skipping create."
  else
    sudo cephadm shell -- ceph osd pool create "\$pool" 64 64 replicated ${CRUSH_RULE}
    sudo cephadm shell -- ceph osd pool set "\$pool" size 2
    sudo cephadm shell -- ceph osd pool set "\$pool" min_size 1
    sudo cephadm shell -- rbd pool init "\$pool"
  fi
done
 
echo "    Creating/refreshing client.glance keyring..."
sudo cephadm shell -- ceph auth get-or-create client.glance \\
  mon 'profile rbd' \\
  osd 'profile rbd pool=images' \\
  -o /etc/ceph/ceph.client.glance.keyring
 
echo "    Creating/refreshing client.cinder keyring..."
sudo cephadm shell -- ceph auth get-or-create client.cinder \\
  mon 'profile rbd' \\
  osd 'profile rbd pool=volumes, profile rbd pool=images' \\
  -o /etc/ceph/ceph.client.cinder.keyring
 
echo "    Creating/refreshing client.nova keyring..."
sudo cephadm shell -- ceph auth get-or-create client.nova \\
  mon 'profile rbd' \\
  osd 'profile rbd pool=vms, profile rbd pool=volumes' \\
  -o /etc/ceph/ceph.client.nova.keyring
REMOTE
 
echo
echo "==> [5/6] Pulling ceph.conf + keyrings and placing into Kolla config paths..."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Deployment Fix: Plain scp can't read these — cephadm creates ceph.conf and the keyrings
# root-owned, with keyrings typically mode 0600. A non-root user has no
# read access, so fetch each file via `sudo cat` over SSH instead of scp.
fetch_privileged_file() {
  local remote_path="$1" local_name="$2"
  ssh "${CEPH_USER}@${CEPH_HOST}" "sudo cat ${remote_path}" > "${TMP_DIR}/${local_name}"
}
fetch_privileged_file "/etc/ceph/ceph.conf" "ceph.conf"
 
# cephadm's minimal ceph.conf uses tab-indented keys, which Ceph accepts but
# oslo.config's INI parser (used by Kolla-Ansible to merge these files)
# rejects as "Unexpected continuation line". Strip leading whitespace.
sed -i 's/^[[:space:]]*//' "${TMP_DIR}/ceph.conf"
fetch_privileged_file "/etc/ceph/ceph.client.glance.keyring" "ceph.client.glance.keyring"
fetch_privileged_file "/etc/ceph/ceph.client.cinder.keyring" "ceph.client.cinder.keyring"
fetch_privileged_file "/etc/ceph/ceph.client.nova.keyring" "ceph.client.nova.keyring"
 
mkdir -p "${KOLLA_CONFIG_DIR}/cinder/cinder-volume" \
         "${KOLLA_CONFIG_DIR}/glance" \
         "${KOLLA_CONFIG_DIR}/nova"
 
cp "$TMP_DIR/ceph.conf" "${KOLLA_CONFIG_DIR}/cinder/cinder-volume/"
cp "$TMP_DIR/ceph.conf" "${KOLLA_CONFIG_DIR}/glance/"
cp "$TMP_DIR/ceph.conf" "${KOLLA_CONFIG_DIR}/nova/"
 
cp "$TMP_DIR/ceph.client.cinder.keyring" "${KOLLA_CONFIG_DIR}/cinder/cinder-volume/"
cp "$TMP_DIR/ceph.client.glance.keyring" "${KOLLA_CONFIG_DIR}/glance/"
cp "$TMP_DIR/ceph.client.nova.keyring"   "${KOLLA_CONFIG_DIR}/nova/"
 
echo
echo "==> [6/6] Writing the INI override snippets that actually turn on RBD"
echo "    usage in each service (globals.yml flags alone do NOT do this —"
echo "    Kolla-Ansible requires these via its INI-merge mechanism)..."
 
# Glance: tell glance-api to use rbd as its image store
cat > "${KOLLA_CONFIG_DIR}/glance/glance-api.conf" <<EOF
[DEFAULT]
show_image_direct_url = True
 
[glance_store]
stores = rbd
default_store = rbd
rbd_store_pool = images
rbd_store_user = glance
rbd_store_ceph_conf = /etc/ceph/ceph.conf
rbd_store_chunk_size = 8
EOF
 
# Nova: tell nova-compute to use rbd for ephemeral instance disks, and to
# authenticate as the dedicated 'nova' cephx user created in Step 4 above.
# File is named nova-compute.conf (not nova.conf) so the override targets
# only the nova-compute container, not every nova-* service.
cat > "${KOLLA_CONFIG_DIR}/nova/nova-compute.conf" <<EOF
[libvirt]
images_type = rbd
images_rbd_pool = vms
images_rbd_ceph_conf = /etc/ceph/ceph.conf
rbd_user = nova
EOF
 
echo "    Wrote ${KOLLA_CONFIG_DIR}/glance/glance-api.conf"
echo "    Wrote ${KOLLA_CONFIG_DIR}/nova/nova-compute.conf"
 
echo
echo "Done. ceph.conf, per-service keyrings, and the RBD backend override"
echo "snippets are all in place under ${KOLLA_CONFIG_DIR}/{cinder,glance,nova}."
echo
echo "Cinder is intentionally NOT given a raw cinder-volume.conf snippet here —"
echo "recent Kolla-Ansible releases generate Cinder's RBD backend stanza from"
echo "the structured 'cinder_ceph_backends' list in globals.yml instead (added"
echo "by configure-kolla-inventory.sh). If your installed version"
echo "predates that mechanism, you'll additionally need a manual"
echo "${KOLLA_CONFIG_DIR}/cinder/cinder-volume/cinder-volume.conf with a"
echo "[rbd-1] backend stanza — check your version's external-ceph-guide.rst."
echo
echo "Nova's libvirt secret (used to attach RBD volumes/ephemeral disks) is"
echo "generated automatically by Kolla-Ansible's nova role from the keyring"
echo "above — no manual 'virsh secret-define' step is needed for a standard"
echo "external-Ceph setup."
 
