# OpenShift Virtualization + Azure Arc Connected Servers Demo

End-to-end demo: run a RHEL 9 virtual machine on Azure Red Hat OpenShift (ARO) using OpenShift Virtualization (KubeVirt) and onboard it to Azure Arc, giving the VM a system-assigned managed identity for credential-free access to Azure resources.

## Architecture

```
┌──────────────────────────────────────────────────────────────────┐
│  Azure                                                           │
│                                                                  │
│  ┌───────────────────┐     ┌──────────────────────────────────┐  │
│  │ Azure Arc         │     │ Azure Red Hat OpenShift (ARO)    │  │
│  │ Resource Provider │     │                                  │  │
│  │                   │     │  ┌────────────────────────────┐  │  │
│  │  ┌─────────────┐  │     │  │ OpenShift Virtualization   │  │  │
│  │  │  Managed    │  │     │  │ (KubeVirt)                 │  │  │
│  │  │  Identity   │  │     │  │                            │  │  │
│  │  └─────────────┘  │     │  │  ┌──────────────────────┐  │  │  │
│  │                   │     │  │  │ RHEL 9 VM            │  │  │  │
│  │                   │     │  │  │ ┌──────────────────┐ │  │  │  │
│  │                   │◄────┼──┼──┼─│    azcmagent     │ │  │  │  │
│  │                   │     │  │  │ └──────────────────┘ │  │  │  │
│  └───────────────────┘     │  │  └──────────────────────┘  │  │  │
│                            │  └────────────────────────────┘  │  │
│                            └──────────────────────────────────┘  │
└──────────────────────────────────────────────────────────────────┘
```

**Flow:** ARO cluster → OpenShift Virtualization → RHEL 9 VM → Arc agent → Azure Arc-connected server → system-assigned managed identity → access Azure resources (Key Vault, Storage, etc.) without credentials.

The Arc-connected server appears in the Azure portal with full visibility into the guest OS, agent version, and hardware (detected as "Red Hat / OpenShift Virtualization"):

![Arc-connected server in Azure portal](images/arc-portal-overview.png)

## Prerequisites

| Requirement | Minimum | Notes |
|---|---|---|
| Azure CLI | 2.84.0+ | Managed-identity ARO requires this version. Run `az upgrade` to update. |
| Azure subscription | — | With sufficient DSv5 quota (56+ vCPUs in target region) |
| `oc` CLI | 4.18+ | [Download](https://mirror.openshift.com/pub/openshift-v4/clients/ocp/latest/) |
| `virtctl` | — | [Download](https://github.com/kubevirt/kubevirt/releases/latest) or from cluster after OpenShift Virt is installed |
| Red Hat pull secret | **Required** | [Download](https://learn.microsoft.com/en-us/azure/openshift/create-cluster?pivots=aro-azure-cli#get-a-red-hat-pull-secret-optional) — save as `.pull-secret.txt` in the repo root |
| SSH key pair | — | `~/.ssh/id_rsa.pub` (script generates one if missing) |

### Resource Providers

The following Azure resource providers must be registered (script `00-prereqs.sh` handles this):

- `Microsoft.RedHatOpenShift`
- `Microsoft.Compute`
- `Microsoft.Storage`
- `Microsoft.Authorization`
- `Microsoft.HybridCompute` (Azure Arc)
- `Microsoft.GuestConfiguration` (Azure Arc)
- `Microsoft.HybridConnectivity` (Azure Arc)

## Quick Start

```bash
# 1. Clone and enter the repo
git clone <repo-url>
cd openshift-virt-with-arc

# 2. Place your Red Hat pull secret (required)
cp ~/Downloads/pull-secret.txt .pull-secret.txt

# 3. Run each phase in order
./scripts/00-prereqs.sh       # Validate Azure prereqs
./scripts/01-aro-infra.sh     # Create ARO cluster (~35 min)
./scripts/02-openshift-virt.sh # Install OpenShift Virtualization (~10 min)
./scripts/03-arc-sp.sh        # Create Arc onboarding service principal
./scripts/04-create-vm.sh     # Create RHEL 9 VM (self-onboards to Arc via cloud-init ~5 min)
./scripts/05-verify.sh        # Verify Arc + managed identity
./scripts/06-cleanup.sh       # Tear down everything
```

## Phase-by-Phase Walkthrough

### Phase 0: Prerequisites (`scripts/00-prereqs.sh`)

Validates your environment before deploying anything:

- Azure CLI version ≥ 2.84.0 (required for `--enable-managed-identity`)
- Active Azure login and subscription
- Required resource providers registered
- DSv5 vCPU quota in target region (need 56+ cores: 3 masters × 8 + 3 workers × 8 + 1 bootstrap × 8)
- Optional: `oc` and `virtctl` CLI tools
- Red Hat pull secret (`.pull-secret.txt` in repo root — required for Phase 1+)

### Phase 1: ARO Infrastructure (`scripts/01-aro-infra.sh`)

Creates the full ARO cluster with managed identity support:

1. **Resource group** in the target region
2. **Virtual network** with /22 CIDR, split into master (/23) and worker (/23) subnets
3. **9 user-assigned managed identities** required by managed-identity ARO:
   - `aro-cluster` — cluster identity
   - `cloud-controller-manager`, `ingress`, `machine-api` — assigned to subnets
   - `disk-csi-driver` — disk operations
   - `cloud-network-config`, `file-csi-driver`, `image-registry` — assigned to VNet
   - `aro-operator` — ARO operator, assigned to subnets
4. **Role assignments** — each identity gets specific built-in roles on the VNet/subnets, plus the ARO RP first-party service principal gets a role on the VNet
5. **ARO cluster creation** with `--enable-managed-identity`, selecting the latest 4.18+ version (required for OpenShift Virtualization)

Worker nodes use `Standard_D8s_v5` (8 cores, Dsv5 family) — the minimum supported for OpenShift Virtualization on ARO.

### Phase 2: OpenShift Virtualization (`scripts/02-openshift-virt.sh`)

Installs OpenShift Virtualization (KubeVirt) on the ARO cluster:

1. Logs into the ARO cluster via `oc login`
2. Verifies cluster version is 4.18+
3. Applies the operator subscription (`manifests/openshift-virt-operator.yaml`) — installs the `kubevirt-hyperconverged` operator from `redhat-operators` catalog
4. Waits for the ClusterServiceVersion to reach `Succeeded`
5. Applies the HyperConverged CR (`manifests/hyperconverged.yaml`) to activate virtualization
6. Verifies KubeVirt pods are running and the VirtualMachine CRD exists

### Phase 3: Arc Service Principal (`scripts/03-arc-sp.sh`)

Creates (or reuses) a service principal for Azure Arc onboarding:

1. Creates a service principal with the `Azure Connected Machine Onboarding` role scoped to the resource group
2. If the SP already exists, resets its credentials
3. Saves the credentials (appId, password, tenant) to `.arc-sp-creds.json` in the repo root for use by Phase 4

The SP credentials are consumed by `04-create-vm.sh`, which injects them into the cloud-init Secret so the VM can self-onboard to Arc on first boot.

### Phase 4: Create VM (`scripts/04-create-vm.sh`)

Creates a RHEL 9 virtual machine that automatically onboards to Azure Arc:

1. Reads SP credentials from the file created by Phase 3
2. Injects your SSH public key **and** SP credentials into the cloud-init Secret
3. Applies the cloud-init Secret (`cloud-init/arc-agent-cloudinit-secret.yaml`)
4. Applies the VirtualMachine manifest (`manifests/rhel9-vm.yaml`)
5. Waits for the VM to reach `Running` status

On first boot, cloud-init automatically:
- Downloads and installs `azcmagent` via `curl`
- Runs `azcmagent connect` with the injected SP credentials
- Logs progress to `/var/log/arc-onboarding.log`

No SSH-based onboarding step is needed — the VM self-onboards within ~2-3 minutes of starting.

**VM spec:**
- 2 vCPUs, 4 GiB RAM
- Root disk: `registry.redhat.io/rhel9/rhel-guest-image:latest` (containerDisk)
- Networking: masquerade (pod network)
- Cloud-init: creates `azureuser` with sudo + SSH key, installs Arc agent

> **Note:** The RHEL containerDisk image has no yum/dnf repos configured, so packages cannot be installed via cloud-init `packages` directive. Required tools (`curl`, `jq`, `openssl`) are already present in the base image. The Arc agent is installed via `curl` + `bash` in the `runcmd` section.

After onboarding, the VM appears in the Azure portal as an Arc-connected server with a **system-assigned managed identity** automatically created by Arc.

### Phase 5: Verify (`scripts/05-verify.sh`)

Confirms everything works:

1. Checks the Arc server status in Azure (`az connectedmachine show`)
2. Displays server details — OS, agent version, location, tags
3. Shows the managed identity principal ID and tenant ID
4. Demonstrates token retrieval from **inside the VM** using the Arc IMDS endpoint:

```
http://127.0.0.1:40342/metadata/identity/oauth2/token
  ?api-version=2019-11-01
  &resource=https://management.azure.com/
```

The challenge-based auth flow:
1. First request returns a `Www-Authenticate` header with a file path
2. Read the challenge token from that file
3. Second request with `Authorization: Basic <token>` returns an access token

### Phase 6: Cleanup (`scripts/06-cleanup.sh`)

Tears down everything in reverse order with a confirmation prompt:

1. Delete Arc-connected server resource from Azure
2. Delete Arc onboarding service principal
3. Delete KubeVirt VM
4. Delete ARO cluster (~15-20 min)
5. Delete resource group (includes VNet, managed identities, etc.)
6. Remove local Arc SP credentials file

## Configuration

All settings are in `scripts/env.sh`. Override any value via environment variables:

```bash
# Example: use a different region and resource group
export LOCATION=westus2
export RESOURCEGROUP=my-custom-rg
./scripts/01-aro-infra.sh
```

| Variable | Default | Description |
|---|---|---|
| `LOCATION` | `centralus` | Azure region |
| `RESOURCEGROUP` | `aro-arc-demo-rg` | Resource group name |
| `CLUSTER` | `aro-arc-demo` | ARO cluster name |
| `WORKER_VM_SIZE` | `Standard_D8s_v5` | Worker node VM size (Dsv5/Dsv6, ≥8 cores) |
| `WORKER_COUNT` | `3` | Number of worker nodes |
| `VM_NAME` | `rhel9-arc-demo` | KubeVirt VM name |
| `VM_NAMESPACE` | `default` | Kubernetes namespace for the VM |
| `ARC_SP_NAME` | `arc-onboarding-sp` | Service principal for Arc onboarding |
| `ARC_SP_CREDS_FILE` | `.arc-sp-creds.json` | SP credentials file in repo root (between phases 3-4) |

## File Structure

```
.
├── README.md
├── .pull-secret.txt             # (you provide) Red Hat pull secret
├── scripts/
│   ├── env.sh                   # Shared environment variables & helpers
│   ├── 00-prereqs.sh            # Azure prerequisites check
│   ├── 01-aro-infra.sh          # ARO cluster provisioning
│   ├── 02-openshift-virt.sh     # OpenShift Virtualization install
│   ├── 03-arc-sp.sh             # Arc service principal creation
│   ├── 04-create-vm.sh          # RHEL 9 VM creation (with Arc self-onboarding)
│   ├── 05-verify.sh             # Verification & managed identity demo
│   └── 06-cleanup.sh            # Teardown
├── manifests/
│   ├── openshift-virt-operator.yaml   # OCP Virt operator subscription
│   ├── hyperconverged.yaml            # HyperConverged CR
│   └── rhel9-vm.yaml                  # RHEL 9 VM manifest
└── cloud-init/
    └── arc-agent-cloudinit-secret.yaml    # Cloud-init Secret for the VM
```

## Key Design Decisions

- **RHEL 9** as the guest OS — Fedora is not supported by the Arc agent. RHEL subscriptions are included free with OpenShift Virtualization on ARO.
- **Managed-identity ARO** — uses user-assigned managed identities instead of a service principal for the cluster itself. Requires Azure CLI ≥ 2.84.0.
- **containerDisk** for the VM root volume — simpler than DataVolume/PVC; suitable for demos. For production, use a DataVolume with a persistent PVC.
- **Service principal for Arc onboarding** — required for automated `azcmagent connect`. Created in Phase 3 and injected into cloud-init so the VM self-onboards on first boot. The VM itself gets a system-assigned managed identity from Arc after onboarding.
- **Cloud-init-based Arc onboarding** — the VM installs and connects the Arc agent during first boot via cloud-init `runcmd`, eliminating the need for SSH-based onboarding. This is more production-friendly and scales to multiple VMs.
- **Separate scripts per phase** — each script is independently runnable and idempotent where possible, making it easy to re-run individual phases during testing.

## Manual VM Access & Inspection

After the demo is running, you can SSH into the VM and inspect logs manually.

### SSH into the VM

```bash
virtctl ssh azureuser@vmi/rhel9-arc-demo -n default \
    -t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null"
```

### Cloud-init logs

Cloud-init runs on first boot and handles user creation, SSH key injection, and the Arc agent installation. Check whether it completed successfully:

```bash
sudo cat /var/log/arc-onboarding.log         # Arc-specific onboarding log
sudo cat /var/log/cloud-init-output.log      # stdout/stderr from all cloud-init stages
sudo cat /var/log/cloud-init.log             # detailed cloud-init processing log
```

### Arc agent status and logs

```bash
# Overall agent status (connection state, agent version, subscription, resource group)
sudo azcmagent show

# Arc agent services
sudo systemctl status himdsd        # Hybrid Instance Metadata Service
sudo systemctl status gcad          # Guest Configuration agent
sudo systemctl list-units | grep -E 'himds|arcproxy|extd|gcad'

# Service logs
sudo journalctl -u himdsd --no-pager
sudo journalctl -u gcad --no-pager
```

### VM status from the OpenShift side

These commands run from your workstation (not inside the VM):

```bash
# VM and VMI status
oc get vm rhel9-arc-demo -n default
oc get vmi rhel9-arc-demo -n default

# Detailed VM events (scheduling, image pull, boot issues)
oc describe vmi rhel9-arc-demo -n default

# Cluster events related to the VM
oc get events -n default --sort-by='.lastTimestamp' | grep rhel9

# Logs from the virt-launcher pod (KubeVirt hypervisor-level logs)
LAUNCHER_POD=$(oc get pods -n default -l kubevirt.io/domain=rhel9-arc-demo -o name)
oc logs "$LAUNCHER_POD" -n default
```

### Arc status from the Azure side

```bash
# Connection status, agent version, OS, detected hardware
az connectedmachine show \
    --resource-group aro-arc-demo-rg \
    --name rhel9-arc-demo.local \
    --query '{status:status, agent:agentVersion, os:osName, model:detectedProperties.model}'

# Installed extensions
az connectedmachine extension list \
    --resource-group aro-arc-demo-rg \
    --machine-name rhel9-arc-demo.local
```

## Known Issues & Workarounds

These were discovered during live testing and are already handled in the scripts:

### `virtctl ssh`/`scp` require `vmi/` prefix

KubeVirt v1 API requires the `vmi/` prefix when addressing a virtual machine instance:

```bash
# Correct
virtctl ssh azureuser@vmi/rhel9-arc-demo -n default
virtctl scp file.sh azureuser@vmi/rhel9-arc-demo:/tmp/ -n default

# Wrong (will fail)
virtctl ssh azureuser@rhel9-arc-demo -n default
```

### `virtctl ssh` host key verification

The `--known-hosts=""` flag does not work for skipping host key checks. Use SSH options instead:

```bash
virtctl ssh azureuser@vmi/rhel9-arc-demo -n default \
    -t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null"
```

### `spec.running` is deprecated in KubeVirt v1

Use `spec.runStrategy: Always` instead of `spec.running: true` in VirtualMachine manifests.

### Cloud-init `userDataSecretRef` vs `secretRef`

The correct field for referencing a cloud-init Secret is `cloudInitNoCloud.secretRef`, not `cloudInitNoCloud.userDataSecretRef`.

### `wget` is not available in the RHEL containerDisk

The `registry.redhat.io/rhel9/rhel-guest-image` containerDisk has no yum/dnf repos, so no packages can be installed via cloud-init. Use `curl` (which is pre-installed) instead of `wget`.

### Arc agent uses FQDN as the resource name

The Arc agent registers using the VM's FQDN (set by cloud-init), not the short hostname. If cloud-init sets `fqdn: rhel9-arc-demo.local`, the Arc resource name in Azure will be `rhel9-arc-demo.local`.

### Arc IMDS endpoint uses `127.0.0.1`, not `localhost`

The Arc agent's managed identity endpoint is at `http://127.0.0.1:40342/metadata/identity/oauth2/token`. Using `localhost` may not resolve correctly in all environments.

## Troubleshooting

### Azure CLI version too old
```
az upgrade
```
Managed-identity ARO requires ≥ 2.84.0.

### Insufficient DSv5 quota
Request a quota increase: [Azure quota requests](https://learn.microsoft.com/azure/quotas/per-vm-quota-requests)

### OpenShift Virtualization operator not installing
Check the operator subscription and CSV:
```bash
oc get sub -n openshift-cnv
oc get csv -n openshift-cnv
oc describe csv -n openshift-cnv
```
Ensure you have a valid pull secret with access to `redhat-operators`.

### VM stuck in scheduling
```bash
oc describe vm rhel9-arc-demo
oc describe vmi rhel9-arc-demo
oc get events --sort-by='.lastTimestamp'
```
Verify worker nodes have sufficient resources and the containerDisk image is accessible.

### Arc agent connection fails
From inside the VM:
```bash
virtctl ssh azureuser@vmi/rhel9-arc-demo -n default \
    -t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null"

# Then inside the VM:
sudo azcmagent show
sudo systemctl status himdsd
sudo journalctl -u himdsd -f
```
Ensure the VM has outbound internet access to Azure endpoints.

## References

- [Create an ARO cluster](https://learn.microsoft.com/azure/openshift/howto-create-openshift-cluster?pivots=aro-deploy-az-cli)
- [OpenShift Virtualization on ARO](https://learn.microsoft.com/azure/openshift/howto-create-openshift-virtualization)
- [Azure Arc-enabled servers](https://learn.microsoft.com/azure/azure-arc/servers/overview)
- [Arc managed identity authentication](https://learn.microsoft.com/azure/azure-arc/servers/managed-identity-authentication)
- [azcmagent connect reference](https://learn.microsoft.com/azure/azure-arc/servers/azcmagent-connect)
