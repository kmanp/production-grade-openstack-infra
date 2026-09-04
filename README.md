# production-grade-openstack-infra

Production-grade multi-node OpenStack cluster engineered via Kolla-Ansible with a decoupled external Ceph cluster managed by Cephadm. Features integrated OVN networking, Prometheus/Grafana observability, and an upstream-aligned Zuul v3 CI/CD gate pipeline.

## 🛠️ Infrastructure Overview & Engineering Highlights

This repository contains the complete Infrastructure-as-Code (IaC) configuration and operational documentation for a multi-node, production-simulated OpenStack private cloud environment. 

### Key Engineering Artifacts Included:
*   **Decoupled Control & Storage Planes:** Isolation of the compute plane from the stateful storage tier using external Ceph pools.
*   **Upstream-Aligned CI/CD Gate:** Integrated Zuul v3 and Nodepool framework simulating open-source enterprise testing workflows.
*   **Containerised OpenStack Orchestration:** Automated server bootstrapping, structural pre-checks, and container lifecycle mapping via Kolla-Ansible.
*   **Enterprise Observability Platform:** Integrated Prometheus TSDB monitoring engines paired with native Grafana metrics visualization.

### 📊 Automated Software Stack Matrix
*   **Host Virtualisation Engine:** Oracle VM VirtualBox (v7.0+)
*   **Base Cluster Operating System:** Ubuntu Server 24.04 LTS (Noble Numbat)
*   **Orchestration Framework:** Kolla-Ansible (v18.0+)
*   **Cloud Control Plane Release:** OpenStack 2025.1 (Epoxy) [SLURP Release]
*   **Decoupled Storage Engine:** Ceph (v18.2+ Reef / v19.2+ Squid via Cephadm)
*   **Continuous Integration Engine:** Zuul (v3+) & Nodepool Integration
