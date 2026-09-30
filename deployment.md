# Infrastructure Deployment & Operations Manual (IDOM)
**Project/Cloud Name:** Enterprise Private Cloud Lab (EPCL)  
**Target Environment:** Staging / Production-Simulated Validation Lab  
**Author/Lead Engineer:** Manpreet Kaur 
**Status:** Active / Maintained  

---

## Architectural Topology Overview
This infrastructure acts as a multi-node, decoupled OpenStack cloud environment optimized for high-availability simulations, day-2 observability, independent distributed storage scalability, and gate-testing via a native Zuul CI/CD pipeline.

### Network Architecture
To mimic an enterprise data center fabric on a single physical host, VirtualBox must be configured with isolated Layer-2 network domains before provisioning the operating systems. 

We will define four distinct network planes to mirror a true production deployment:

| Network Name (VirtualBox Type) | Subnet / CIDR | Purpose | Promiscuous Mode |
| :--- | :--- | :--- | :--- |
| **VirtualBox Host-Only Ethernet Adapter (Host-Only)** | `10.10.10.0/24` | Management & Control Plane: Kolla-Ansible, OpenStack internal APIs, Keepalived VIP, SSH management, and Zuul CI traffic. | Deny |
| **VirtualBox Host-Only Ethernet Adapter #2 (Host-Only)** | `192.168.50.0/24` | Storage Data Fabric: Ceph public/cluster replication traffic, Cinder volumes, and Nova ephemeral disk traffic. | Deny |
| **ovn-provider (Internal)** | No IP on Host | Provider / External Network: Bridges OVN virtual routers to the physical world for floating IPs. | Allow All |
| **NAT (NAT Network)** | Dynamic | Internet Gateway: Used solely to fetch Docker containers, APT/YUM packages, and upstream updates. | Deny |

Note: For ovn-provider, do not assign an IP on the VirtualBox side. OpenStack Neutron/OVN will control this layer natively.

---

## Node Cluster Overview

| Node Name | Node Role | Network Management IP | Network Storage IP | System RAM |
| :--- | :--- | :--- | :--- | :--- |
| **ctrl-node-01** | Controller | `10.10.10.11` | `192.168.50.11` | 10 GB |
| **comp-node-01** | Compute | `10.10.10.21` | `192.168.50.21` | 6 GB |
| **comp-node-02** | Compute | `10.10.10.22` | `192.168.50.22` | 6 GB |
| **ceph-mon-01** | External Storage | *Disabled* | `192.168.50.10` | 6 GB |

---

## VirtualBox Adapter Mapping Per Node

To ensure seamless execution of your Kolla-Ansible and Cephadm deployment playbooks, configure the hardware network adapters in VirtualBox in the exact same sequence for every node.

### 🎛️ Controller Node (`ctrl-node-01`)
* **Adapter 1:** NAT Network $\rightarrow$ *Internet Access (Gateway)*
* **Adapter 2:** Host-Only (`VirtualBox Host-Only Ethernet Adapter.`) $\rightarrow$ *Management IP: `10.10.10.11`*
* **Adapter 3:** Host-Only (`VirtualBox Host-Only Ethernet Adapter #2`) $\rightarrow$ *Storage IP: `192.168.50.11`*
* **Adapter 4:** Internal Network (`ovn-provider`) $\rightarrow$ *No IP Assigned (Bound to OVN `br-ex`)*

### 💻 Compute Nodes (`comp-node-01` & `comp-node-02`)
* **Adapter 1:** NAT Network $\rightarrow$ *Internet Access (Gateway)*
* **Adapter 2:** Host-Only (`VirtualBox Host-Only Ethernet Adapter`) $\rightarrow$ *Management IPs: `10.10.10.21` / `10.10.10.22`*
* **Adapter 3:** Host-Only (`VirtualBox Host-Only Ethernet Adapter #2`) $\rightarrow$ *Storage IPs: `192.168.50.21` / `192.168.50.22`*
* **Adapter 4:** Internal Network (`ovn-provider`) $\rightarrow$ *No IP Assigned (Bound to OVN Data Path, Promiscuous: **Allow All**)*

### 🗄️ Storage Node (`ceph-mon-01`)
* **Adapter 1:** NAT Network $\rightarrow$ *Internet Access (Gateway)*
* **Adapter 2:** *Disabled*
* **Adapter 3:** Host-Only (`VirtualBox Host-Only Ethernet Adapter #2`) $\rightarrow$ *Storage IP: `192.168.50.10`*
* **Adapter 4:** *Disabled*

### Critical Configuration Step: OVN Promiscuous Mode
OVN generates dynamic MAC addresses for virtual routers and instances; VirtualBox will drop the traffic by default if it originates from an unknown MAC address.
For Adapter 4 (ovn-provider) on your Controller and Compute nodes, change promiscuous mode from Deny to Allow All.

### Guest OS Static IP Configuration (Netplan Blueprint)
Apply static IP addresses on the guest operating systems to ensure consistent node discovery during `kolla-ansible` execution pipelines. 

Below is the standard production declarative template for Ubuntu `/etc/netplan/00-installer-config.yaml`. Match the exact IP bindings detailed in the architecture mapping matrix.

```yaml
network:
  version: 2
  ethernets:
    enp0s3: # Interface mapped to NAT
      dhcp4: true
    enp0s8: # Interface mapped to Management (VirtualBox Host-Only Ethernet Adapter)
      dhcp4: false
      addresses:
        - 10.10.10.XX/24 # Replace with specific Node Management IP
    enp0s9: # Interface mapped to Storage (VirtualBox Host-Only Ethernet Adapter #2) - Omit on ctrl-node-01
      dhcp4: false
      addresses:
        - 192.168.50.XX/24 # Replace with specific Node Storage IP


```
Execute structural validation checks and bring the network interfaces online:
```bash
sudo netplan generate
sudo netplan try
sudo netplan apply
```
---

## Prerequisites & Node Provisioning
All underlying infrastructure nodes run **Ubuntu 24.04 LTS** (Minimal Cloud Core installations) with SSH key authorization configured from the deployment host (`ctrl-node-01`).

### Harden Base OS on each node
On each node, upgrade the OS, set unique hostnames, and populate /etc/hosts on every node with all 4 management IPs + hostnames so name resolution works without DNS. Install and enable chrony for time sync — Ceph and OpenStack services are very sensitive to clock drift.
Run the [harden-node script][harden-node] to compile assets.

<!-- Reference definition at the bottom -->
[harden-node]: ./harden-node.sh

### Enable Passwordless SSH Access
Setting up passwordless SSH access allows you to log into a remote server securely using cryptographic keys instead of typing a password.
On the deployment node (ctrl-node-01), generate an SSH key pair there and copy the public key to all 4 nodes, including itself. 
Kolla-Ansible drives everything over SSH, so this must work cleanly before moving on.
Run the [setup-ssh-keys][setup-ssh-keys] on the controller node.

<!-- Reference definition at the bottom -->
[setup-ssh-keys]: ./setup-ssh-keys.sh

### Storage Node Block Configuration (`ceph-mon-01`)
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

## Storage Layer Deployment (Cephadm Manual)
Executed independently of the OpenStack orchestrator to enforce lifecycle separation between the compute plane and the storage plane.

### Cluster Bootstrapping & Topology Modification
1. Initialize the modern containerized monitor engine on the storage network interface:
   ```bash
   sudo cephadm bootstrap --mon-ip 192.168.50.10
   ```
2. Re-engineer the default enterprise CRUSH map structure to safely permit local-OSD level resilience without host-level hardware duplication:
   ```bash
   ceph osd crush rule create-replicated cloud_local_rule default osd
   ```
3. Provision raw blocks into the active storage topology:
   ```bash
   sudo ceph orch apply osd --all-available-devices
   ```

### OpenStack Logical Pool Allocation
Create isolated backend structures explicitly bound to the modified OSD structural rules, reducing replication boundaries to fit lab footprints while maintaining strict tenant bounds:
```bash
for pool in images volumes vms; do
    ceph osd pool create \$pool 64 64 replicated cloud_local_rule
    ceph osd pool set \$pool size 2
    ceph osd pool set \$pool min_size 1
    rbd pool init \$pool
done
```

### Authorization Keyring Management
Generate cryptographically isolated system user contexts for incoming OpenStack service connections:
```bash
ceph auth get-or-create client.glance mon 'profile rbd' osd 'profile rbd pool=images'
ceph auth get-or-create client.cinder mon 'profile rbd' osd 'profile rbd pool=volumes, profile rbd pool=images'
ceph auth get-or-create client.nova   mon 'profile rbd' osd 'profile rbd pool=vms,     profile rbd pool=volumes'
```

Run the [deploy-ceph-external][deploy-ceph-external] on the controller node.

<!-- Reference definition at the bottom -->
[deploy-ceph-external]: ./deploy-ceph-external.sh

### Configuration Ingestion Structure
The external storage keyrings and custom-generated minimal `ceph.conf` configurations are injected into the respective runtime directory mappings on the deployer node before engine runtime execution:
/etc/kolla/config/├── cinder/│   ├── ceph.conf│   └── ceph.client.cinder.keyring├── glance/│   ├── ceph.conf│   └── ceph.client.glance.keyring└── nova/├── ceph.conf└── ceph.client.nova.keyring

---

## Cloud Control Plane Orchestration (Kolla-Ansible)
Orchestrated via containerized service boundaries managed by Ansible declarative structures.

### Install Deployment Tools on Controller
Install Ansible (dependencies) and Kolla-Ansible packages on the Controller node (ctrl-node-01). Create a virtual environment, then install 'ansible-core>=2.16,<2.17' and kolla-ansible==18.* matching the 2025.1 Epoxy release. This node orchestrates the rest; you don't install Kolla-Ansible on compute nodes. 
Run the [install-kolla-ansible][install-kolla-ansible] on the controller node.

<!-- Reference definition at the bottom -->
[install-kolla-ansible]: ./install-kolla-ansible.sh

Configure Kolla inventory and 'global.yaml' by running [configure-kolla-inventory][configure-kolla-inventory].
<!-- Reference definition at the bottom -->
[configure-kolla-inventory]: ./configure-kolla-inventory.sh

### Production Engineering Settings (`/etc/kolla/globals.yml`)
The core environment properties are mapped to implement external storage engines and enable advanced monitoring tools:
```yaml
---
kolla_base_distro: "ubuntu"
kolla_install_type: "source"
openstack_release: "2025.1" # Epoxy

# Network Fabric Bindings
network_interface: "enp0s8"       # Management Network
kolla_internal_vip_address: "10.10.10.XXX"
tunnel_interface: "enp0s9"        # VXLAN/Geneve Data Overlay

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

### Deployment Execution Pipeline
Validate connectivity matrices and apply systemic configurations across the infrastructure nodes:
```bash
# Step 1: Validate node credentials and software requirements
kolla-ansible -i ./multinode bootstrap-servers

# Step 2: Perform configuration dependency checks
kolla-ansible -i ./multinode prechecks

# Step 3: Pull and launch containerised OpenStack services
kolla-ansible -i ./multinode deploy
```
Run [deploy-openstack][deploy-openstack].
<!-- Reference definition at the bottom -->
[deploy-openstack]: ./deploy-openstack.sh


---

## Continuous Integration (Zuul & Nodepool Setup)
To match OpenStack upstream QA/Gate standards, a local **Zuul (v3+)** and **Nodepool** engine is collocated on the utility/storage tier to run automated patchset testing against custom Tacker/OpenStack playbooks.

### Architecture Stack
*   **Zuul Scheduler & Web:** Manages pipeline execution loops, GitHub/Gerrit webhooks, and job dispatch orchestration.
*   **Nodepool Launcher:** Communicates via the OpenStack API on `ctrl-node-01` to dynamically spin up ephemeral testing instances, passing them to Zuul execution drivers.
*   **Gearman & ZooKeeper:** Manages internal distributed queuing.

### Nodepool Cloud Hook Configuration (`/etc/nodepool/nodepool.yaml`)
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

### Sample Project Pipeline Gate (`zuul.yaml`)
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

## Operational Playbooks & Day-2 Scenarios

### Verifying Live Migration Mechanics
Compute environments can seamlessly transition compute runtimes with zero physical storage replication overhead across compute nodes because data is stored on external Ceph nodes:
```bash
# Execute hypervisor evacuation validation
openstack server migrate --live-migration --host comp-node-02.local <target-instance-uuid>
```

### Emergency Storage Maintenance Simulation
If an OSD reports logical health failure, the storage engine re-maps blocks autonomously without manual intervention. To simulate an operational failure:
```bash
# Simulate a drive failure by stopping an active daemon
sudo ceph orch daemon stop osd.0

# Verify cluster data balancing and recovery progress
ceph -s
```

---

## Production Troubleshooting & Diagnostics Matrix

Because OpenStack components are entirely containerised via Kolla-Ansible, standard `systemctl` commands do not apply to individual service actors. Use this diagnostic matrix during incident response.

### Key Log Storage Locations
*   **OpenStack Core Services:** `/var/log/kolla/` on control and compute nodes (Structured by subservice directories: `nova/`, `neutron/`, `glance/`, `cinder/`).
*   **Ceph Cluster Daemons:** Access via `sudo ceph log last` or under `/var/log/ceph/` on `ceph-mon-01`.
*   **Zuul & Nodepool Execution Engine:** `/var/log/zuul/` and `/var/log/nodepool/` on the execution host.

### Scenario A: Glance Image Upload Fails with `HTTP 500` (Ceph Auth Mismatch)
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

### Scenario B: Live Migration Fails with `MigrationPreCheckError` (Nova Libvirt Configuration)
*   **Symptom:** Live migration fails instantaneously before moving runtime bytes.
*   **Root Cause Isolation Execution:**
    1. Check target compute node (`comp-node-02`) Libvirt logs:
       ```bash
       sudo docker logs nova_libvirt | tail -n 100
       ```
    2. If logs throw `Secret not found: client.nova authentication failure`, Nova cannot find the specific Ceph secret token mapping required by Libvirt.
*   **Remediation Steps:**
    *   Kolla-Ansible automatically generates an internal unique UUID identifier key (`ceph_backend_ceph_v2_secret_uuid`) to pass the data channel seamlessly. Ensure this variable is shared identically between both Compute Nodes in your override files.

### Scenario C: Nodepool Stays in `building` State and Fails to Launch Workers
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
