# OpenStack Lab: Day-2 Operations Runbook

Kolla-Ansible 2025.1 (Epoxy), external Ceph (cephadm, `v19`), VirtualBox on Windows 11.
Nodes: `ctrl-node-01` (10.10.10.11, VIP 10.10.10.100), `comp-node-01` (.21), `comp-node-02` (.22), `ceph-mon-01` (192.168.50.10, storage network only).

## How to use this file

- Run commands on the node named in each section. Commands for `ceph-mon-01` use `sudo cephadm shell -- bash -c '...'`, because the bare `cephadm shell -- <cmd>` form was unreliable in this lab.
- Take VirtualBox snapshots before any risky phase (backups are fine, upgrades and failure drills are not):
  ```powershell
  foreach ($vm in "ctrl-node-01","comp-node-01","comp-node-02","ceph-mon-01") {
    VBoxManage snapshot $vm take "<name>" --live
  }
  ```
- **What was verified:** `kolla-ansible` subcommand names, variable names and file locations below were checked against the current kolla-ansible package (23.0.0), not your 2025.1 install. Run `kolla-ansible --help` to see what your release offers. Items I could not verify are flagged "verify".

## Progress

- [x] Phase 1: Baseline and end-to-end smoke test (done)
- [ ] Phase 2: Backups and a restore drill
- [ ] Phase 3: Monitoring and alerting
- [ ] Phase 4: Routine change management
- [ ] Phase 5: Compute lifecycle (migrate, drain, evacuate)
- [ ] Phase 6: Failure drills
- [ ] Phase 7: Access, secrets and quotas
- [ ] Phase 8: Upgrade rehearsal
- [ ] Later: Zuul / Nodepool / Gerrit (needs the external network from Phase 1)

---

## Phase 1: Baseline and end-to-end smoke test (done)

Kept for reproducibility if you rebuild.

```bash
source /etc/kolla/admin-openrc.sh
openstack service list
openstack compute service list
openstack network agent list
openstack volume service list

# external network + subnet
openstack network create --external --provider-network-type flat --provider-physical-network physnet1 provider-net
openstack subnet create --network provider-net --no-dhcp --subnet-range 203.0.113.0/24 \
  --allocation-pool start=203.0.113.100,end=203.0.113.200 provider-subnet

# tenant network + router
openstack network create demo-net
openstack subnet create --network demo-net --subnet-range 192.168.100.0/24 --dns-nameserver 8.8.8.8 demo-subnet
openstack router create demo-router
openstack router set --external-gateway provider-net demo-router
openstack router add subnet demo-router demo-subnet

# raw image (Ceph can only copy-on-write clone raw images)
sudo apt install -y qemu-utils
wget https://download.cirros-cloud.net/0.6.2/cirros-0.6.2-x86_64-disk.img
qemu-img convert -f qcow2 -O raw cirros-0.6.2-x86_64-disk.img cirros.raw
openstack image create --file cirros.raw --disk-format raw --container-format bare --public cirros

# flavor, keypair, security group rules
openstack flavor create --vcpus 1 --ram 512 --disk 1 m1.tiny
ssh-keygen -t ed25519 -f ~/.ssh/lab-key -N ""
openstack keypair create --public-key ~/.ssh/lab-key.pub lab-key
openstack security group rule create --proto icmp default
openstack security group rule create --proto tcp --dst-port 22 default

# VM, floating IP, volume
openstack server create --flavor m1.tiny --image cirros --network demo-net --key-name lab-key vm1
openstack floating ip create provider-net
openstack server add floating ip vm1 <floating-ip>
openstack server add volume vm1 test-vol
```

Data check on `ceph-mon-01`: `rbd ls -p images`, `rbd ls -p vms`, `rbd ls -p volumes` each show an object.

Quick floating-IP test from `ctrl-node-01` (does not survive a reboot). First find the real external bridge name; Kolla's default is `br-ex`, but check, because it is the bridge that is not `br-int` or `br-tun`:
```bash
sudo docker exec openvswitch_vswitchd ovs-vsctl list-br
sudo ip link set <bridge> up
sudo ip addr add 203.0.113.250/24 dev <bridge>
ping -c3 <floating-ip>
```
If no external bridge exists, floating IPs cannot work yet. See "Troubleshooting: no external bridge" at the end.

---

## Phase 2: Backups and a restore drill

**Goal:** be able to rebuild the control plane and the Ceph config, and prove a backup restores.
Take a snapshot named `pre-backup-test` first.

### 2.1 Kolla config and secrets (`ctrl-node-01`)

`/etc/kolla` holds `passwords.yml`, `globals.yml`, the inventory, `config/` overrides (Ceph keyrings, `glance-api.conf`, `nova-compute.conf`) and `admin-openrc.sh`. Losing it means a rebuild from scratch. It contains secrets, so treat the archive accordingly.

```bash
umask 077
BK=~/backups/$(date +%F); mkdir -p "$BK"
sudo tar czf "$BK/etc-kolla.tgz" /etc/kolla
/opt/kolla-venv/bin/pip freeze > "$BK/kolla-venv-requirements.txt"
sha256sum "$BK"/*
```
Copy it off the node, for example from PowerShell on the Windows host:
```powershell
scp prod@10.10.10.11:~/backups/<date>/etc-kolla.tgz .
```

### 2.2 Ceph configuration (`ceph-mon-01`)

```bash
umask 077
BK=~/ceph-backup-$(date +%F); mkdir -p "$BK"
sudo cephadm shell -- bash -c 'ceph orch ls --export' > "$BK/orch-specs.yaml"
sudo cephadm shell -- bash -c 'ceph config dump'      > "$BK/config-dump.txt"
sudo cephadm shell -- bash -c 'ceph osd pool ls detail' > "$BK/pools.txt"
sudo cephadm shell -- bash -c 'ceph osd getcrushmap -o /tmp/c.bin && crushtool -d /tmp/c.bin' > "$BK/crushmap.txt"
sudo cephadm shell -- bash -c 'ceph auth ls'          > "$BK/auth.txt"      # contains keys
sudo tar czf "$BK/etc-ceph.tgz" /etc/ceph
```
Note: with one monitor there is no second copy of the cluster map. The lab Ceph is rebuildable, but the specs, CRUSH map and auth list above let you rebuild it the same way.

### 2.3 MariaDB backup (Kolla)

`enable_mariabackup` defaults to `false`. Enable it in `/etc/kolla/globals.yml`:
```yaml
enable_mariabackup: "yes"
```
Apply it (verify: the backup user is registered during a MariaDB deploy or reconfigure; if the backup fails with an auth error, run a full `kolla-ansible reconfigure -i multinode`):
```bash
kolla-ansible reconfigure -i multinode --tags mariadb
kolla-ansible mariadb-backup -i multinode            # full backup (default)
kolla-ansible mariadb-backup -i multinode --incremental
```
The backup runs on the first host in the MariaDB shard (here `ctrl-node-01`), through a `mariabackup` container, into a Docker volume named `mariadb_backup`. Find the files and copy them off the node:
```bash
sudo docker volume inspect mariadb_backup
sudo ls -lh "$(sudo docker volume inspect mariadb_backup -f '{{.Mountpoint}}')"
```

### 2.4 RBD volume snapshot and export (`ceph-mon-01`)

Use a host directory mounted into the cephadm container, so no binary data goes through stdout:
```bash
mkdir -p ~/exports
sudo cephadm shell --mount ~/exports -- bash -c 'ls /mnt/exports'    # confirm the mount path first
sudo cephadm shell --mount ~/exports -- bash -c \
  'rbd snap create volumes/volume-<id>@bk1 && rbd export volumes/volume-<id>@bk1 /mnt/exports/vol-bk1.img'
ls -lh ~/exports
```
`--mount` places the directory under `/mnt/<dir-name>`; adjust the path if the `ls` shows something different.

### 2.5 Restore drill

Prove the backups work, not just exist.

1. **RBD:** import the export into a throwaway image and compare it:
   ```bash
   sudo cephadm shell --mount ~/exports -- bash -c \
     'rbd import /mnt/exports/vol-bk1.img volumes/restore-test && rbd info volumes/restore-test'
   sudo cephadm shell -- bash -c 'rbd rm volumes/restore-test'
   ```
2. **MariaDB:** follow the "MariaDB backup and restore" procedure in the Kolla-Ansible admin guide for your release. Do the first run against a VM restored from a snapshot, not the live controller. Verify: the exact restore steps for 2025.1.
3. **Config:** extract `etc-kolla.tgz` into a scratch directory and diff it against `/etc/kolla`.

---

## Phase 3: Monitoring and alerting

### 3.1 Check what Kolla deployed (`ctrl-node-01`)

```bash
sudo docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'prometheus|grafana|alertmanager|exporter|cadvisor'
```
Browse from the Windows host (the host-only network reaches the VIP):
- Grafana: `http://10.10.10.100:3000`, user `admin`, password from `grep grafana_admin_password /etc/kolla/passwords.yml`
- Prometheus: `http://10.10.10.100:9091` (if it asks for credentials, look in `/etc/kolla/passwords.yml` for entries containing `prometheus`)
- Alertmanager: `http://10.10.10.100:9093` (only present when `enable_prometheus_alertmanager` is `"yes"`)

If a VIP URL does not answer, try `10.10.10.11` with the same port. In Prometheus, open Status, then Targets, and expect node, cAdvisor, MariaDB, memcached and OpenStack exporter targets to be `UP`.

### 3.2 Add Ceph metrics (built into Kolla)

Kolla's Prometheus template has a `ceph_mgr_exporter` scrape job, so a custom scrape file is not needed. In `/etc/kolla/globals.yml`:
```yaml
enable_prometheus_ceph_mgr_exporter: "yes"
prometheus_ceph_mgr_exporter_endpoints:
  - "192.168.50.10:9283"
```
Make sure the Ceph side exposes metrics (`ceph-mon-01`):
```bash
sudo cephadm shell -- bash -c 'ceph mgr services'                  # should list "prometheus"
sudo cephadm shell -- bash -c 'ceph mgr module enable prometheus'  # only if it does not
```
Check reachability from `ctrl-node-01`, then apply and verify:
```bash
curl -s http://192.168.50.10:9283/metrics | head -5
kolla-ansible reconfigure -i multinode --tags prometheus
```
A `ceph_mgr_exporter` target should now be `UP`. Useful queries: `ceph_health_status` (0 OK, 1 warn, 2 error), `ceph_osd_up`, `sum(ceph_pool_stored) by (pool_id)`.

### 3.3 Alert rules and Alertmanager

Kolla ships only a placeholder Alertmanager config, so there are no real alerts until you write them.

- Enable Alertmanager: `enable_prometheus_alertmanager: "yes"` in `globals.yml`. Custom rule files are only loaded when it is enabled.
- Rule files go in `/etc/kolla/config/prometheus/` and must end in `.rules`. They are copied verbatim, so Prometheus `{{ $labels... }}` syntax is safe there.

`/etc/kolla/config/prometheus/lab.rules`:
```yaml
groups:
  - name: lab-basics
    rules:
      - alert: TargetDown
        expr: up == 0
        for: 2m
        labels: {severity: critical}
        annotations:
          summary: "{{ $labels.job }} on {{ $labels.instance }} is down"
      - alert: HostMemoryLow
        expr: node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.10
        for: 5m
        labels: {severity: warning}
        annotations:
          summary: "Less than 10% memory available on {{ $labels.instance }}"
      - alert: HostDiskFilling
        expr: node_filesystem_avail_bytes{fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay"} < 0.15
        for: 10m
        labels: {severity: warning}
        annotations:
          summary: "Less than 15% disk free on {{ $labels.instance }} {{ $labels.mountpoint }}"
      - alert: CephHealthWarn
        expr: ceph_health_status == 1
        for: 5m
        labels: {severity: warning}
        annotations:
          summary: "Ceph cluster is in HEALTH_WARN"
      - alert: CephHealthError
        expr: ceph_health_status == 2
        for: 1m
        labels: {severity: critical}
        annotations:
          summary: "Ceph cluster is in HEALTH_ERR"
      - alert: CephOsdDown
        expr: ceph_osd_up == 0
        for: 2m
        labels: {severity: critical}
        annotations:
          summary: "A Ceph OSD is down"
```
Note: your cluster already shows a harmless `HEALTH_WARN` (OSD count 2 below the default pool size of 3), so `CephHealthWarn` will fire until you set `ceph config set global osd_pool_default_size 2` or silence it.

Alertmanager config: `/etc/kolla/config/prometheus/prometheus-alertmanager.yml`. **This file is rendered through Jinja, so do not put `{{ }}` in it.** A minimal version that groups alerts and sends them to a webhook:
```yaml
route:
  receiver: lab-webhook
  group_by: [alertname]
  group_wait: 10s
  group_interval: 1m
  repeat_interval: 1h
receivers:
  - name: lab-webhook
    webhook_configs:
      - url: http://10.10.10.11:5001/
```
Nothing listens on that URL by default. For the lab it is enough to see the alert arrive in the Alertmanager UI. For real notifications, use an email or chat receiver.

Apply:
```bash
kolla-ansible reconfigure -i multinode --tags prometheus
```
In Prometheus, open Alerts and confirm the rules are loaded.

### 3.4 Prove the alerts work

```bash
sudo docker ps --format '{{.Names}}' | grep exporter        # pick one
sudo docker stop prometheus_memcached_exporter
# wait about 3 minutes: TargetDown should go Pending, then Firing, and appear in Alertmanager
sudo docker start prometheus_memcached_exporter
```
For the Ceph rules, stop an OSD (safe in this lab, since pools use `min_size 1`):
```bash
sudo cephadm shell -- bash -c 'ceph orch daemon stop osd.0'
# ... observe CephOsdDown / CephHealthWarn ...
sudo cephadm shell -- bash -c 'ceph orch daemon start osd.0'
```

### 3.5 Dashboards

In Grafana, browse Dashboards for what Kolla provisioned, then build panels on the queries above (OpenStack service state, node CPU/memory, Ceph health and pool usage). cephadm also deployed its own Grafana and Prometheus on `ceph-mon-01` with Ceph dashboards built in. Compare it with Kolla's.

---

## Phase 4: Routine change management

The everyday loop: edit config, validate, apply, verify.

```bash
# example change: raise the CPU overcommit ratio on computes
cat >> /etc/kolla/config/nova/nova-compute.conf <<'EOF'

[DEFAULT]
cpu_allocation_ratio = 4.0
EOF
kolla-ansible validate-config -i multinode
kolla-ansible reconfigure -i multinode --tags nova
sudo docker exec nova_compute grep -n cpu_allocation_ratio /etc/nova/nova.conf
```
Narrow a run with `--tags <service>` or `--limit <host>`. Verify: tag names for your release.

Health and logs:
```bash
sudo docker ps --filter health=unhealthy
sudo docker ps -a --format 'table {{.Names}}\t{{.Status}}'
ls /var/lib/docker/volumes/kolla_logs/_data/            # per-service log directories
sudo docker logs --tail 50 <container>
```
Disk hygiene: `sudo docker system df` and `kolla-ansible prune-images --help` for the safety flags.

---

## Phase 5: Compute lifecycle (migrate, drain, evacuate)

Instance disks are on RBD, so migration and evacuation do not need to copy disks.

```bash
openstack server create --flavor m1.tiny --image cirros --network demo-net --key-name lab-key \
  --availability-zone nova:comp-node-01 vm2
openstack server show vm2 -c OS-EXT-SRV-ATTR:host

# live migration
openstack server migrate --live-migration --host comp-node-02 vm2

# drain a compute
openstack compute service set --disable --disable-reason "drain test" comp-node-01 nova-compute

# evacuation drill: power off comp-node-01 (or stop the container), then
openstack --os-compute-api-version 2.11 compute service set --down comp-node-01 nova-compute
openstack server evacuate vm2
openstack compute service set --enable --up comp-node-01 nova-compute     # after it is back
```
With 6 GB computes keep instances tiny. Adding a compute node (needs another VM, so watch host RAM): add it under `[compute]` in `/etc/kolla/multinode`, then
```bash
kolla-ansible bootstrap-servers -i multinode --limit <new-host>
kolla-ansible pull -i multinode --limit <new-host>
kolla-ansible deploy -i multinode --limit <new-host>
openstack hypervisor list
```
Verify: the exact `--limit` pattern Kolla's docs recommend for adding a node in your release.

---

## Phase 6: Failure drills

Take a snapshot first. For each drill, note what you expected and what happened.

| Drill | Expected |
|---|---|
| `sudo docker stop nova_compute` on a compute, then `openstack compute service list` | Service goes `down` after the heartbeat timeout; running VMs keep running |
| Stop `neutron_server` or the OVN containers, try to create a port | API errors, existing traffic keeps flowing |
| `ceph orch daemon stop osd.0` with VMs running | Pools go degraded, I/O continues (`min_size 1`) |
| Stop the Ceph monitor | Everything on Ceph stalls, because there is only one monitor |
| Reboot all nodes | Start `ceph-mon-01` first, then `ctrl-node-01`, then the computes; check `docker ps` and `ceph -s` |
| `rabbitmq-reset-state` (see `kolla-ansible --help`) | Practice only after a snapshot |

**Limit:** with one controller there is no control-plane HA. Galera quorum, RabbitMQ clustering and keepalived VIP failover need three controllers, which does not fit in 32 GB of host RAM.

---

## Phase 7: Access, secrets and quotas

```bash
# encrypt the secrets file; add --ask-vault-pass or --vault-password-file to later kolla-ansible runs
ansible-vault encrypt /etc/kolla/passwords.yml

openstack project create --domain default --description "Test project" proj1
openstack user create --domain default --password-prompt user1
openstack role add --project proj1 --user user1 member
openstack quota set --instances 5 --cores 8 --ram 4096 proj1
```
Optional TLS: set the `kolla_enable_tls_*` options, generate certificates with `kolla-ansible certificates -i multinode`, then reconfigure. Clients must trust the generated CA. Verify: the exact options for 2025.1.

---

## Phase 8: Upgrade rehearsal

The best production-like exercise. Snapshot all four VMs and complete Phase 2 first.

1. Same-release refresh: pull newer image tags, then `kolla-ansible upgrade -i multinode`.
2. Release upgrade (2025.1 is SLURP; check the Kolla-Ansible upgrade guide for the supported path to 2026.1):
   ```bash
   source /opt/kolla-venv/bin/activate
   pip install --upgrade 'git+https://opendev.org/openstack/kolla-ansible@stable/2026.1'
   kolla-ansible install-deps
   kolla-mergepwd --old /etc/kolla/passwords.yml \
     --new /opt/kolla-venv/share/kolla-ansible/etc_examples/kolla/passwords.yml \
     --final /etc/kolla/passwords.yml
   # set openstack_release: "2026.1" in /etc/kolla/globals.yml, review release notes
   kolla-ansible prechecks -i multinode
   kolla-ansible pull -i multinode
   kolla-ansible upgrade -i multinode
   ```
3. Ceph upgrades separately with `ceph orch upgrade` (check the release notes first; the CephX key-type change from DI-16 is relevant).

---

## Troubleshooting: no external bridge (`br-ex`) on the controller

Kolla creates the external bridge (named by `neutron_bridge_name`, default `br-ex`) only on hosts in the `[network]` group, through the "Ensuring OVS bridge is properly setup" task. Diagnose on `ctrl-node-01`:
```bash
sudo docker exec openvswitch_vswitchd ovs-vsctl show
sudo docker exec openvswitch_vswitchd ovs-vsctl list-br
ip -brief link | grep -E 'br-|ovs'
grep -nE 'neutron_bridge_name|neutron_external_interface|neutron_plugin_agent' /etc/kolla/globals.yml
openstack network agent list
```

| What you see | Meaning / fix |
|---|---|
| A bridge in `list-br` (not `br-int` / `br-tun`) but nothing in `ip link` | It has another name, or the host device is down: `sudo ip link set <bridge> up` |
| No external bridge in `list-br` | Never created. Check `ctrl-node-01` is under `[network]` in `/etc/kolla/multinode`, then `kolla-ansible reconfigure -i multinode --tags openvswitch` |
| Bridge exists but the provider NIC is not listed under it in `ovs-vsctl show` | `neutron_external_interface` does not match the real NIC name (same class of problem as DI-12). Compare with `ip -brief link` |

To check the VM without the host bridge (Open vSwitch agent plus L3 agent only):
```bash
openstack router show demo-router -c id
sudo docker exec neutron_l3_agent ip netns
sudo docker exec neutron_l3_agent ip netns exec qrouter-<router-id> ping -c3 <vm-fixed-ip>
```
If the agent list shows OVN agents, the namespace layout differs; verify the OVN equivalent before relying on this.

---

## Known unknowns to verify

- How the 2025.1 release applies `enable_mariabackup` (reconfigure tag vs full deploy) and the exact restore procedure.
- Tag names and `--limit` behavior for your release.
- `kolla-ansible prune-images` safety flags.
- TLS option names.
- The real external bridge name and whether Kolla created it on `ctrl-node-01` (see the troubleshooting section above).
