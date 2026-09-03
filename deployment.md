# Infrastructure Deployment & Operations Manual (IDOM)
**Project/Cloud Name:** Enterprise Private Cloud Lab (EPCL)  
**Target Environment:** Staging / Production-Simulated Validation Lab  
**Author/Lead Engineer:** Manpreet Kaur 
**Status:** Active / Maintained  

---

## 1. Architectural Topology Overview
This infrastructure acts as a multi-node, decoupled OpenStack cloud environment optimized for high-availability simulations, day-2 observability, independent distributed storage scalability, and gate-testing via a native Zuul CI/CD pipeline.

### Network Overview

| Layer / Network | Component Details |
| :--- | :--- |
| **External / Provider Network** | Connected to all node interfaces for external traffic access |
| **Management Network** | `10.10.10.0/24` — Handles cluster control, API calls, and internal services |
| **Storage Network** | `192.168.50.0/24` — Handles block storage and object replication traffic |

### Node Cluster Overview

| Node Name | Node Role | Network Management IP | Network Storage IP | System RAM |
| :--- | :--- | :--- | :--- | :--- |
| **ctrl-node-01** | Controller | `10.10.10.11` *(Example)* | `192.168.50.11` *(Example)* | 10 GB |
| **comp-node-01** | Compute | `10.10.10.21` *(Example)* | `192.168.50.21` *(Example)* | 6 GB |
| **comp-node-02** | Compute | `10.10.10.22` *(Example)* | `192.168.50.22` *(Example)* | 6 GB |
| **ceph-mon-01**  | External Storage | - | `192.168.50.10` *(Example)* | 6 GB |

### 1.1 Network Interface Mapping
*   **Management Network (`10.10.10.0/24`):** Internal API endpoints, RabbitMQ cluster state sync, MariaDB replication, Zuul-to-Nodepool execution, and Ansible automation execution.
*   **Storage Network (`192.168.50.0/24`):** Dedicated backend data plane for Ceph RBD block I/O traffic, monitor sync, and Nova disk replication.
*   **Provider Network (External Access):** Untagged Layer-2 network interface mapping to OpenvSwitch/OVN providers for infrastructure instance floating IPs.

---

## 2. Prerequisites & Node Provisioning
All underlying infrastructure nodes run **Ubuntu 22.04 LTS / Rocky Linux 9** (Minimal Cloud Core installations) with SSH key authorization configured from the deployment host (`ctrl-node-01`).

### 2.1 Storage Node Block Configuration (`ceph-mon-01`)
The storage engine runs decoupled from the containerized control plane. Ensure physical raw drives are attached unpartitioned:
```bash
# Target confirmation on storage node
\$ lsblk
NAME    MAJ:MIN RM  SIZE RO TYPE MOUNTPOINTS
sda       8:0    0   40G  0 disk /           # Operating System
sdb       8:16   0   50G  0 disk             # Raw Target: Ceph OSD 1
sdc       8:32   0   50G  0 disk             # Raw Target: Ceph OSD 2
```

---

## 3. Storage Layer Deployment (Cephadm Manual)
Executed independently of the OpenStack orchestrator to enforce lifecycle separation between the compute plane and the storage plane.

### 3.1 Cluster Bootstrapping & Topology Modification
1. Initialize the modern containerized monitor engine on the storage network interface:
   ```bash
   sudo cephadm bootstrap --mon-ip 192.168.50.40
   ```
2. Re-engineer the default enterprise CRUSH map structure to safely permit local-OSD level resilience without host-level hardware duplication:
   ```bash
   ceph osd crush rule create-replicated cloud_local_rule default osd
   ```
3. Provision raw blocks into the active storage topology:
   ```bash
   sudo ceph orch apply osd --all-available-devices
   ```

### 3.2 OpenStack Logical Pool Allocation
Create isolated backend structures explicitly bound to the modified OSD structural rules, reducing replication boundaries to fit lab footprints while maintaining strict tenant bounds:
```bash
for pool in images volumes vms; do
    ceph osd pool create \$pool 64 64 replicated cloud_local_rule
    ceph osd pool set \$pool size 2
    ceph osd pool set \$pool min_size 1
    rbd pool init \$pool
done
```

### 3.3 Authorization Keyring Management
Generate cryptographically isolated system user contexts for incoming OpenStack service connections:
```bash
ceph auth get-or-create client.glance mon 'profile rbd' osd 'profile rbd pool=images'
ceph auth get-or-create client.cinder mon 'profile rbd' osd 'profile rbd pool=volumes, profile rbd pool=images'
ceph auth get-or-create client.nova   mon 'profile rbd' osd 'profile rbd pool=vms,     profile rbd pool=volumes'
```

---

## 4. Cloud Control Plane Orchestration (Kolla-Ansible)
Orchestrated via containerized service boundaries managed by Ansible declarative structures.

### 4.1 Configuration Ingestion Structure
The external storage keyrings and custom-generated minimal `ceph.conf` configurations are injected into the respective runtime directory mappings on the deployer node prior to engine runtime execution:
/etc/kolla/config/├── cinder/│   ├── ceph.conf│   └── ceph.client.cinder.keyring├── glance/│   ├── ceph.conf│   └── ceph.client.glance.keyring└── nova/├── ceph.conf└── ceph.client.nova.keyring
### 4.2 Production Engineering Settings (`/etc/kolla/globals.yml`)
The core environment properties are mapped to implement external storage engines and enable advanced monitoring tools:
```yaml
---
kolla_base_distro: "ubuntu"
kolla_install_type: "source"
openstack_release: "2023.2" # Bobcat

# Network Fabric Bindings
network_interface: "eth0"       # Management Network
kolla_internal_vip_address: "10.10.10.254"
tunnel_interface: "eth1"        # VXLAN/Geneve Data Overlay

# Enterprise Storage Integration (Decoupled Ceph RBD)
enable_ceph: "no"
ceph_backend_external: "yes"
glance_backend_ceph: "yes"
cinder_backend_ceph: "yes"
nova_backend_ceph: "yes"

# Observability Matrix Configuration
enable_prometheus: "yes"
enable_grafana: "yes"
enable_fluentd: "yes"
```

### 4.3 Deployment Execution Pipeline
Validate connectivity matrices and apply systemic configurations across the infrastructure nodes:
```bash
# Step 1: Validate node credentials and software requirements
kolla-ansible -i ./multinode bootstrap-servers

# Step 2: Perform configuration dependency checks
kolla-ansible -i ./multinode prechecks

# Step 3: Pull and launch containerised OpenStack services
kolla-ansible -i ./multinode deploy
```

---

## 5. Continuous Integration (Zuul & Nodepool Setup)
To match OpenStack upstream QA/Gate standards, a local **Zuul (v3+)** and **Nodepool** engine is collocated on the utility/storage tier to run automated patchset testing against custom Tacker/OpenStack playbooks.

### 5.1 Architecture Stack
*   **Zuul Scheduler & Web:** Manages pipeline execution loops, GitHub/Gerrit webhooks, and job dispatch orchestration.
*   **Nodepool Launcher:** Communicates via the OpenStack API on `ctrl-node-01` to dynamically spin up ephemeral testing instances, passing them to Zuul execution drivers.
*   **Gearman & ZooKeeper:** Manages internal distributed queuing.

### 5.2 Nodepool Cloud Hook Configuration (`/etc/nodepool/nodepool.yaml`)
Nodepool targets our local private cloud control plane to request testing hypervisors:
```yaml
elements-dir: /etc/nodepool/elements
images-dir: /var/lib/nodepool/images

providers:
  - name: local-openstack-cloud
    cloud: kolla-admin-context
    boot-timeout: 300
    pools:
      - name: main-pool
        max-servers: 2
        networks:
          - private
        labels:
          - name: zuul-worker-ubuntu
            image: ubuntu-2204-minimal
            flavor: m1.small
            key-name: nodepool_rsa
```

### 5.3 Sample Project Pipeline Gate (`zuul.yaml`)
Simulated upstream validation logic configured inside testing application repositories:
```yaml
- job:
    name: tacker-functional-gate
    parent: base
    description: Executes unit and functional validation gates for Tacker ETSI-MANO.
    run: playbooks/tacker-gate-run.yaml
    nodeset:
      nodes:
        - name: test-node
          label: zuul-worker-ubuntu

- pipeline:
    name: gate
    manager: dependent
    trigger:
      github.com:
        - event: pull_request
          action: comment
          comment: (?i)^\s*reverify\s*\$
    success:
      github.com:
        - merge: true
```

---

## 6. Operational Playbooks & Day-2 Scenarios

### 6.1 Verifying Live Migration Mechanics
Compute environments can seamlessly transition compute runtimes with zero physical storage replication overhead across compute nodes because data is stored on external Ceph nodes:
```bash
# Execute hypervisor evacuation validation
openstack server migrate --live-migration --host comp-node-02.local <target-instance-uuid>
```

### 6.2 Emergency Storage Maintenance Simulation
If an OSD reports logical health failure, the storage engine re-maps blocks autonomously without manual intervention. To simulate an operational failure:
```bash
# Simulate a drive failure by stopping an active daemon
sudo ceph orch daemon stop osd.0

# Verify cluster data balancing and recovery progress
ceph -s
```

---

## 7. Production Troubleshooting & Diagnostics Matrix

Because OpenStack components are entirely containerised via Kolla-Ansible, standard `systemctl` commands do not apply to individual service actors. Use this diagnostic matrix during incident response.

### 7.1 Key Log Storage Locations
*   **OpenStack Core Services:** `/var/log/kolla/` on control and compute nodes (Structured by subservice directories: `nova/`, `neutron/`, `glance/`, `cinder/`).
*   **Ceph Cluster Daemons:** Access via `sudo ceph log last` or under `/var/log/ceph/` on `ceph-mon-01`.
*   **Zuul & Nodepool Execution Engine:** `/var/log/zuul/` and `/var/log/nodepool/` on the execution host.

### 7.2 Scenario A: Glance Image Upload Fails with `HTTP 500` (Ceph Auth Mismatch)
*   **Symptom:** Running `openstack image create` prints an internal server error.
*   **Root Cause Isolation Execution:**
    1. Log into the active controller node and tail the Glance API container logs:
       ```bash
       sudo docker logs glance_api 2>&1 | grep -i rbd
       ```
    2. Look for `RADOS permission denied` or `error connecting to the cluster`.
*   **Remediation Steps:**
    *   Verify the `/etc/kolla/config/glance/ceph.client.glance.keyring` file exists on the deployer node and contains **zero leading tabs**.
    *   Check that the file ownership allows permissions inside the container.
    *   Re-trigger configuration copying via: `kolla-ansible -i ./multinode deploy --tags glance`

### 7.3 Scenario B: Live Migration Fails with `MigrationPreCheckError` (Nova Libvirt Configuration)
*   **Symptom:** Live migration fails instantaneously before moving runtime bytes.
*   **Root Cause Isolation Execution:**
    1. Check target compute node (`comp-node-02`) Libvirt logs:
       ```bash
       sudo docker logs nova_libvirt | tail -n 100
       ```
    2. If logs throw `Secret not found: client.nova authentication failure`, Nova cannot find the specific Ceph secret token mapping required by Libvirt.
*   **Remediation Steps:**
    *   Kolla-Ansible automatically generates an internal unique UUID identifier key (`ceph_backend_ceph_v2_secret_uuid`) to pass the data channel seamlessly. Ensure this variable is shared identically between both Compute Nodes in your override files.

### 7.4 Scenario C: Nodepool Stays in `building` State and Fails to Launch Workers
*   **Symptom:** Zuul jobs queue indefinitely because Nodepool cannot instantiate hypervisors.
*   **Root Cause Isolation Execution:**
    1. Review the Nodepool launcher log trace:
       ```bash
       tail -f /var/log/nodepool/launcher.log
       ```
    2. Look for `QuotaError: Volume limit exceeded` or `OverQuotaClient`.
*   **Remediation Steps:**
    *   Your local cloud environment enforces specific default resource tenant limits. Elevate Cinder/Nova resource allocation policies for the Zuul-tenant pool account:
       ```bash
       openstack quota set --volumes 20 --gigabytes 500 --cores 20 <zuul-project-uuid>
       ```
