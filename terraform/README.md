# VerteX appliance on AWS with Terraform

An alternative to `../create-aws-infra.sh`, `../deploy.sh` and `../teardown.sh`: the same AWS
resources, with the same names and tags, built and removed with Terraform. Because the names and
tags match, the helper scripts work on what Terraform builds: `../connect.sh` (Local UI, linking,
SSH, the console), `../status.sh` and `../configure.sh`.

See "How to build the AWS side" in the [README's decision matrix](../README.md#decision-matrix).
Everything that happens in Local UI and the system console is the same either way, and
[../INSTALL.md](../INSTALL.md) explains each step.

| Script | Terraform |
| --- | --- |
| `./create-aws-infra.sh` (INSTALL.md Step 2) | `network.tf`: the VPC, one private subnet, a route table with no default route |
| `./deploy.sh --no-nlb` (Steps 3-5) | `security.tf`, `access.tf`, `nodes.tf`: the security groups, the EC2 Instance Connect Endpoint (or the SSM endpoints, IAM role and jump host), the nodes |
| `./deploy.sh` after Deploy Cluster (Step 8) | `nlb.tf` with `create_nlb = true`: the internal NLB on the VIP, its target groups and listeners |
| `./deploy.sh --public` / `--airgapped` | `public.tf` with `public_access = true` / `false`: the internet gateway, public subnet and internet-facing NLB |
| `./teardown.sh` | `terraform destroy` |

Use one or the other for a deployment: don't run `../deploy.sh` or `../teardown.sh` on a
`name_prefix` that Terraform manages.

## Before you start

- Terraform 1.5 or later, and the AWS provider it downloads (5.70 or later).
- AWS credentials for the region; Terraform uses the same ones as the AWS CLI.
- For the steps after Terraform, the tools in [../INSTALL.md, Before you start](../INSTALL.md#before-you-start).
- `../user-data.yaml`: copy `../user-data.yaml.example`, then set the password and your SSH public
  key (INSTALL.md Step 5).

## Flow

1. **Settings** (INSTALL.md Step 1):

   ```
   cd terraform
   cp terraform.tfvars.example terraform.tfvars    # set the values under REQUIRED
   ```

   The same choices as `config.env`: `access_method`, `app_count` and the rest. Each has a
   one-line description in the file.

2. **Everything except the NLB** (INSTALL.md Steps 2-5). Leave `create_nlb = false`:

   ```
   terraform init
   terraform apply
   ```

   It prints the node IPs, the VIP, the Storage Pool Drive and the next steps
   (`terraform output next_steps` shows them again).

3. **Settings for the helper scripts, once.** Terraform writes them to the folder where the
   scripts keep each deployment's settings:

   ```
   mkdir -p ../deployments
   terraform output -raw config_env > ../deployments/<name_prefix>.env
   ```

   Give that file to each helper script with `-c`, as below.

4. **From the repository folder:** wait for Local UI, link the nodes, and create the cluster
   (INSTALL.md Steps 6-8):

   ```
   cd ..
   ./connect.sh -c deployments/<name_prefix>.env wait       # until every Local UI answers (25-30 minutes)
   ./connect.sh -c deployments/<name_prefix>.env link       # links nodes 2 and 3 to node 1; prints the Storage Pool Drive
   ./connect.sh -c deployments/<name_prefix>.env localui    # Local UI on node 1: https://localhost:5080
   ```

   In Local UI, create the cluster with the VIP (`nlb_private_ip`), the settings in INSTALL.md
   Step 8 and the Storage Pool Drive, and click **Deploy Cluster**.

5. **Right after Deploy Cluster, the NLB:** set `create_nlb = true` in `terraform.tfvars`, then:

   ```
   cd terraform
   terraform apply
   ```

   The NLB has to wait until now: Local UI refuses a VIP that any device already owns, and an
   NLB's IP belongs to its network interface.

6. **From the repository folder** (INSTALL.md Steps 9-10):

   ```
   cd ..
   ./status.sh -c deployments/<name_prefix>.env --watch     # until 6443, 30003 and 443 are healthy (20-30 minutes)
   ./connect.sh -c deployments/<name_prefix>.env console    # VerteX at https://localhost:8443/system
   ./configure.sh -c deployments/<name_prefix>.env          # the system console and a tenant, from system.env
   ```

## Optional: public access

Off by default (airgapped). To open VerteX, its internal registry and node 1's Local UI to the
addresses you allow, for example for an evaluation from your workstation, set in
`terraform.tfvars`:

```
public_access       = true
public_access_cidrs = ["203.0.113.10/32"]    # your public IP: curl https://checkip.amazonaws.com
```

and apply. It adds an internet gateway, a public subnet (`public_cidr`, default `10.0.250.0/27`)
with a route table of its own, and an internet-facing NLB. The NLB sends VerteX (443) and the
registry (30003) to every node and Local UI (5080) to node 1, and accepts only
`public_access_cidrs`. The nodes keep no
public IP and no route to the internet, and their security group rules don't change.
`terraform output public_access` shows where to connect:

- **VerteX:** `https://<public IP>/system`, and `https://<public IP>/` for tenants. Use the IP
  address: VerteX reads the first part of a host name as a tenant name, so tenant sign-in through
  the NLB's DNS name fails.
- **The registry (Zot):** `https://<public IP>:30003`; sign in as the OCI Pack Registry Username
  (`admin` unless you changed it) with the OCI Pack Registry Password.
- **Local UI on node 1:** `https://<NLB DNS name>:5080`, so its sign-in stays apart from VerteX's.

Set `public_access = false` and apply to remove all of it again. Terraform waits while AWS
releases the NLB's addresses, which takes a few minutes. See also
[../INSTALL.md, Optional: public access](../INSTALL.md#optional-public-access).

## Teardown

```
cd terraform
terraform destroy
```

It deletes everything this configuration created, including the nodes' volumes and public
access. Then delete `../deployments/<name_prefix>.env`. To remove just the NLB, set
`create_nlb = false` and apply.

## Notes

- **Checks:** the variables carry the same checks as `../config.env`: names, CIDRs, and a root
  volume of at least 300 GB. Before creating anything, Terraform also checks that:
  - the AMI and the key pair exist;
  - the VIP is an address AWS lets you assign in the subnet;
  - the user data starts with `#cloud-config` and holds your SSH key.
- **Changing nodes later:** a node is never replaced or restarted because `ami_id` or the user data
  changed; both only matter at first boot. Changing the instance type stops and starts the nodes,
  so don't do that to a running cluster.
- **State:** `terraform.tfstate` is kept in this folder unless you add a backend (`versions.tf` has
  an S3 example). It holds the deployment's resource IDs and the nodes' user data, which includes
  your Local UI password. Keep it private: `chmod 600 terraform.tfstate*`, or for a shared
  deployment, an encrypted S3 bucket with restricted access. Plans show the user data as
  `(sensitive value)`. Keep the state, too: without it, Terraform can't update or remove what it
  built.
