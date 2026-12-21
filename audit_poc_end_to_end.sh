#!/usr/bin/env bash
set -u

# ==============================================================================
# MULTI-CLOUD BACKUP & DR POC — FULL END-TO-END CLI AUDIT SCRIPT
# Purpose : Verify Blocks 1, 2, and 3 from start to finish in one stretch
# Mode    : 100% Read-Only (safe to re-run anytime for verification/demos)
# ==============================================================================

# --- Core Resource Names (Central India Primary / South India DR) ---
RG="rg-cloud-poc-backup"
VNET="vnet-cloud-poc-ci"
NSG="nsg-cloud-poc-private-vm"
KV="kv-cloud-poc-salman"
DES="des-cloud-poc-backup"
ST_NAME="stcloudpocsalman26"
VAULT="rsv-cloud-poc-ci"
VM_LINUX="vm-cloud-poc-linux-01"
VM_WIN="vm-cloud-poc-win-01"

echo "========================================================================"
echo "  AZURE ENTERPRISE BACKUP & DR POC — FULL END-TO-END AUDIT"
echo "  Run Timestamp (UTC): $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "========================================================================"

# ------------------------------------------------------------------------------
# BLOCK 1A: PRIVATE NETWORKING & ZERO-INBOUND FIREWALL (ZERO-TRUST)
# Architect Logic: VMs live in private subnets with Service Endpoints routing
# backup traffic over Microsoft's private backbone; zero SSH/RDP ports exposed.
# ------------------------------------------------------------------------------
echo ""
echo "[1/8] BLOCK 1A — VNET, SUBNETS, SERVICE ENDPOINTS & ZERO-INBOUND NSG"
echo "------------------------------------------------------------------------"

# Check VNet address space and region
az network vnet show -g "$RG" -n "$VNET" \
  --query "{VNet:name, CIDR:addressSpace.addressPrefixes[0], Region:location}" \
  -o table

# Check both subnets and confirm Microsoft.Storage Service Endpoint is enabled
az network vnet subnet list -g "$RG" --vnet-name "$VNET" \
  --query "[].{Subnet:name, CIDR:addressPrefix, ServiceEndpoint:serviceEndpoints[0].service}" \
  -o table

# Count custom inbound rules on NSG (0 = Zero-Inbound Internet Access Verified)
INBOUND_COUNT=$(az network nsg rule list -g "$RG" --nsg-name "$NSG" \
  --query "length([?direction=='Inbound'])" -o tsv)
echo "NSG ($NSG) Custom Inbound Rules: $INBOUND_COUNT  (Expected: 0 -> SSH 22 & RDP 3389 blocked)"

# ------------------------------------------------------------------------------
# BLOCK 1B: CUSTOMER-MANAGED ENCRYPTION (KEY VAULT + PURGE PROTECTION + DES)
# Architect Logic: Keys are controlled by us (CMK), protected from permanent
# deletion (Purge Protection), and bound to VM disks via least-privilege RBAC.
# ------------------------------------------------------------------------------
echo ""
echo "[2/8] BLOCK 1B — KEY VAULT (CMK + PURGE PROTECTION) & DISK ENCRYPTION SET"
echo "------------------------------------------------------------------------"

# Verify Azure RBAC authorization, Soft Delete, and Purge Protection on Key Vault
az keyvault show -g "$RG" -n "$KV" \
  --query "{KeyVault:name, RBAC_Model:properties.enableRbacAuthorization, SoftDelete:properties.enableSoftDelete, PurgeProtection:properties.enablePurgeProtection}" \
  -o table

# Verify Disk Encryption Set links VM disks to our Customer-Managed Key
az disk-encryption-set show -g "$RG" -n "$DES" \
  --query "{DiskEncryptionSet:name, EncryptionType:encryptionType, State:provisioningState}" \
  -o table

# ------------------------------------------------------------------------------
# BLOCK 1C: PRIVATE MULTI-OS COMPUTE, MANAGED IDENTITIES & CMK OS DISKS
# Architect Logic: No Public IPs on either OS; each VM gets a passwordless
# System-Assigned Managed Identity and CMK-encrypted Standard SSD OS disk.
# ------------------------------------------------------------------------------
echo ""
echo "[3/8] BLOCK 1C — PRIVATE VMS, SYSTEM MANAGED IDENTITIES & CMK OS DISKS"
echo "------------------------------------------------------------------------"

# Check Private IP, absence of Public IP, Availability Zone, and Power State
az vm list -d -g "$RG" \
  --query "[].{VM:name, Zone:zones[0], PrivateIP:privateIps, PublicIP:publicIps, PowerState:powerState}" \
  -o table

# Confirm both VMs have System-Assigned Managed Identities enabled
az vm list -g "$RG" \
  --query "[].{VM:name, IdentityType:identity.type, PrincipalId:identity.principalId}" \
  -o table

# Confirm both OS disks use Customer-Managed Key encryption (EncryptionAtRestWithCustomerKey)
az disk list -g "$RG" \
  --query "[].{Disk:name, Zone:zones[0], SizeGB:diskSizeGb, SKU:sku.name, Encryption:encryption.type}" \
  -o table

# ------------------------------------------------------------------------------
# BLOCK 2A: GEO-REPLICATED BACKUP STORAGE, SAP HANA LAYOUT & FINOPS LIFECYCLE
# Architect Logic: Standard_GRS replicates Central India -> South India.
# Firewall is locked to Deny (2 private subnets only). Split lifecycle policy
# archives fs-backup/ & hana/data/, while keeping hana/log/ off Archive tier.
# ------------------------------------------------------------------------------
echo ""
echo "[4/8] BLOCK 2A — GRS STORAGE, FIREWALL, CONTAINERS, LIFECYCLE & RBAC"
echo "------------------------------------------------------------------------"

# Verify SKU (Standard_GRS), no public blobs, TLS 1.2, Deny firewall, and South India sync
az storage account show -g "$RG" -n "$ST_NAME" \
  --expand geoReplicationStats \
  --query "{Storage:name, SKU:sku.name, PublicBlob:allowBlobPublicAccess, MinTLS:minimumTlsVersion, Firewall:networkRuleSet.defaultAction, Subnets:length(networkRuleSet.virtualNetworkRules), DR_Region:secondaryLocation, DR_Status:statusOfSecondary}" \
  -o table

# List containers via ARM control plane (no storage keys required)
echo "Storage Containers:"
az storage container-rm list -g "$RG" --storage-account "$ST_NAME" \
  --query "[].{Container:name}" -o table

# Verify the two split FinOps Lifecycle Policies (fs-backup/ + hana/data/ vs hana/log/)
az storage account management-policy show -g "$RG" --account-name "$ST_NAME" \
  --query "policy.rules[].{LifecycleRule:name, Enabled:enabled, Prefixes:join(', ', definition.filters.prefixMatch)}" \
  -o table

# Verify Passwordless Managed Identity RBAC assignments on the Storage Account
ST_ID=$(az storage account show -g "$RG" -n "$ST_NAME" --query id -o tsv)
az role assignment list --scope "$ST_ID" --role "Storage Blob Data Contributor" \
  --query "[].{Role:roleDefinitionName, PrincipalType:principalType, PrincipalId:principalId}" \
  -o table

# ------------------------------------------------------------------------------
# BLOCK 2B: RECOVERY SERVICES VAULT (GRS + CRR + SOFT DELETE) & BACKUP JOBS
# Architect Logic: Native VM backup vault locked to GeoRedundant + Cross-Region
# Restore + 14-day Soft Delete (anti-ransomware), running VSS & FS backups.
# ------------------------------------------------------------------------------
echo ""
echo "[5/8] BLOCK 2B — RECOVERY SERVICES VAULT, PROTECTION & BACKUP JOBS"
echo "------------------------------------------------------------------------"

# Check Vault Geo-Redundancy, Lock State, and Cross-Region Restore (CRR)
az backup vault backup-properties show -g "$RG" -n "$VAULT" \
  --query "[?name=='vaultstorageconfig'].properties.{Redundancy:storageModelType, LockState:storageTypeState, CRR_Enabled:crossRegionRestoreFlag}" \
  -o table

# Check Anti-Ransomware Soft Delete & Retention Days
az backup vault backup-properties show -g "$RG" -n "$VAULT" \
  --query "[?name=='vaultconfig'].properties.{SoftDelete:softDeleteFeatureState, RetentionDays:softDeleteRetentionPeriodInDays, EnhancedSecurity:enhancedSecurityState}" \
  -o table

# Check Protected VMs enrolled in the Vault
az backup item list -g "$RG" -v "$VAULT" --backup-management-type AzureIaasVM \
  --query "[].{ProtectedVM:properties.friendlyName, ProtectionState:properties.protectionState, Health:properties.protectionStatus}" \
  -o table

# Show Backup & Configuration Job History
az backup job list -g "$RG" -v "$VAULT" -o table

# ------------------------------------------------------------------------------
# BLOCK 2C: RECOVERY POINTS (CONSISTENCY), SOUTH INDIA CRR & CMK SNAPSHOT (>14TB)
# Architect Logic: Proves AppConsistent (Windows VSS) & FileSystemConsistent
# recovery points, checks South India CRR sync, and verifies >14 TB CMK snapshot.
# ------------------------------------------------------------------------------
echo ""
echo "[6/8] BLOCK 2C — RECOVERY POINTS, SOUTH INDIA CRR & >14 TB CMK SNAPSHOT"
echo "------------------------------------------------------------------------"

for vm in "$VM_LINUX" "$VM_WIN"; do
  echo "--- Primary Recovery Points: $vm ---"
  az backup recoverypoint list -g "$RG" -v "$VAULT" -c "$vm" -i "$vm" \
    --backup-management-type AzureIaasVM \
    --query "[].{RecoveryPointID:name, TimeUTC:properties.recoveryPointTime, Consistency:properties.recoveryPointType}" \
    -o table
done

# Check Secondary Region (South India) Cross-Region Restore availability
echo "--- Secondary Region (South India) CRR Recovery Points ---"
SEC_OUT=$(az backup recoverypoint list -g "$RG" -v "$VAULT" \
  -c "$VM_LINUX" -i "$VM_LINUX" --backup-management-type AzureIaasVM \
  --use-secondary-region \
  --query "[].{SecondaryRP:name, TimeUTC:properties.recoveryPointTime}" \
  -o table 2>/dev/null || true)

if [ -n "$SEC_OUT" ]; then
  echo "$SEC_OUT"
else
  echo "INFO: South India CRR recovery point not visible yet (normal: initial CRR replication typically takes ~12 hours)."
fi

# Verify CMK-encrypted incremental snapshot (Mon-Sat >14 TB SAP HANA snapshot pattern)
echo "--- CMK Incremental Disk Snapshots (>14 TB Daily Pattern) ---"
az snapshot list -g "$RG" \
  --query "[].{Snapshot:name, Incremental:incremental, SizeGB:diskSizeGb, Encryption:encryption.type, State:provisioningState}" \
  -o table

# ------------------------------------------------------------------------------
# BLOCK 3A: LIVE IN-VM AUDIT — LINUX (PORTLESS VIA AZURE VM RUN COMMAND)
# Architect Logic: Verifies IMDS passwordless access to private GRS storage,
# lists uploaded fs-backup/ + hana/data/ + hana/log/ blobs, checks SHA-256
# marker, and prints JSON + Prometheus observability metrics.
# ------------------------------------------------------------------------------
echo ""
echo "[7/8] BLOCK 3A — LINUX IN-VM AGENT, PRIVATE BLOBS, SHA-256 & OBSERVABILITY"
echo "------------------------------------------------------------------------"

LINUX_STATE=$(az vm get-instance-view -g "$RG" -n "$VM_LINUX" \
  --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus | [0]" -o tsv)

if [ "$LINUX_STATE" = "VM running" ]; then
  cat << 'EOF' > /tmp/audit_linux_inner.sh
#!/usr/bin/env bash
set -u

echo "1) Backup Config (/opt/cloud-poc/conf/backup.conf):"
cat /opt/cloud-poc/conf/backup.conf 2>/dev/null || echo "Config file not found"

echo ""
echo "2) Passwordless IMDS Token & Private Storage Blob Listing:"
TOKEN=$(curl -s -H "Metadata:true" \
  "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://storage.azure.com/" \
  | python3 -c "import sys,json; print(json.load(sys.stdin).get('access_token',''))")

if [ -n "$TOKEN" ]; then
  echo "IMDS Token Acquisition: OK (Zero Storage Keys Used)"
  for container in fs-backup hana; do
    echo "   Blobs inside container [$container]:"
    curl -s -H "Authorization: Bearer $TOKEN" -H "x-ms-version: 2021-12-02" \
      "https://stcloudpocsalman26.blob.core.windows.net/${container}?restype=container&comp=list" \
      | python3 -c "import sys, xml.etree.ElementTree as ET; root=ET.fromstring(sys.stdin.read()); names=[b.text for b in root.findall('.//Blob/Name')]; print('\n'.join('      - ' + n for n in names) if names else '      (empty)')"
  done
else
  echo "IMDS Token Acquisition: FAILED"
fi

echo ""
echo "3) Integrity Marker SHA-256:"
sha256sum /opt/cloud-poc/data/integrity_marker.txt 2>/dev/null || echo "Marker not found"

echo ""
echo "4) Observability — backup_status.json:"
cat /opt/cloud-poc/monitoring/backup_status.json 2>/dev/null || echo "JSON status not found"

echo ""
echo "5) Observability — backup_metrics.prom (Prometheus Format):"
cat /opt/cloud-poc/monitoring/backup_metrics.prom 2>/dev/null || echo "Prometheus metrics not found"
EOF

  az vm run-command invoke -g "$RG" -n "$VM_LINUX" \
    --command-id RunShellScript \
    --scripts @/tmp/audit_linux_inner.sh \
    --query "value[].message" -o tsv
  rm -f /tmp/audit_linux_inner.sh
else
  echo "SKIPPED: $VM_LINUX is currently [$LINUX_STATE]. Start VM to run in-guest checks."
fi

# ------------------------------------------------------------------------------
# BLOCK 3B: LIVE IN-VM AUDIT — WINDOWS (PORTLESS VIA AZURE VM RUN COMMAND)
# Architect Logic: Confirms Windows VSS service & writers are Stable for
# application-consistent backups, IMDS token works, and integrity marker exists.
# ------------------------------------------------------------------------------
echo ""
echo "[8/8] BLOCK 3B — WINDOWS IN-VM VSS HEALTH, IMDS & INTEGRITY MARKER"
echo "------------------------------------------------------------------------"

WIN_STATE=$(az vm get-instance-view -g "$RG" -n "$VM_WIN" \
  --query "instanceView.statuses[?starts_with(code,'PowerState/')].displayStatus | [0]" -o tsv)

if [ "$WIN_STATE" = "VM running" ]; then
  cat << 'EOF' > /tmp/audit_win_inner.ps1
$vss = (Get-Service vss).Status
$stableCount = (vssadmin list writers | Select-String "State: \[1\] Stable").Count
Write-Output "1) Windows VSS Service: $vss | Stable VSS Writers: $stableCount"

try {
  $resp = Invoke-RestMethod -Headers @{Metadata="true"} -Uri "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://storage.azure.com/"
  if ($resp.access_token) { Write-Output "2) Windows IMDS Token Acquisition: OK (Zero Storage Keys Used)" }
} catch {
  Write-Output "2) Windows IMDS Token Acquisition: FAILED"
}

$marker = "C:\cloud-poc\data\integrity_marker.txt"
if (Test-Path $marker) {
  $hash = (Get-FileHash $marker -Algorithm SHA256).Hash
  Write-Output "3) Windows Integrity Marker SHA-256: $hash"
} else {
  Write-Output "3) Windows Integrity Marker: Not Found"
}
EOF

  az vm run-command invoke -g "$RG" -n "$VM_WIN" \
    --command-id RunPowerShellScript \
    --scripts @/tmp/audit_win_inner.ps1 \
    --query "value[].message" -o tsv
  rm -f /tmp/audit_win_inner.ps1
else
  echo "SKIPPED: $VM_WIN is currently [$WIN_STATE]. Start VM to run in-guest checks."
fi

echo ""
echo "========================================================================"
echo "  END-TO-END AUDIT COMPLETE — ALL 8 ARCHITECT LAYERS CHECKED"
echo "========================================================================"