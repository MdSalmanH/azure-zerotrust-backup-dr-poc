# Zero-Trust Multi-Cloud Backup & SAP HANA Disaster Recovery (DR) PoC

An enterprise-grade Backup and Disaster Recovery Proof of Concept provisioned and audited end-to-end via **Azure CLI** in **Central India (Primary)** with **South India (DR Paired Region)** replication. Designed around real-world SAP HANA production backup policies and mapped cleanly across **Azure, AWS, and GCP**.

---

## Architecture Diagram

```mermaid
flowchart TB
    subgraph CI["Primary Region: Central India (rg-cloud-poc-backup)"]
        subgraph VNET["VNet: vnet-cloud-poc-ci (10.1.0.0/16) | Zero-Inbound NSG (SSH/RDP Blocked)"]
            LVM["Linux VM (Ubuntu 24.04)<br/>snet-linux-az1 | Managed Identity<br/>CMK OS Disk | Portless Run Command"]
            WVM["Windows VM (Server 2022)<br/>snet-win-az2 | Managed Identity<br/>CMK OS Disk | VSS Stable"]
        end

        KV["Azure Key Vault (RBAC + Purge Protection)<br/>CMK + Disk Encryption Set"]
        POLICY{"SAP HANA 14 TB<br/>Policy Dispatcher"}
        SNAP["CMK Incremental Disk Snapshot<br/>(snap-poc-linux-20261221-0544)"]
        RSV["Recovery Services Vault (rsv-cloud-poc-ci)<br/>Geo-Redundant + CRR + 14-Day Soft Delete"]
        ST["Backup Storage (stcloudpocsalman26)<br/>Standard_GRS | Firewall: Deny (2 Subnets)<br/>fs-backup/ | hana/data/ | hana/log/"]
        OBS["Observability & Integrity<br/>backup_status.json + Prometheus .prom<br/>SHA-256 Restore Drill"]
    end

    subgraph SI["DR Paired Region: South India"]
        DR_ST["Geo-Replicated Blob Secondary<br/>Status: Available"]
        DR_RSV["Cross-Region Restore Target<br/>(Azure CRR)"]
    end

    KV -. "CMK Disk Encryption" .-> LVM
    KV -. "CMK Disk Encryption" .-> WVM
    LVM -- "FS-Consistent VM Backup" --> RSV
    WVM -- "VSS App-Consistent Backup" --> RSV
    LVM --> POLICY
    POLICY -- "<= 14 TB Daily or Sunday Full" --> ST
    POLICY -- "> 14 TB (Mon-Sat Incremental)" --> SNAP
    LVM -- "IMDS OAuth Token over Service Endpoint" --> ST
    LVM --> OBS
    ST -- "Async GRS Replication" --> DR_ST
    RSV -- "Cross-Region Replication" --> DR_RSV

```

---

## Key Architectural Pillars

* **Zero-Trust Private Networking:** Deployed Linux (`snet-linux-az1`) and Windows (`snet-win-az2`) VMs inside `vnet-cloud-poc-ci` (`10.1.0.0/16`) with **no Public IPs** and a **zero-inbound NSG** (0 custom inbound rules; Port 22 SSH and Port 3389 RDP completely closed). All guest administration and audits run portlessly via **Azure VM Run Command**.
* **Customer-Managed Encryption (CMK):** Provisioned Azure Key Vault (`kv-cloud-poc-salman`) with **Azure RBAC** and **Purge Protection** enabled, linked via a Disk Encryption Set (`des-cloud-poc-backup`) using least-privilege `Key Vault Crypto Service Encryption User` RBAC.
* **Passwordless Backup Transfers:** Both VMs use **System-Assigned Managed Identities** scoped to `Storage Blob Data Contributor` on `stcloudpocsalman26`, acquiring short-lived OAuth tokens via IMDS (`169.254.169.254`) over `Microsoft.Storage` Service Endpoints—zero static storage keys or SAS tokens stored on disk.
* **SAP HANA 14 TB Policy Split (Production Pattern):**
  * **DB Size <= 14 TB:** Daily Backint streaming backups to `hana/data/` + continuous log backups to `hana/log/`.
  * **DB Size > 14 TB:** Daily CMK incremental cloud snapshots (Mon–Sat) to protect backup windows and storage I/O + one weekly full Backint backup on Sunday (`hana/data/`) + continuous log backups (`hana/log/`).
* **Split FinOps Lifecycle Tiering:**
  * `fs-backup/` and `hana/data/`: Hot -> Cool (30d) -> Archive (90d) -> Delete (365d).
  * `hana/log/`: Hot -> Cool (7d) -> Delete (30d) — **intentionally excluded from Archive tier** to avoid 180-day early-deletion billing penalties and multi-hour rehydration delays during Point-in-Time Recovery (PITR).
* **Ransomware & Cross-Region Resilience:** Configured `rsv-cloud-poc-ci` with `GeoRedundant` storage (locked), **Cross-Region Restore (CRR)** enabled, and **14-day Soft Delete** (`AlwaysON`).

---

## Verified End-to-End Execution Results

| Validation Layer | Resource / Test | Verified Result |
| :--- | :--- | :--- |
| **Zero-Inbound NSG** | `nsg-cloud-poc-private-vm` | `0` custom inbound rules (SSH/RDP blocked) |
| **CMK Disk Encryption** | `kv-cloud-poc-salman` + `des-cloud-poc-backup` | RBAC `True`, Purge Protection `True`, `EncryptionAtRestWithCustomerKey` |
| **Cross-Region Storage** | `stcloudpocsalman26` (`Standard_GRS`) | Firewall `Deny` (2 private subnets), South India secondary `available` |
| **Vault VM Backups** | `rsv-cloud-poc-ci` (`DefaultPolicy`) | `vm-cloud-poc-win-01` (41m 17s, VSS) & `vm-cloud-poc-linux-01` (26m 17s) `Completed` |
| **>14 TB Daily Pattern** | `snap-poc-linux-20261221-0544` | `Incremental: True`, CMK-encrypted, `Succeeded` |
| **Passwordless Uploads** | `fs-backup/`, `hana/data/`, `hana/log/` | All 3 streams returned `HTTP 201 Created` via IMDS Managed Identity |
| **Restore & Integrity** | Automated private restore drill | SHA-256 `MATCH` (`96a67d24...4f7d5`), `backup_job_status = 1` |

---

## Multi-Cloud Architecture Mapping (Azure vs. AWS vs. GCP)

| Capability | Microsoft Azure (Built Here) | Amazon Web Services (AWS) | Google Cloud Platform (GCP) |
| :--- | :--- | :--- | :--- |
| **Private Network & Storage Route** | VNet + `Microsoft.Storage` Service Endpoint | VPC + S3 Gateway VPC Endpoint | VPC + Private Google Access |
| **Zero-Inbound Firewall** | Network Security Group (NSG) | Security Groups + NACLs | VPC Firewall Rules |
| **Customer-Managed Keys** | Key Vault (Purge Protection) + DES | AWS KMS (CMK) + EBS Encryption | Cloud KMS (CMEK) |
| **Passwordless VM Identity** | System-Assigned Managed Identity (IMDS) | IAM Instance Profile / Role (IMDSv2) | VM Service Account (Metadata Server) |
| **Portless Remote Execution** | Azure VM Run Command | AWS Systems Manager (SSM Run Command) | OS Config / IAP Tunnel |
| **Geo-Replicated Object Storage** | Blob Storage `Standard_GRS` + Lifecycle | Amazon S3 + CRR + S3 Lifecycle | Cloud Storage Dual-Region + Lifecycle |
| **Managed Backup & Cross-Region DR** | Recovery Services Vault (GRS + CRR) | AWS Backup (Cross-Region Copy) | Google Cloud Backup and DR Service |

---

## Repository Contents

* **`audit_poc_end_to_end.sh`** — Read-only Azure CLI audit script that verifies all 8 architecture layers (networking, CMK, GRS storage, lifecycle rules, RSV jobs/recovery points, CMK snapshot, live in-guest IMDS uploads, Windows VSS, SHA-256, and Prometheus metrics).
* **`poc_audit_report.txt`** — Captured terminal verification output from the full end-to-end CLI audit (with account IDs scrubbed).
* **`poc_infra_template.json`** — Exported Azure Resource Manager (ARM) infrastructure blueprint of `rg-cloud-poc-backup`.
* **[Lab Notes & Engineering Log (Wiki)](https://github.com/MdSalmanH/azure-zerotrust-backup-dr-poc/wiki)** — CLI runbook, troubleshooting notes, design trade-offs, and future iterations.
---

## Enterprise Production Hardening Roadmap

To promote this Free-Trial PoC into enterprise production, the following controls are added:
1. **Immutable Vault (WORM) + Multi-User Authorization (MUA):** Lock vault immutability and require secondary Security Admin approval via Azure Resource Guard before destructive backup changes.
2. **Private Endpoints + Private DNS:** Upgrade from Service Endpoints to Private Endpoints for full private IP isolation across ExpressRoute/VPN hybrid networks.
3. **Selective Disk Backup (SAP HANA FinOps):** Exclude multi-terabyte `/hana/data` disks from VM-level backups when database-native Backint/storage snapshots already protect the DB layer.
4. **Multi-Zone HA & Secondary-Region Key Vault:** Deploy across Availability Zones behind an Internal Load Balancer (with SAP HANA System Replication + Pacemaker) and pair a South India Key Vault/DES for CMK continuity during DR failover.
5. **CI/CD IaC Deployment:** Convert the exported ARM template into modular Terraform/Bicep pipelines with automated drift detection.
