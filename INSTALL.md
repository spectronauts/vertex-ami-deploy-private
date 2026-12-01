# VerteX 4.10.14 appliance on AWS GovCloud: install guide

This guide installs the Palette VerteX Management Appliance on AWS into a VPC with **no public
subnets**: no internet gateway, no NAT gateway, no public IPs, and no route to the internet.
There is no bastion. You reach the nodes from your workstation through an AWS service: an
**EC2 Instance Connect Endpoint (EICE)** or **Session Manager (SSM)**.

Make your choices in the [README's decision matrix](README.md#decision-matrix) first. This guide
covers every option, and each step says where an option changes it.

| To | Use |
| --- | --- |
| Run just the commands | [INSTALLCMDS.md](INSTALLCMDS.md) |
| Build the AWS side with Terraform | [terraform/README.md](terraform/README.md) for Steps 2-5 and 8; everything else is here |
| Reach VerteX at your own domain name, with a trusted certificate | [DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md) |

## Validated configurations

| | |
| --- | --- |
| VerteX | 4.10.14 appliance AMI (`vertex-enterprise-appliance-4.10.14`) |
| Region | us-gov-west-1 |
| Nodes | 3 x m5.2xlarge, 300 GB root volume (the minimum; the default is 500 GB), 500 GB data volume |
| Validated end to end | Scripts with EICE; scripts with SSM; Terraform with SSM |
| Not yet validated end to end | Terraform with EICE (the same resources the scripts build); public access |

End to end means from an empty AWS account to VerteX answering on the cluster VIP, with every
port of the load balancer healthy on every node.

---

## Quick steps

1. **Configure** `config.env` and `user-data.yaml`: AMI, key pair, access method, the VIP, and your
   Local UI user's password and SSH key (Step 1).
2. **Build the network:** a VPC with **one private subnet** and a route table with **no default
   route**. No internet gateway, no NAT (Step 2).
3. **Create the security groups:** access, app and NLB, plus an endpoints group for SSM. The app
   group allows **all traffic to and from itself** (Step 3).
4. **Build the access path:** an EC2 Instance Connect Endpoint, or SSM interface endpoints and a
   small jump host (Step 4).
5. **Launch the nodes** from the AMI: a **500 GB root volume** (at least 300), a 500 GB data
   volume, and your user data. **Don't create the load balancer yet** (Step 5).
6. **Wait 25-30 minutes** for Local UI on every node, then open it from your workstation (Step 6).
7. **Link nodes 2 and 3 to node 1** with `./connect.sh link`, which also prints the data drive for
   the cluster profile (Step 7).
8. **Create the cluster in Local UI** with the VIP, then, **within a minute**, create the internal
   NLB on that VIP (Step 8).
9. **Validate:** every port healthy on every node, the cluster Ready, no route out (Step 9).
10. **Configure the system console and a tenant** with `./configure.sh` (Step 10).

Optionally, [open VerteX to the addresses you allow](#optional-public-access) for an evaluation,
and close it again afterwards.

---

## Architecture

![Architecture: your workstation reaches a private subnet through an EC2 Instance Connect Endpoint or Session Manager; an internal NLB on the VIP 10.0.11.210 fronts three appliance nodes, which also talk to each other directly. Public access and a Route 53 private zone are optional.](architecture.svg)

Solid outlines are always built. Dashed ones are optional:

- **Public access** adds an internet gateway, a public subnet and an internet-facing load balancer.
- **A Route 53 private zone** lets you reach VerteX by name.

The internal NLB's private IP is the cluster VIP. The access path reaches the nodes and the NLB.
The nodes reach each other and the NLB, and nothing outside the VPC.

---

## Before you start

### Your workstation

macOS or Linux, on x86_64 or arm64, with bash 3.2 or later. Each script checks for the tools it
needs before doing anything. If one is missing, it prints the install command for your OS and
CPU (Homebrew on macOS; the AWS installers, `apt` or `dnf` on Linux).

| Tool | Needed for |
| --- | --- |
| AWS CLI v2 (2.12 or later for EICE's `open-tunnel`) | Every script |
| OpenSSH client (`ssh`) | EICE access |
| Session Manager plugin (`session-manager-plugin`) | SSM access |
| `curl` and `jq` | Linking the nodes (`./connect.sh link`) and `./configure.sh` |
| `kubectl` | kubectl access to the cluster (optional) |
| Terraform 1.5 or later | Only if you build the AWS side with Terraform |

### AWS

- **Credentials** allowed to manage EC2, VPC, Elastic Load Balancing v2 and, for SSM, IAM roles
  and instance profiles. The scripts confirm them with `aws sts get-caller-identity` first.
- **The VerteX appliance AMI**, shared with your AWS account by Spectro Cloud, in the region you
  deploy to. Ask your Spectro Cloud contact for it. For example, 4.10.14 in us-gov-west-1 is
  `ami-0801ea0ff68e48cc6`.
- **An EC2 key pair**, with its private key on your workstation. The AMI installs it for the
  `kairos` user, so SSH to the nodes works with it; `kairos` has no usable password.

### Credentials and keys

| Item | Where it comes from | Used in |
| --- | --- | --- |
| Local UI user and password | You choose them | The user data (Step 5); Local UI sign-in |
| OCI Pack Registry password | You choose it; it has no default | Cluster creation (Step 8) |
| Ubuntu Pro token | Your Ubuntu Pro subscription. Optional, but recommended for security and compliance | Cluster creation (Step 8) |
| Activation key | Spectro Cloud, for your installation's product ID | The system console (Step 10). VerteX runs in a 30-day trial until it is activated. |

### Sizing

Spectro Cloud's requirements for each appliance node, and what this guide uses:

| Resource | Spectro Cloud | This guide (`config.env`) |
| --- | --- | --- |
| CPU | 8 minimum; 16 for the recommended "Medium" size | m5.2xlarge: 8 vCPU (`INSTANCE_TYPE`) |
| Memory | 16 GB minimum; 32 GB for "Medium" | 32 GiB |
| Installation disk (the root volume) | 300 GB minimum; 500 GB recommended | 500 GB gp3 (`ROOT_VOLUME_SIZE_GB`) |
| Storage pool disk (the data volume) | 500 GB minimum | 500 GB gp3 (`DATA_VOLUME_SIZE_GB`) |
| Nodes | 3 for high availability, or 1 | 3 (`APP_COUNT`) |

### Values used in this guide

| Setting | Value | Notes |
| --- | --- | --- |
| Region, zone | us-gov-west-1, one zone | One zone: Local UI's VIP field takes one IPv4 address |
| VPC | 10.0.0.0/16 | `VPC_CIDR` |
| Private subnet | 10.0.11.0/24 | `PRIVATE_CIDR`: nodes, the NLB and the access path |
| VIP | 10.0.11.210 | `NLB_PRIVATE_IP`: a free address in the private subnet; becomes the NLB's IP |
| Access | EICE | `ACCESS_METHOD`: `eice` or `ssm` |

---

## Step 1 - Configure

```
cp config.env.example config.env
cp user-data.yaml.example user-data.yaml
```

- **`config.env`:** set the six values under REQUIRED: `REGION`, `NAME_PREFIX` (unique per
  deployment), `AMI_ID`, `KEY_NAME` (your EC2 key pair), `SSH_KEY_FILE` (its private key) and
  `NLB_PRIVATE_IP` (the VIP). The OPTIONAL settings already have working values. Change the ones
  your decisions call for, such as `ACCESS_METHOD="ssm"` or `APP_COUNT="1"`. Every script checks
  the settings first and names any it can't use.
- **`user-data.yaml`:** set your Local UI user's password and SSH public key (Step 5).

`./create-aws-infra.sh` and `./deploy.sh` keep a copy of these settings as
`deployments/<NAME_PREFIX>.env`. `ls deployments/` lists your deployments. To work on one of them
later, give any script its file with `-c`, as in `./status.sh -c deployments/vxp.env`.
`./teardown.sh` removes the file along with the deployment.

With Terraform, the same settings go in `terraform/terraform.tfvars`
([terraform/README.md](terraform/README.md)).

---

## Step 2 - Network

| Resource | Settings |
| --- | --- |
| VPC | 10.0.0.0/16; DNS support and DNS hostnames on (SSM's endpoints and Route 53 private zones need them) |
| Private subnet | 10.0.11.0/24 in one zone that offers the instance type; no public IPs |
| Route table | **Local route only**; associated with the private subnet |

There is no internet gateway and no public subnet. Nothing in the VPC can reach the internet, and
nothing on the internet can reach it.

Scripted: `./create-aws-infra.sh`. It refuses any internet gateway or default route that public
access didn't add. With Terraform: `network.tf`.

---

## Step 3 - Security groups

Create the groups empty, remove each one's default allow-all outbound rule, then add:

| Group | Inbound | Outbound |
| --- | --- | --- |
| access | (none) | All traffic to app and NLB; **SSM only:** TCP 443 to endpoints |
| endpoints (SSM only) | TCP 443 from access | (none) |
| app | All traffic from access; TCP 443, 6443, 30003, 5080 from NLB; **all traffic from app** | TCP 443, 6443, 30003, 5080 to NLB; **all traffic to app** |
| NLB | All traffic from access; TCP 443, 6443, 30003, 5080 from app | TCP 443, 6443, 30003, 5080 to app |

- **access** is the EICE endpoint's group, or the SSM jump host's.
- The app group's **rules to and from itself** are required for more than one node. Linking a node
  to the leader goes straight to `<leader-ip>:5080`, and the cluster needs etcd (2379, 2380), the
  kubelet (10250), the CNI and storage replication between nodes.
- The ports are VerteX (443), the Kubernetes API (6443), the internal registry (30003) and Local UI
  (5080).
- AWS DNS, the instance metadata service and Amazon Time Sync aren't filtered by security groups.

Scripted: part of `./deploy.sh`. With Terraform: `security.tf`.

---

## Step 4 - Access path

### Option A: EC2 Instance Connect Endpoint (`ACCESS_METHOD=eice`)

One endpoint in the private subnet, in the access group, with **client IP not preserved**. The
nodes then see the endpoint's address, which the app group's "all traffic from access" rule
matches:

```
aws ec2 create-instance-connect-endpoint --subnet-id <private-subnet-id> \
  --security-group-ids <access-sg-id> --no-preserve-client-ip
```

It is ready in about 3 minutes (state `create-complete`). There's no instance, no IAM role and no
hourly charge. It tunnels SSH (port 22) only, so Local UI and the APIs are reached with `ssh -L`
through a node:

```
ssh -i <key>.pem -o ProxyCommand="aws ec2-instance-connect open-tunnel --instance-id %h" kairos@<node-instance-id>
```

### Option B: Session Manager (`ACCESS_METHOD=ssm`)

| Resource | Settings |
| --- | --- |
| Interface endpoints | `com.amazonaws.<region>.ssm`, `.ssmmessages`, `.ec2messages`; private subnet; endpoints group; private DNS on |
| IAM role and instance profile | Trusts `ec2.amazonaws.com`; policy `arn:aws-us-gov:iam::aws:policy/AmazonSSMManagedInstanceCore` |
| Jump host | Amazon Linux 2023 (SSM parameter `/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64`), t3.micro, private subnet, access group, the instance profile, IMDSv2 required |

When the jump host shows `Online` in Session Manager (a few minutes), forward any node port to
your workstation:

```
aws ssm start-session --target <jump-host-id> --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["<node-ip>"],"portNumber":["5080"],"localPortNumber":["5080"]}'
```

The three endpoints and the jump host are billed hourly while they exist.

Scripted: part of `./deploy.sh`, based on `ACCESS_METHOD`. With Terraform: `access.tf`.

---

## Step 5 - Nodes

| Setting | Value |
| --- | --- |
| AMI | The VerteX appliance AMI |
| Instance type | m5.2xlarge |
| Network | Private subnet, app group, no public IP |
| Root volume | **500 GB gp3** (at least 300) |
| Data volume | 1 x 500 GB gp3, attached as `/dev/sdb`. Nitro instance types such as m5 present it as `/dev/nvme1n1`. |
| Instance metadata | "V1 and V2 (token optional)" |
| User data | Below |

**The root volume is 500 GB by default, and must be at least 300 GB.** It is the appliance's
installation disk. Spectro Cloud requires at least 300 GB and recommends 500 GB, the default
here:

- The node's operating system partitions take a fixed part of it, and Kubernetes gets the rest,
  including the images preloaded on the node.
- When that space runs low, the kubelet removes images to free it. An airgapped node can't pull
  them back, and pods that need them fail with `ImagePullBackOff`.
- At 300 GB, Kubernetes has about 246 GiB, and the install uses about a fifth of it.
- Below about 40 GB, the node can't complete its first boot at all.

**User data** creates your Local UI user. The AMI locks the `kairos` user's password on every
boot.

```yaml
#cloud-config
stages:
  initramfs.after:
    - users:
        fusion:
          groups:
            - sudo
            - admin
          passwd: "<strong password>"
          shell: /bin/bash
          lock_passwd: false
          sudo: ALL=(ALL) NOPASSWD:ALL
          ssh_authorized_keys:
            - ssh-rsa AAAA... you@example.com
      name: "create admin user"
```

**The SSH public key** for `ssh_authorized_keys` is one line starting `ssh-rsa AAAA`. To sign in
with your EC2 key pair, as `kairos` and as your user alike, print its public key:

```
ssh-keygen -y -f <key>.pem
```

Or create a separate key and use the contents of its `.pub` file:

```
ssh-keygen -t rsa -b 4096 -f ~/.ssh/vertex-ui -C "you@example.com"
cat ~/.ssh/vertex-ui.pub
```

Use an RSA key, and keep it on one line: a line break inside the key stops it from working.

The user exists from the node's second boot (after its first-boot reset). Anyone who can read
the instance's user data can read the password, so use a strong one.

Scripted: `./deploy.sh --no-nlb` builds the security groups, the access path and the nodes, but
no load balancer yet. With Terraform: `nodes.tf`, applied with `create_nlb = false`.

---

## Step 6 - Wait for Local UI

Typical timing after launch:

| After launch | What happens |
| --- | --- |
| 0-1 min | First boot, into the appliance's recovery mode |
| 1-4 min | The appliance resets itself into its active system, then reboots |
| 4-25 min | The content on the AMI is read and unpacked. The wait is mostly EBS: blocks are fetched from S3 on first read, and default gp3 writes are capped at 125 MiB/s. |
| about 25-30 min | Local UI answers on port 5080 |

`./deploy.sh --no-nlb` waits for this itself. After its summary, it shows one line per node, with
EC2's status checks, until every node's Local UI answers. Then it prints the next steps, with your
VIP and Storage Pool Drive filled in. Ctrl-C stops the waiting, not the nodes, and `./connect.sh
wait` picks it up again. It checks through node 1, so it needs `SSH_KEY_FILE`, and the Session
Manager plugin with SSM.

Then forward Local UI to your workstation:

```
./connect.sh localui
```

| Node | Address on your workstation |
| --- | --- |
| 1 (leader) | `https://localhost:5080` |
| 2 | `https://127.0.0.1:5081` |
| 3 | `https://[::1]:5082` |

The three host names keep each node's sign-in separate, because browsers share cookies across
ports on one host name. If `[::1]` doesn't load, open `https://localhost:5082` in a private
window. Local UI uses a self-signed certificate, so the browser warns; that is expected.

With EICE, the forwards share one SSH connection to node 1, which reaches nodes 2 and 3 over the
node-to-node rules. With SSM, each forward is its own session through the jump host.

If a node's EC2 status check stays "impaired" with no disk activity after its reset, it has hung
on its first boot into the active system. Reboot it.

---

## Step 7 - Link the nodes

Skip this step for a single node.

Link nodes 2 and 3 to node 1 from your workstation, through the Local UI API:

```
./connect.sh link
```

It signs in to every node with the user and password from your user data (`user-data.yaml`).
`LOCALUI_USER` and `LOCALUI_PASSWORD` override them, and it asks for the password if the user data
holds only a hash.

It has node 1 generate a fresh link token for each other node (a token expires after two
minutes), links that node, and waits until node 1 lists every node **Ready**, **Synced** and
**Healthy**. It shows one line per node, which turns into a green check. Nodes that are already
linked are skipped, so it is safe to run again. It opens its own forwards, on local ports 15080
and up, so `./connect.sh localui` can keep running.

Then it finds the data volume on each node and prints its name for **Storage Pool Drive** in
Step 8 (`./connect.sh disks` does just this part). Last, it prints the next steps from Step 8 on,
with that drive and your VIP filled in:

```
  ✓ node 1 (10.0.11.56) data drive /dev/nvme1n1: 500 GB (vol-0..., volume group drbd-vg)
  ...
  ✓ Storage Pool Drive for the cluster profile: /dev/nvme1n1
```

**Or in Local UI:**

1. Node 1 (`https://localhost:5080`): sign in with your user-data user, then **Linked Edge
   Hosts** > **Generate token**, and copy it.
2. Node 2 (`https://127.0.0.1:5081`): sign in, then **Linked Edge Hosts** > **Link this device
   to another**, paste the token, and **Confirm**.
3. Node 3 (`https://[::1]:5082`): the same, with a new token from node 1.
4. On node 1, wait until every node shows **Ready**, **Synced** and **Healthy**.

---

## Step 8 - Create the cluster, then the NLB

Local UI refuses a VIP that any device already owns, and an NLB's IP belongs to its network
interface. So **the NLB must not exist when you create the cluster.** Create it right after.

In Local UI on node 1, **Cluster** > **Create cluster**:

1. **Basic Information:** a cluster name.
2. **Cluster Profile:** leave the defaults (the applications included with the appliance) and
   click **Next**.
3. **Profile Config:**

   | Section | Field | Value |
   | --- | --- | --- |
   | Container Registry | **OCI Pack Registry Password** | The password you chose (required; it has no default) |
   | Container Registry | **OCI Registry Storage Size (GiB)** | Default 100. Spectro Cloud recommends at least 250 for production. |
   | Operating System | **Ubuntu Pro Token (Optional)** | Your token, recommended for security and compliance |
   | Storage | **Storage Pool Drive** | The data drive Step 7 printed: `/dev/nvme1n1` on Nitro types such as m5. The default, `/dev/sdb`, is the name AWS attaches the volume under; Nitro instances present it as an NVMe device. `./deploy.sh` also saves it as `DATA_DRIVE` in `outputs-<NAME_PREFIX>.txt`. |
   | Storage | **CSI Placement Count** | 3 for three nodes (the default), 1 for a single node. Must match Mongo Replicas. |
   | Management Plane | **Mongo Replicas** | 3 for three nodes (the default), 1 for a single node. Must match CSI Placement Count. |
   | Management Plane | **Root Domain** | Keep the default (the VIP), or enter your domain name once its DNS records exist ([DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md)) |

   Leave the rest at their defaults.
4. **Cluster Config:** **Virtual IP Address (VIP)** = `10.0.11.210`, your `NLB_PRIVATE_IP`.
5. **Node Config:** in **control-plane-pool**, **Add Item** for each node, and keep **Allow worker
   capability** on. With no worker nodes, remove the worker pool if Local UI shows one.
6. Review, then **Deploy Cluster**.

Within a minute, create the NLB on the VIP:

```
./deploy.sh
```

With Terraform, set `create_nlb = true` and apply. By hand: an internal NLB with
`--subnet-mappings SubnetId=<private-subnet-id>,PrivateIPv4Address=10.0.11.210` and the NLB group;
one TCP target group per port (443, 6443, 30003, 5080), with instance targets, TCP health checks
and `preserve_client_ip.enabled=false`; every node registered; and one TCP listener per port
([INSTALLCMDS.md](INSTALLCMDS.md) has the commands).

`./deploy.sh` shows the NLB's state while it provisions, usually 2-5 minutes. Then follow the
cluster coming up:

```
./status.sh --watch
```

It shows the NLB's state and each port's target health live, with the elapsed time, until every
port is healthy on every node. `./status.sh` alone prints a snapshot. Typical timing after Deploy
Cluster:

| After Deploy Cluster | Healthy on the NLB |
| --- | --- |
| about 6-10 min | Kubernetes API (6443) |
| about 15-20 min | Internal registry (30003) |
| about 20-30 min | VerteX (443) |

To watch the install on a node: `./connect.sh ssh 1`, then `sudo journalctl -u stylus-agent -f`.
Pulls from `<VIP>:30003` fail with "connection refused" or "not found" until the registry is up
and loaded, then clear.

---

## Step 9 - Validate

- [ ] Every target group is healthy on every node (`./status.sh --watch` ends with a check).
- [ ] In Local UI on node 1, **Cluster** shows the cluster **Running** and **Healthy**.
- [ ] On node 1, `sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes` lists every
      node Ready.
- [ ] `sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get pods -A` shows nothing outside
      Running or Completed.
- [ ] On a node, `curl -sk https://10.0.11.210:6443/healthz` returns `ok` (or 401/403).
- [ ] On a node, `curl -m 5 https://example.com` fails: there is no way out.
- [ ] The VPC has no internet gateway and no default route (`./create-aws-infra.sh` checks this),
      apart from public access's own when it is on.

### The VerteX console from your workstation

```
./connect.sh console          # or: ./connect.sh console <port>
```

It forwards the VIP's port 443 to `https://localhost:8443` (through node 1, or the jump host),
checks that VerteX answers, and runs until you press Ctrl-C. The system console is at
`https://localhost:8443/system`, and tenants sign in at `https://localhost:8443/`.

A normal user can't listen on port 443 on a workstation, so the local port is 8443; pick another
with `./connect.sh console <port>`. Once VerteX has your domain's certificate, map the domain to
the forward to avoid the certificate warning: add `127.0.0.1 <domain>` to `/etc/hosts` and open
`https://<domain>:8443/system`.

### The internal registry from your workstation

```
./connect.sh registry         # or: ./connect.sh registry <port>
```

It forwards the VIP's port 30003, VerteX's internal registry (Zot), to `https://localhost:30003`,
checks that the registry answers, and runs until you press Ctrl-C. Open that address for Zot's
sign-in page. The user is the **OCI Pack Registry Username** (`admin` unless you changed it),
and the password is the **OCI Pack Registry Password** you set in Step 8. The registry's
certificate doesn't name `localhost`, so the browser warns; continue past it.

### kubectl from your workstation

1. `./connect.sh kubeconfig` copies node 1's `/etc/kubernetes/admin.conf` to
   `kubeconfig-<NAME_PREFIX>` and points it at the forward below.
2. `./connect.sh api` in another terminal forwards the VIP's port 6443 to `localhost:6443`.
3. `kubectl --kubeconfig kubeconfig-<NAME_PREFIX> get nodes`.

By hand: in a copy of `admin.conf`, change the cluster's `server:` and **add** `tls-server-name`.
The API certificate names `kubernetes` and the VIP, not `localhost`:

```yaml
clusters:
- cluster:
    certificate-authority-data: LS0t...        # unchanged
    server: https://localhost:6443             # was https://10.0.11.210:6443
    tls-server-name: kubernetes                # added
  name: kubernetes
```

---

## Step 10 - Configure the system console and a tenant

**First sign-in.** In the system console (`https://localhost:8443/system` through
`./connect.sh console`), sign in as `admin` with the password `admin`. VerteX then asks for your
email address and a new password: 14 to 64 characters, with at least one uppercase letter,
lowercase letter, digit and special character.

**Activation.** A new installation runs in a 30-day trial. After that you can't create clusters or
change existing ones, although running clusters keep running. Activate it with the key Spectro
Cloud gives you for its product ID, shown under **Administration** > **Activation**.

`./configure.sh` does both, and the rest of the system console and tenant setup, through the
VerteX API. It reads the settings from `system.env`:

```
cp system.env.example system.env && chmod 600 system.env
```

Fill in what you need. Each setting has a one-line description there, and only the system admin
block is required.

| Area | Settings |
| --- | --- |
| System admin | The first-login password change and email address |
| Activation | The activation key from Spectro Cloud |
| Domain and TLS | The domain name users reach VerteX at, with its certificate, key and CA (PEM files); see [DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md) |
| SMTP | A mail server for tenant activation, password resets and alerts |
| Proxies | An outbound HTTP/HTTPS proxy; a reverse proxy (Spectro Proxy) with its certificates |
| Banners | A login banner; a classification banner |
| Security | Session length, password rules, a password blocklist |
| Admins and backups | More system admins; scheduled database backups to S3 or FTP |
| Tenant | A tenant and its first admin; FIPS settings, password rules, login banner, CA certificates, OIDC or SAML sign-on |

```
./configure.sh --dry-run      # check the settings and sign in; change nothing
./configure.sh
```

It checks every setting first (names, values, files, and certificates with their expiry dates and
names). It stops before changing anything if one is wrong.

It reaches VerteX on the VIP's port 443 through node 1, like `./connect.sh`. From a host that can
reach VerteX directly, add `--url https://<domain or VIP>`.

Each change prints a check, and it ends with what is left for you:

- **Tenant activation:** a tenant is active once its admin has set a password through the tenant's
  one-time activation link (what the console's **Activate** shows). With `TENANT_ADMIN_PASSWORD`
  set, `./configure.sh` does this itself, then applies the tenant settings. Where the system admin
  may not change one, it signs in as the tenant admin. Without the password, it prints the link
  for the admin to open, with a `https://localhost:8443/...` copy for `./connect.sh console`.
- **DNS:** point `DOMAIN_HOST`, and `*.DOMAIN_HOST` for tenants, at the VIP
  ([DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md)).
- **OIDC:** register the redirect URI it prints with your identity provider.

It is safe to run again: what is already in place is kept or set to the same value. Passwords,
keys and tokens never reach the run log.

To do it by hand instead, sign in to the system console as above. Activation is under
**Administration** > **Activation**, the domain and certificate under **Administration** >
**System Address**, and tenants under **Tenant Management**.

---

## Optional: public access

The deployment is airgapped unless you open it. `./deploy.sh --public` makes VerteX, its internal
registry and node 1's Local UI reachable from the addresses you allow, for example for an
evaluation from your workstation. `./deploy.sh --airgapped` removes all of it again. Either works
any time after `./deploy.sh --no-nlb`. Local UI answers once it is up on node 1, and VerteX and
the registry once the cluster is.

| | Airgapped (default) | Public (`./deploy.sh --public`) |
| --- | --- | --- |
| Internet gateway | None | `<NAME_PREFIX>-igw` |
| Subnets | Private only | Also `<NAME_PREFIX>-public` (`PUBLIC_CIDR`, default `10.0.250.0/27`), with a default route to the gateway in a route table of its own |
| Load balancers | The internal NLB on the VIP | Also `<NAME_PREFIX>-public-nlb`, internet-facing: VerteX on 443 and the registry on 30003 (every node), node 1's Local UI on 5080 |
| Who can connect | Only through `./connect.sh` | Also the addresses in `PUBLIC_ACCESS_CIDRS`, on those three ports only. If it is empty, only the public IP of the machine that runs `--public`. |

Either way, the nodes have no public IP and their subnet has no route to the internet, so nothing
on them can reach out. The public NLB only forwards connections in. It also joins the NLB security
group, which the nodes already accept those ports from, so the nodes' rules don't change.

```
./deploy.sh --public          # open it, and print where to connect; run again after changing PUBLIC_ACCESS_CIDRS
./status.sh                   # where to connect, who is allowed in, and target health
./deploy.sh --airgapped       # close it: everything above removed, in a few minutes
```

Where to connect:

- **VerteX:** `https://<public IP>/system` for the system console, and `https://<public IP>/` for
  tenants. Use the IP address, not the NLB's DNS name. VerteX reads the first part of a host name
  as a tenant name, so tenant sign-in through the DNS name fails.
- **The registry (Zot):** `https://<public IP>:30003`, with the user and password in Step 9.
- **Local UI on node 1:** `https://<NLB DNS name>:5080`. A host name different from VerteX's keeps
  the two sign-ins apart. The other nodes' Local UI stays on `./connect.sh localui`.

Browsers share cookies across ports on one host. If signing in to the registry signs you out of
VerteX or Local UI, open the registry at the NLB's DNS name instead, or the other way round; both
names reach the same NLB.

The certificates name the VIP and the nodes' private addresses, not these, so the browser warns
about them; continue past the warning. With Terraform, set `public_access` and
`public_access_cidrs` instead ([terraform/README.md](terraform/README.md#optional-public-access)).

---

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| Console shows `cos-recovery login:`; the journal shows "state partition not found" | Root volume under 40 GB | Relaunch with the default 500 GB (at least 300) |
| Reboot stops in GRUB: `no such device: COS_STATE` | Same | Same |
| EC2 status check "impaired", no disk activity after the reset | The first boot into the active system hung | Reboot the instance |
| EICE `open-tunnel` fails or times out | The endpoint isn't `create-complete` yet, or the app group lacks "all traffic from access" | Wait for the endpoint; check the rules |
| The SSM jump host never shows `Online` | An endpoint is missing, private DNS is off, or the endpoints group lacks TCP 443 from access | Check the three endpoints and the rules |
| Local UI rejects `kairos` | The AMI locks that user's password | Sign in with your user-data user |
| Linking a node times out | No node-to-node rules | Allow all traffic to and from the app group |
| Signing in to one node signs you out of another | The same host name for every forward | Use `localhost`, `127.0.0.1` and `[::1]` (`./connect.sh localui` does) |
| "VIP address is already assigned to a device on the network" | The NLB (or its network interface, for about a minute after deletion) owns the IP | `./teardown.sh --nlb-only`, wait a minute, create the cluster, then `./deploy.sh` |
| `dial tcp <VIP>:6443: no route to host` | The NLB doesn't exist yet | `./deploy.sh` |
| Node connections to the VIP hang | Client IP preservation is on | `preserve_client_ip.enabled=false` on every target group |
| A pod on one node stays in `ImagePullBackOff` for an image other nodes run | The kubelet removed images preloaded on that node because its root volume ran low; the node can't pull them back | Redeploy with the default 500 GB root volumes, at least 300 GB (Step 5) |
| Tenant sign-in through public access fails: "Tenant provided ... does not match the host" | VerteX reads the NLB's DNS name as a tenant name | Use the public IP address (`./status.sh` shows it) |
| `./deploy.sh` or `./create-aws-infra.sh` stops: the VPC "has internet gateway ..." | A gateway or default route that public access didn't create | Remove it; only public access's own is allowed |

**Logs.** Each script run writes a log in `logs/`, and prints its path when it starts and again if
it fails. The log records every AWS call with its full error, every Local UI API call, and the
command that stopped the run. Passwords and tokens appear as `<redacted>`. Start there when a step
fails, and include the log when you ask for help.

---

## Teardown

```
ls deployments/                                  # your deployments, one settings file each
./teardown.sh -c deployments/<NAME_PREFIX>.env   # or ./teardown.sh, for the one in config.env
```

It deletes everything after you type the `NAME_PREFIX` to confirm, in this order:

1. public access, if it is on;
2. the NLB and its target groups;
3. the nodes and any jump host, with their volumes;
4. the EICE endpoint or the SSM endpoints, and the jump host's IAM role and instance profile;
5. the route table, the subnet and the security groups;
6. the VPC.

Once the VPC is gone, it also removes the deployment's `deployments/<NAME_PREFIX>.env`.

`./teardown.sh --nlb-only` deletes just the NLB. With Terraform, run `terraform destroy` instead,
then delete `deployments/<name_prefix>.env`.
