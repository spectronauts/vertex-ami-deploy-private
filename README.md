# VerteX appliance on AWS GovCloud: airgapped install

This kit installs the Palette VerteX Management Appliance (4.10.14) on AWS into a VPC with **no
public subnets**: no internet gateway, no NAT gateway, no public IPs, and no route to the
internet. There is no bastion. You reach the nodes from your workstation through an AWS service,
and the kit takes you from an empty AWS account to a running VerteX with a tenant.

The scripts build the AWS side (or Terraform does, if you prefer), wait for the nodes, link them,
create the load balancer on the cluster's virtual IP at the right moment, and configures the
system console. Each step is also described for doing by hand.

![Architecture: your workstation reaches a private subnet through an EC2 Instance Connect Endpoint or Session Manager; an internal NLB on the VIP fronts three appliance nodes, which also talk to each other directly. Public access and a Route 53 private zone are optional.](architecture.svg)

## Start here

1. **Choose your options** in the [decision matrix](#decision-matrix) below.
2. **Check the prerequisites** in [INSTALL.md, Before you start](INSTALL.md#before-you-start).
3. **Install** with [INSTALL.md](INSTALL.md), the full guide. [INSTALLCMDS.md](INSTALLCMDS.md)
   has just its commands. To build the AWS side with Terraform instead of the scripts, follow
   [terraform/README.md](terraform/README.md), which returns you to INSTALL.md for the steps in
   Local UI.
4. **Optionally, give VerteX a domain name** and a trusted certificate with
   [DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md).

## Decision matrix

Each row is one choice. The first option is the default; the kit works without changing any of
them.

| Decision | Options | Choose this when | Where you set it |
| --- | --- | --- | --- |
| **How to build the AWS side** | **Scripts** (default) | You want the fewest tools: bash and the AWS CLI. `./teardown.sh` removes everything. | INSTALL.md, Steps 2-5 and 8 |
| | **Terraform** | You manage infrastructure as code: plans to review, shared state, your own pipeline. Same resources and names as the scripts. | [terraform/README.md](terraform/README.md) |
| **How you reach the nodes** | **EC2 Instance Connect Endpoint** (default) | No hourly cost and nothing to patch. Needs OpenSSH and your EC2 private key on the workstation. | `ACCESS_METHOD="eice"` (Terraform: `access_method`) |
| | **Session Manager** | Access must be controlled through IAM, or SSH (port 22) isn't allowed. Adds three interface endpoints and a small jump host, billed hourly. Needs the Session Manager plugin. | `ACCESS_METHOD="ssm"` |
| **How many nodes** | **3** (default) | Production: high availability, and the cluster survives the loss of one node. | `APP_COUNT="3"` (Terraform: `app_count`) |
| | **1** | Evaluation or lab use, no high availability. In Local UI, also set CSI Placement Count and Mongo Replicas to 1 (INSTALL.md Step 8). | `APP_COUNT="1"` |
| **How users reach VerteX** | **The cluster VIP** (default) | Nothing more to set up. Browsers warn about VerteX's self-signed certificate. | Nothing to set |
| | **Your domain name** | Users need a trusted certificate, or tenants use single sign-on (each tenant gets its own subdomain). Needs DNS records and a certificate. | [DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md) |
| **System console setup** | **`./configure.sh`** (default) | You want the settings in a reviewable file and applied the same way every time: admin password, activation, domain and TLS, SMTP, banners, a tenant and its sign-on. | `system.env` (INSTALL.md Step 10) |
| | **By hand** | A few settings, set once in the system console. | The system console |
| **Network exposure** | **Airgapped** (default) | Production, and anything that must stay off the internet. | Nothing to set |
| | **Public access, for the addresses you allow** | An evaluation or demonstration from a workstation outside your network. Adds an internet gateway, a public subnet and an internet-facing load balancer; the nodes stay private. Switch it off again when you're done. | `./deploy.sh --public` and `--airgapped` (Terraform: `public_access`), [INSTALL.md, Public access](INSTALL.md#optional-public-access) |

## Documents

| Document | Use it for |
| --- | --- |
| [INSTALL.md](INSTALL.md) | The install guide: prerequisites, every step with what it builds and why, validation, troubleshooting and teardown |
| [INSTALLCMDS.md](INSTALLCMDS.md) | The same steps as commands only, with each script's options |
| [terraform/README.md](terraform/README.md) | Building and removing the AWS side with Terraform |
| [DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md) | Giving VerteX a domain name: DNS records, the TLS certificate, and where each goes |
| [link-nodes/README.md](link-nodes/README.md) | A standalone script that links appliance nodes, however they were deployed |

## Repository contents

| Path | What it is |
| --- | --- |
| `config.env.example` | Deployment settings. Copy to `config.env` and set the six values under REQUIRED. |
| `user-data.yaml.example` | Node user data that creates your Local UI user. Copy to `user-data.yaml`, then set the password and your SSH public key. |
| `system.env.example` | System console and tenant settings for `configure.sh`. Copy to `system.env`. |
| `deployments/` | Each deployment's settings, saved by `create-aws-infra.sh` and `deploy.sh` as `<NAME_PREFIX>.env` and removed by `teardown.sh`. Give one to any script with `-c`, for example `./teardown.sh -c deployments/vxp.env`. |
| `create-aws-infra.sh` | The VPC and its private subnet. Refuses any internet gateway or default route that public access didn't add. |
| `deploy.sh` | Security groups, the access path and the nodes (`--no-nlb`), then the internal NLB on the VIP. `--public` and `--airgapped` switch public access on and off. |
| `connect.sh` | Your way in: Local UI, linking the nodes, data drives, the VerteX console, the internal registry, SSH, the Kubernetes API, a kubeconfig. |
| `status.sh` | Instances, access path, public access, the NLB and its target health. `--watch` follows it live. |
| `configure.sh` | Applies `system.env` through the VerteX API. |
| `teardown.sh` | Deletes everything the scripts built, after a typed confirmation. |
| `lib.sh` | Shared by the scripts: settings checks, logging, waiting, lookups. |
| `terraform/` | The AWS side as Terraform. |
| `link-nodes/` | The standalone linking script. |
| `architecture.svg`, `architecture.excalidraw` | The diagram above, and its editable source (open it at excalidraw.com or with the VS Code Excalidraw extension). |

`config.env`, `user-data.yaml`, `system.env`, the saved settings in `deployments/`, Terraform's
settings and state, kubeconfig files and run logs hold passwords or deployment details. They are listed in `.gitignore`; keep them
private.

## Logs

Every script run writes a log and prints its path first: `logs/<script>-<NAME_PREFIX>-<UTC time>.log`
(`connect.sh` adds the command, as in `logs/connect-link-vxp-20261016T150000Z.log`). The
terminal output stays short; the log has the detail:

- the run: arguments, the settings file and its values, the workstation, tool versions and the
  AWS identity
- every AWS CLI call: arguments, exit code, time taken, output and any error, including errors
  the terminal doesn't show
- every Local UI API call that `./connect.sh link` makes: method, path, HTTP status, time taken,
  request and response
- SSH and Session Manager forwards, each check made while waiting, and the AWS resources before
  `./teardown.sh` deletes them
- where a run stopped and why, if it fails

Passwords, Local UI sign-in tokens, link tokens and AWS secret keys appear as `<redacted>`, and
only you can read the files. Set `LOG_DIR` in `config.env` to keep them elsewhere. To follow a run
from another terminal: `tail -f "$(ls -t logs/*.log | head -1)"`.

## Getting help

Start with [INSTALL.md, Troubleshooting](INSTALL.md#troubleshooting). If you contact Spectro
Cloud support, include the log of the run that failed.
