# OpenStack Lab: Deployment Issues Log

**Environment:** Kolla-Ansible 2025.1 (Epoxy), external Ceph via cephadm, VirtualBox on Windows 11, Ubuntu Server 24.04.

**Nodes:** `ctrl-node-01` (10.10.10.11 / 192.168.50.11), `comp-node-01` (.21), `comp-node-02` (.22), `ceph-mon-01` (192.168.50.10, storage network only).

**Status legend:** 

| Type | Status |
|------|--------|
| Resolved | fix applied and confirmed by a later successful step | 
| Fix applied | change made, outcome not yet reported back | 
| Open | needs verification |

---

## 1. Summary

| ID | Area | Issue | Status |
|----|------|-------|--------|
| DI-01 | Access | Scripts assumed SSH as `root`; Ubuntu has no usable root login | Resolved |
| DI-02 | Access | `sudo` needs a password over non-interactive SSH / Ansible | Resolved |
| DI-03 | Ceph | Keyring files never appeared on `ceph-mon-01`; errors were masked | Resolved |
| DI-04 | Kolla inventory | Missing `loadbalancer`, `baremetal`, `bifrost` groups; empty `[storage]` | Resolved |
| DI-05 | Ceph | Ceph client failed to parse the keyring file for OpenStack services | Resolved |
| DI-06 | Kolla config | cephadm `ceph.conf` tab indentation breaks Glance config merge | Resolved |
| DI-07 | Ceph | `HEALTH_WARN OSD count 2 < osd_pool_default_size 3` | Harmless |
| DI-08 | Storage | All nodes ran out of space | Resolved |

---

## 2. Access and privileges

### DI-01: SSH as `root`
- **Symptom:** Scripts used `root@host`. Stock Ubuntu Server has root locked.
- **Second problem:** Plain `scp` cannot read `/etc/ceph/ceph.conf` and the keyrings. They are root-owned, with keyrings mode `0600`.
- **Fix:** `setup-ssh-keys.sh` and `deploy-ceph-external.sh` now take a user argument (default `$USER`). File pulls use `ssh host "sudo cat <file>"`.

---

### DI-02: Passwordless sudo missing
- **Symptoms:**
  - `sudo: a terminal is required to read the password` (remote heredoc on `ceph-mon-01`)
  - `fatal: [ctrl-node-01]: FAILED! => {"msg": "Missing sudo password"}` (Ansible `become`)
- **Root cause:** Non-interactive SSH and Ansible cannot supply a sudo password. Every Kolla-managed node needs this, not just `ceph-mon-01`.
- **Fix (run once per node, interactively):**
  ```bash
  echo "prod ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/90-prod-nopasswd
  sudo chmod 440 /etc/sudoers.d/90-prod-nopasswd
  sudo visudo -c
  ```
  `harden-node.sh` now does this automatically.
- **Check:** `sudo -n true && echo OK` on all four nodes.
- **Note:** `NOPASSWD:ALL` is acceptable for a personal lab only.

---

## 3. Ceph (cephadm) issues

### DI-03: Keyring files missing and errors masked
- **Symptom:** Ceph deployment failed with `cat: /etc/ceph/ceph.client.glance.keyring: No such file or directory`.
- **Contributing causes:**
  - Keyrings were written with `ceph auth get-or-create ... -o <path>` inside the cephadm container.
  - `EXISTING_POOLS="$(... 2>/dev/null || true)"` hid the real `cephadm shell` failure.
- **Fix:**
  - Keyrings are written on the host side: `... | sudo tee /etc/ceph/ceph.client.X.keyring`.
  - A post-write check fails if a file is missing or empty.
  - Error suppression removed from the pool and CRUSH rule checks.
  - A `DEBUG: EXISTING_POOLS = [...]` line was added during troubleshooting.

---

### DI-05: Ceph client failed to parse the keyring file for OpenStack services
- **Symptom:** Error parsing file /etc/ceph/ceph.client.cinder.keyring: error setting modifier for [client.cinder]
  type=key val=AgDUTb1qc6h...=: Malformed input [buffer:3]
- **Contributing causes:**
  - In late 2026, a major Ceph security release introduced a new, hardened aes256k key type (indicated by keys beginning with Ag...).
  - The error Malformed input [buffer:3] means that the older Ceph client tools running inside the OpenStack service container cannot parse
  - this new key type at all. It treats it as an invalid syntax modifier because it expects the legacy 'aes' base64 format
- **Fix:**
  - Force generate a legacy 'aes' key on the Ceph monitoring node.
  - Delete the existing cinder client key.
  - Generate a new key: ceph auth get-or-create client.cinder mon 'profile rbd' osd 'profile rbd pool=volumes, profile rbd pool=images'-- key-type=aes
    
---

### DI-07: `HEALTH_WARN OSD count 2 < osd_pool_default_size 3`
- **Meaning:** Compares against the cluster-wide default pool size of 3. The lab's pools are deliberately size 2.
- **Optional:** `ceph config set global osd_pool_default_size 2` (affects only newly created pools).
- **State at the time:** 1 mon in quorum, mgr active, 2 OSDs up/in, 192 PGs `active+clean`.

---

## 4. Kolla-Ansible issues

### DI-04: Missing inventory groups and an empty `[storage]`
- **Symptoms (one at a time):**
  - `Inventory's group loadbalancer does not exist or it is empty`
  - `'dict object' has no attribute 'baremetal'`
  - `'dict object' has no attribute 'bifrost'`
- **Root cause:** `configure-kolla-inventory.sh` overwrote the complete template that `install-kolla-ansible.sh` had copied with a hand-written minimal inventory. That minimal inventory only had six groups.
- **Fix:** The script now copies the real template from `/opt/kolla-venv/share/kolla-ansible/ansible/inventory/multinode` and replaces only the five placeholder host blocks (`control01-03`, `network01-02`, `compute01`, `monitoring01`, `storage01`). All `:children` groups are left untouched. A check fails if any placeholder remains.
- **Important correction:** `[storage]` must not be empty. It decides where `cinder-volume`, `cinder-backup`, `tgtd` and `multipathd` run, even with external Ceph. It points at `ctrl-node-01`.

---

### DI-06: `ceph.conf` tab indentation breaks Glance
- **Symptom:** `oslo_config.iniparser.ParseError: at line 3, Unexpected continuation line: '\tfsid = ...'`
- **Root cause:** cephadm's minimal `ceph.conf` indents keys with a tab. Ceph accepts it, but Kolla merges these files with oslo.config's parser, which treats indented lines as continuations.
- **Fix:** `sed -i 's/^[[:space:]]*//'` on the file. `deploy-ceph-external.sh` now sanitizes it once before copying to the `cinder`, `glance` and `nova` directories.

---
## 5. Infrastructure Issues

### DI-08 No storage space left on nodes
- **Symptoms:** Controller and compute nodes ran out of space after completing lab setup.
- **Root cause:** Many Linux server installers (especially Ubuntu) only allocate 50% or 100 GB of your drive to the root LVM volume by default, leaving the rest of the physical disk empty.
- **Fix:**
- Check volume group free space. Run sudo vgs and sudo lsblk on each node.
- Extend the root logical volume. If vgs shows free space (VFree), it expands your root filesystem immediately without rebooting.
- `sudo lvextend -l +100%FREE /dev/mapper/<root volume>` && `sudo resize2fs /dev/mapper/<root volume>`
  
---

## 6. Correct run order

| # | Script | Where |
|---|--------|-------|
| 0 | `vbox-provision.ps1` (optional, from the Windows host; needs Guest Additions) | host |
| 1 | `harden-node.sh <hostname>` (also adds passwordless sudo) | each node |
| 2 | `setup-ssh-keys.sh [user]` | `ctrl-node-01` |
| 3 | `configure-network.sh --role ...` | each node |
| 4 | `install-kolla-ansible.sh` | `ctrl-node-01` |
| 5 | `configure-kolla-inventory.sh` | `ctrl-node-01` |
| 6 | `deploy-ceph-external.sh [user]` | `ctrl-node-01` |
| 6b | If Ceph is 19.2.6 or newer and the client is older: rotate keys per DI-8, re-run ceph depolyment | `ceph-mon-01` / `ctrl-node-01` |
| 7 | `deploy-openstack.sh` (bootstrap, prechecks, pull, deploy, post-deploy, verify) | `ctrl-node-01` |

Also set the VirtualBox adapter types and promiscuous mode on the host.

---

## 7. Script change log

| Script | Changes |
|---|---|
| `harden-node.sh` | Added passwordless sudo step |
| `setup-ssh-keys.sh` | Default user `$USER` instead of `root` |
| `configure-kolla-inventory.sh` | Builds from the real template; `[storage]` = `ctrl-node-01`; `cinder_backend_ceph` key fix; `cinder_ceph_backends`; `enable_cinder_backup: "no"` |
| `deploy-ceph-external.sh` | Rewritten to match the storage doc; `bash -c` wrapping; host-side keyring writes with checks; error masking removed; `sudo cat` pulls; `ceph.conf` whitespace stripping; `glance-api.conf` and `nova-compute.conf` snippets |
| `deploy-openstack.sh` | New CLI order (`<command> -i multinode`); added `kolla-ansible pull` step |

---

## 8. Lessons learned

1. Boolean flags in `globals.yml` often do not finish the job. Kolla also expects override files under `/etc/kolla/config/<service>/`.
2. Do not swallow errors in automation (`2>/dev/null || true`). It turned a clear failure into a confusing one.
3. Use host-side redirection for files produced by commands inside containers.
4. Start from the tool's own shipped template instead of rewriting config files by hand.
5. Ensure system hardware post-installation.

---

## 9. Open items

- None
