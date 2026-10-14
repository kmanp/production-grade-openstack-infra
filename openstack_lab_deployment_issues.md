# OpenStack Lab: Deployment Issues Log

Kolla-Ansible 2025.1 (Epoxy), external Ceph via cephadm, VirtualBox on Windows 11, Ubuntu Server 24.04.

Nodes: `ctrl-node-01` (10.10.10.11 / 192.168.50.11), `comp-node-01` (.21), `comp-node-02` (.22), `ceph-mon-01` (192.168.50.10, storage network only).

**Status legend:** Resolved = fix applied and confirmed by a later successful step. Fix applied = change made, outcome not yet reported back. Open = needs verification.

---

## 1. Summary

| ID | Area | Issue | Status |
|----|------|-------|--------|
| DI-01 | Reference docs | Storage doc uses mon IP `192.168.50.40`, lab table says `.10` | Resolved |
| DI-02 | Reference docs | Storage doc had gaps the first Ceph script missed (OSDs, CRUSH rule, pool size, `rbd pool init`, `client.nova`) | Resolved |
| DI-03 | Reference docs | `\$pool` escaping bug in the storage doc's pool loop | Resolved |
| DI-04 | Access | Scripts assumed SSH as `root`; Ubuntu has no usable root login | Resolved |
| DI-05 | Access | `sudo` needs a password over non-interactive SSH / Ansible | Resolved |
| DI-06 | Ceph | `cephadm shell -- <cmd>` passthrough fails (`exec osd failed`) | Resolved |
| DI-07 | Ceph | Keyring files never appeared on `ceph-mon-01`; errors were masked | Resolved |
| DI-08 | Scripts | `EXISTING_POOLS: unbound variable` (local vs remote shell scope) | Resolved |
| DI-09 | Kolla config | Ceph backend never enabled in Glance/Nova; wrong Cinder variable name | Fix applied |
| DI-10 | Kolla CLI | `'-i multinode bootstrap-servers' is not a kolla-ansible command` | Resolved |
| DI-11 | Kolla inventory | Missing `loadbalancer`, `baremetal`, `bifrost` groups; empty `[storage]` | Resolved |
| DI-12 | Networking | `network_interface` pointed at the NAT NIC (`10.0.2.15`) | Open (verify) |
| DI-13 | Docker | `/images/json` read timeout (120s) during `deploy` | Cause not identified |
| DI-14 | Kolla config | cephadm `ceph.conf` tab-indentation breaks Glance config merge | Fix applied |
| DI-15 | Kolla config | `cinder-backup` keyring task fails despite `enable_cinder_backup: no` | Open |
| DI-16 | Ceph / Cinder | `RBDDriver not initialized`; CephX `aes256k` key unreadable by container client | Fix proposed, unverified |
| DI-17 | Ceph | `HEALTH_WARN OSD count 2 < osd_pool_default_size 3` | Harmless |
| DI-18 | Nova / libvirt | Unclear whether the RBD libvirt secret is created automatically | Open |
| DI-19 | Process | Running stale copies of scripts; script order confusion | Resolved |

---

## 2. Reference-document defects

### DI-01: Wrong Ceph monitor IP
- **Symptom:** `Storage_Layer_Deployment-Cephadm_Module.txt` bootstraps with `--mon-ip 192.168.50.40`. The lab node table gives `ceph-mon-01` as `192.168.50.10`.
- **Fix:** Confirmed `192.168.50.10` is correct. The script uses `.10`.

### DI-02: Gaps between the first Ceph script and the storage doc
The first `deploy-ceph-external.sh` was written from the original lab doc and missed several things the storage doc handles:

| Missing item | Why it matters |
|---|---|
| `ceph orch apply osd --all-available-devices` | Without OSDs the pools have nowhere to store data |
| Custom CRUSH rule `cloud_local_rule` (OSD-level failure domain) | The default rule spreads replicas across hosts; this lab has one Ceph host, so PGs would stay undersized |
| Pool `size 2` / `min_size 1` | Defaults (3/2) cannot be met on this footprint |
| `rbd pool init` | Initializes pools for RBD use |
| Dedicated `client.nova` keyring | Cleaner than reusing `client.cinder` for Nova |

- **Fix:** Script rewritten to match the storage doc. `mgr` caps were dropped to match the doc. Canonical Ceph docs include them, so add them back if mgr-based RBD features are needed.

### DI-03: `\$pool` escaping bug in the doc
- **Symptom:** The doc's `for pool in ...; do ceph osd pool create \$pool ...` would create a pool literally named `$pool` if run as written.
- **Fix:** Variables expand correctly in the script.

---

## 3. Access and privileges

### DI-04: SSH as `root`
- **Symptom:** Scripts used `root@host`. Stock Ubuntu Server has root locked.
- **Second problem:** Plain `scp` cannot read `/etc/ceph/ceph.conf` and the keyrings. They are root-owned, with keyrings mode `0600`.
- **Fix:** `setup-ssh-keys.sh` and `deploy-ceph-external.sh` now take a user argument (default `$USER`). File pulls use `ssh host "sudo cat <file>"`.

### DI-05: Passwordless sudo missing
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

## 4. Ceph (cephadm) issues

### DI-06: `cephadm shell -- <command>` passthrough
- **Symptoms:**
  - `fatal error 'exec osd failed: No such file or directory'` for `sudo cephadm shell -- ceph osd pool ls`
  - `unrecognised argument --ceph-s` for `sudo cephadm shell -- ceph -s`
- **Root cause:** The multi-word passthrough after `--` was mishandled by the installed cephadm.
- **Fix:** Wrap every call as `sudo cephadm shell -- bash -c '<command>'`. `bash -c 'ceph -s'` was confirmed working. The script was changed everywhere.
- **Quoting rule used in the heredocs:** use double quotes around the `bash -c` string when a remote loop variable (`$pool`) must expand. Use single quotes when no variable is needed.

### DI-07: Keyring files missing and errors masked
- **Symptom:** Step 5 failed with `cat: /etc/ceph/ceph.client.glance.keyring: No such file or directory`.
- **Contributing causes:**
  - Keyrings were written with `ceph auth get-or-create ... -o <path>` inside the cephadm container.
  - `EXISTING_POOLS="$(... 2>/dev/null || true)"` hid the real `cephadm shell` failure.
- **Fix:**
  - Keyrings are written on the host side: `... | sudo tee /etc/ceph/ceph.client.X.keyring`.
  - A post-write check fails if a file is missing or empty.
  - Error suppression removed from the pool and CRUSH rule checks.
  - A `DEBUG: EXISTING_POOLS = [...]` line was added during troubleshooting.

### DI-08: `EXISTING_POOLS: unbound variable`
- **Root cause:** `EXISTING_POOLS` exists only inside the remote heredoc (the SSH session on `ceph-mon-01`). The error named `./deploy-ceph-external.sh`, meaning an `echo "$EXISTING_POOLS"` had been placed in the local part of the script.
- **Rule:** In the unquoted heredoc, `\$var` is remote-side. `${VAR}` without a backslash is expanded locally before sending.

### DI-17: `HEALTH_WARN OSD count 2 < osd_pool_default_size 3`
- **Meaning:** Compares against the cluster-wide default pool size of 3. The lab's pools are deliberately size 2.
- **Optional:** `ceph config set global osd_pool_default_size 2` (affects only newly created pools).
- **State at the time:** 1 mon in quorum, mgr active, 2 OSDs up/in, 192 PGs `active+clean`.

---

## 5. Kolla-Ansible issues

### DI-09: Ceph backends not actually enabled
- **Gap 1:** `*_backend_ceph: "yes"` in `globals.yml` only activates the external-Ceph mechanism. Kolla expects INI override snippets that turn on RBD in each service. None had been written.
- **Gap 2:** The key `enable_cinder_backend_ceph` (carried over from the original doc) is wrong. The correct key is `cinder_backend_ceph`.
- **Fix:**
  - `deploy-ceph-external.sh` writes `/etc/kolla/config/glance/glance-api.conf` (`[glance_store]` RBD settings, including `rbd_store_chunk_size = 8`) and `/etc/kolla/config/nova/nova-compute.conf` (`[libvirt]` with `images_type = rbd`, `rbd_user = nova`).
  - `configure-kolla-inventory.sh` sets `cinder_backend_ceph` and the structured `cinder_ceph_backends` list (`rbd-1`, user `cinder`, pool `volumes`).
- **Caveat:** Whether your exact 2025.1 release wants the flat boolean, the list, or both is not fully confirmed. Both are set.

### DI-10: kolla-ansible CLI argument order
- **Symptom:** `kolla-ansible: '-i multinode bootstrap-servers' is not a kolla-ansible command.`
- **Root cause:** Since 2024.2 the CLI requires the subcommand first. The original doc uses the old order. Tracked upstream as Launchpad bug #2090620.
- **Fix:** `kolla-ansible bootstrap-servers -i multinode` (same for `prechecks`, `pull`, `deploy`, `post-deploy`).

### DI-11: Missing inventory groups and an empty `[storage]`
- **Symptoms (one at a time):**
  - `Inventory's group loadbalancer does not exist or it is empty`
  - `'dict object' has no attribute 'baremetal'`
  - `'dict object' has no attribute 'bifrost'`
- **Root cause:** `configure-kolla-inventory.sh` overwrote the complete template that `install-kolla-ansible.sh` had copied with a hand-written minimal inventory. That minimal inventory only had six groups.
- **Fix:** The script now copies the real template from `/opt/kolla-venv/share/kolla-ansible/ansible/inventory/multinode` and replaces only the five placeholder host blocks (`control01-03`, `network01-02`, `compute01`, `monitoring01`, `storage01`). All `:children` groups are left untouched. A check fails if any placeholder remains.
- **Important correction:** `[storage]` must not be empty. It decides where `cinder-volume`, `cinder-backup`, `tgtd` and `multipathd` run, even with external Ceph. It points at `ctrl-node-01`.

### DI-12: Interface names do not match reality
- **Symptom:** The loadbalancer precheck failed because `enp0s3` held `10.0.2.15/24` (VirtualBox NAT), not the management address.
- **Root cause:** `network_interface`, `storage_interface` and `neutron_external_interface` defaulted to `enp0s3/8/9` from the original doc and were never checked against the real NICs.
- **Check:** `ip -brief addr show`. Management should hold `10.10.10.11`, storage `192.168.50.11`, and the provider NIC should have no IP.
- **Status:** Prechecks passed later, which implies the values were corrected. The corrected names were not captured in this log, so confirm with `grep -E '_interface:' /etc/kolla/globals.yml`.

### DI-13: Docker API read timeout during deploy
- **Symptom:** `ReadTimeoutError ... (read timeout=120)` on `self.dc.images()` (`/images/json`), recurring on different container tasks.
- **Evidence:** At rest the daemon was healthy (8.7 GiB RAM available, 15 GB disk free, `docker images` in 1.4s, 7 containers running).
- **Actions:** Re-ran deploy (it is resumable). Added a separate `kolla-ansible pull` step to `deploy-openstack.sh` to pre-fetch images. Further diagnostics were suggested but their results were not reported: `curl --unix-socket /var/run/docker.sock .../images/json`, `vmstat 1 10`, `journalctl -u docker -u containerd`, a Docker restart, and raising `docker_client_timeout`.
- **Status:** Deploy later progressed to the Glance and Cinder tasks. Root cause was not conclusively identified. If it returns, check I/O wait and CPU steal, and look for the VirtualBox green-turtle icon on the host.

### DI-14: `ceph.conf` tab indentation breaks Glance
- **Symptom:** `oslo_config.iniparser.ParseError: at line 3, Unexpected continuation line: '\tfsid = ...'`
- **Root cause:** cephadm's minimal `ceph.conf` indents keys with a tab. Ceph accepts it, but Kolla merges these files with oslo.config's parser, which treats indented lines as continuations.
- **Fix:** `sed -i 's/^[[:space:]]*//'` on the file. `deploy-ceph-external.sh` now sanitizes it once before copying to the `cinder`, `glance` and `nova` directories.

### DI-15: `cinder-backup` keyring task fails
- **Symptom:** `Could not find or access '/etc/kolla/config/cinder/cinder-backup/ceph.client.cinder.keyring'`
- **Context:** The lab has no `backups` pool and no backup user. `enable_cinder_backup: "no"` was set, and `configure-kolla-inventory.sh` now sets it too. The user reported it was already `no` and the task still ran, so the flag may not gate that task in this release.
- **Workaround:** Create `/etc/kolla/config/cinder/cinder-backup/` and copy in the sanitized `ceph.conf` and `ceph.client.cinder.keyring`. Confirm no `cinder_backup` container starts.
- **Status:** Open. Diagnostics suggested: check for duplicate `enable_cinder_backup` lines, and grep `roles/cinder/tasks/` for the task's `when:` conditions.
- **To enable backups later:** create a `backups` pool and a `client.cinder-backup` user, and place its keyring under `cinder/cinder-backup/`.

### DI-16: `Volume driver RBDDriver not initialized`
- **Symptoms:**
  - Cinder log: `rados.IOError: [errno 5] RADOS I/O error (error connecting to the cluster)`
  - Test inside the container: `auth: error parsing file /etc/ceph/ceph.client.cinder.keyring: ... Malformed input [buffer:3]` and `keyring not found`
- **Root cause:** The key is 60 characters starting `AgD`, where classic keys are about 40 characters starting `AQ`. The August 2026 Squid 19.2.6 / Tentacle 20.2.4 security releases introduced a new CephX key type (`aes256k`), and the older Ceph client inside the Kolla image cannot decode it.
- **Misdiagnoses along the way:** the storage network and a stale driver needing a restart were both ruled out. The earlier log lines (dated Oct 9) were this same error.
- **Proposed fix (lab only):** rotate the three client keys to the legacy type on `ceph-mon-01` (inside `cephadm shell`):
  ```bash
  ceph mon set auth_allowed_ciphers aes,aes256k
  for c in client.cinder client.glance client.nova; do
    ceph auth rotate --key-type=aes $c > /dev/null
  done
  ceph auth get client.cinder | grep key      # expect AQ..., ~40 chars
  ceph health mute AUTH_INSECURE_CLIENT_KEY_TYPE 8w
  ```
  Then re-run `./deploy-ceph-external.sh prod`, run `kolla-ansible reconfigure -i multinode`, and restart `cinder_volume` if needed.
- **Verify:** `docker exec cinder_volume rbd --id cinder -p volumes ls`, then `openstack volume service list`, then `openstack volume create --size 1 test-vol`.
- **Not yet confirmed:** that `--key-type=aes` is accepted, and that the cluster's service cipher settings do not also block old clients.
- **Long term:** use a Kolla image with a Ceph client at 19.2.6 / 20.2.4 or newer, then rotate back to `aes256k`. Legacy keys are what the CVE fix retires, so do not carry this workaround into production.

### DI-18: RBD libvirt secret
- **Background:** The canonical Ceph guide requires `virsh secret-define` plus an `rbd_secret_uuid` in both `cinder.conf` and Nova's `[libvirt]` section.
- **Earlier claim retracted:** I said Kolla's nova role handles this automatically. That is unverified.
- **Check after deploy:** `sudo docker exec nova_libvirt virsh secret-list`. If no secret is listed, instance boot or volume attach to RBD will fail at runtime, not at deploy time. If a dedicated `client.nova` is used, the secret must be built from its key.

---

## 6. Process issues

### DI-19: Stale scripts and ordering
- Several failures came from running older copies on `ctrl-node-01` (the console showed `[1/5]` while the current script has six steps). Re-download each script after it changes.
- The inventory must be fixed before Ceph and deploy. The correct order is below.

---

## 7. Correct run order

| # | Script | Where |
|---|--------|-------|
| 0 | `vbox-provision.ps1` (optional, from the Windows host; needs Guest Additions) | host |
| 1 | `harden-node.sh <hostname>` (also adds passwordless sudo) | each node |
| 2 | `setup-ssh-keys.sh [user]` | `ctrl-node-01` |
| 3 | `configure-network.sh --role ...` | each node |
| 4 | `install-kolla-ansible.sh` | `ctrl-node-01` |
| 5 | `configure-kolla-inventory.sh` | `ctrl-node-01` |
| 6 | `deploy-ceph-external.sh [user]` | `ctrl-node-01` |
| 6b | If Ceph is 19.2.6 or newer and the client is older: rotate keys per DI-16, re-run step 6 | `ceph-mon-01` / `ctrl-node-01` |
| 7 | `deploy-openstack.sh` (bootstrap, prechecks, pull, deploy, post-deploy, verify) | `ctrl-node-01` |

Also set the VirtualBox adapter types and promiscuous mode on the host (see the Step 3 notes).

---

## 8. Script change log

| Script | Changes |
|---|---|
| `harden-node.sh` | Added passwordless sudo step |
| `setup-ssh-keys.sh` | Default user `$USER` instead of `root` |
| `configure-kolla-inventory.sh` | Builds from the real template; `[storage]` = `ctrl-node-01`; `cinder_backend_ceph` key fix; `cinder_ceph_backends`; `enable_cinder_backup: "no"` |
| `deploy-ceph-external.sh` | Rewritten to match the storage doc; `bash -c` wrapping; host-side keyring writes with checks; error masking removed; `sudo cat` pulls; `ceph.conf` whitespace stripping; `glance-api.conf` and `nova-compute.conf` snippets |
| `deploy-openstack.sh` | New CLI order (`<command> -i multinode`); added `kolla-ansible pull` step |

---

## 9. Lessons learned

1. The reference docs predate several tool changes (CLI order, inventory groups, variable names). Cross-check every command against current upstream docs before automating it.
2. Boolean flags in `globals.yml` often do not finish the job. Kolla also expects override files under `/etc/kolla/config/<service>/`.
3. Do not swallow errors in automation (`2>/dev/null || true`). It turned a clear failure into a confusing one.
4. Use host-side redirection for files produced by commands inside containers.
5. Start from the tool's own shipped template instead of rewriting config files by hand.
6. Verify assumed interface names against `ip -brief addr show` before putting them in config.
7. Time-sensitive upstream changes (such as the new CephX key type) can break a fresh install. Check release notes when a "worked yesterday" stack fails against a newly pulled image.

---

## 10. Open items

- Confirm DI-16: key rotation works, `cinder-volume` is up, and a test volume creates.
- Verify DI-18: the libvirt secret exists on each compute node.
- Verify DI-12: interface names in `globals.yml` match the real NICs.
- Resolve DI-15 and confirm no `cinder_backup` container is running.
- Investigate DI-13 if the Docker timeout recurs.
- Not started: Prometheus and Grafana customization (two stacks exist, Kolla's and cephadm's; Kolla ships no real alert rules), and the Zuul / Nodepool / Gerrit CI add-on with its network design.
