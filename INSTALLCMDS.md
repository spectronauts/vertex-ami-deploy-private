# VerteX 4.10.14 appliance on AWS GovCloud: commands

The commands from [INSTALL.md](INSTALL.md), in order, with their options. Section numbers match
INSTALL.md's steps, which explain each one. Run them from this directory. Every script also takes
`-c <file>` to use a settings file other than `config.env`. `create-aws-infra.sh` and `deploy.sh`
save each deployment's settings as `deployments/<NAME_PREFIX>.env`, so `-c deployments/<NAME_PREFIX>.env`
reaches any deployment you built.

Building the AWS side with Terraform? Run the commands in [terraform/README.md](terraform/README.md)
instead of Steps 2-5 and the NLB in Step 8; everything else here is the same.

## 1. Configure

```bash
cp config.env.example config.env
cp user-data.yaml.example user-data.yaml    # set the Local UI password and your SSH public key
ssh-keygen -y -f <key>.pem                  # prints the public key for ssh_authorized_keys (one line)
```

The settings in `config.env`:

```bash
# REQUIRED
REGION="us-gov-west-1"
NAME_PREFIX="vxp"                    # unique per deployment; up to 20 letters, digits, dashes
AMI_ID="<appliance-ami-id>"          # the VerteX appliance AMI Spectro Cloud shares with you
KEY_NAME="<key-pair-name>"           # EC2 key pair; installed for kairos
SSH_KEY_FILE="<path-to-key.pem>"     # KEY_NAME's private key
NLB_PRIVATE_IP="10.0.11.210"         # the VIP: a free IP in PRIVATE_CIDR

# OPTIONAL: nodes
APP_COUNT="3"                        # 3 | 1
INSTANCE_TYPE="m5.2xlarge"
ROOT_VOLUME_SIZE_GB="500"            # at least 300; 500 recommended
DATA_VOLUME_SIZE_GB="500"            # at least 500
USER_DATA_FILE="user-data.yaml"

# OPTIONAL: network
AZ=""                                # empty = the first zone that offers INSTANCE_TYPE
VPC_CIDR="10.0.0.0/16"
PRIVATE_CIDR="10.0.11.0/24"

# OPTIONAL: access
ACCESS_METHOD="eice"                 # eice | ssm
JUMP_INSTANCE_TYPE="t3.micro"        # ssm only
SSH_USER="kairos"
LOCALUI_USER=""                      # empty = the first user in user-data.yaml

# OPTIONAL: public access (./deploy.sh --public)
PUBLIC_ACCESS_CIDRS=""               # allowed addresses; empty = this machine's public IP
PUBLIC_CIDR="10.0.250.0/27"          # the public subnet: inside VPC_CIDR, apart from PRIVATE_CIDR

# OPTIONAL: logs
LOG_DIR="logs"
```

## 2. Network

```bash
./create-aws-infra.sh             # VPC, private subnet, route table with no default route
```

## 3-5. Security groups, access path, nodes (no NLB yet)

```bash
./deploy.sh --preflight-only      # checks settings, tools and credentials; creates nothing
./deploy.sh --no-nlb              # security groups, EICE or SSM access, the nodes; not the NLB
                                  # options: -c <file>  --preflight-only  --no-nlb  -h
```

By hand, the EICE endpoint:

```bash
aws ec2 create-instance-connect-endpoint --subnet-id <private-subnet-id> \
  --security-group-ids <access-sg-id> --no-preserve-client-ip
```

## 6. Wait for Local UI (25-30 minutes), then forward it

```bash
./connect.sh wait                 # one line per node until every Local UI answers, then the
                                  # next steps (./deploy.sh --no-nlb runs this itself)
./connect.sh nodes                # node number, instance ID and private IP
./connect.sh localui              # node 1 https://localhost:5080
                                  # node 2 https://127.0.0.1:5081
                                  # node 3 https://[::1]:5082   (Ctrl-C to stop)
```

By hand, SSH through EICE, and a Session Manager port forward:

```bash
ssh -i <key>.pem -o ProxyCommand="aws ec2-instance-connect open-tunnel --instance-id %h" kairos@<node-instance-id>

aws ssm start-session --target <jump-host-id> --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters '{"host":["<node-ip>"],"portNumber":["5080"],"localPortNumber":["5080"]}'
```

## 7. Link the nodes (three nodes only)

```bash
./connect.sh link                 # signs in with the user and password in user-data.yaml
                                  # (LOCALUI_USER and LOCALUI_PASSWORD override; asks if hashed),
                                  # links nodes 2 and 3 to node 1, waits until node 1 shows every
                                  # node Ready, Synced and Healthy, then prints each node's data
                                  # drive (Storage Pool Drive) and the next steps; safe to re-run
./connect.sh disks                # just the data drive: Storage Pool Drive for the cluster profile
```

## 8. Create the cluster, then the NLB

In Local UI on node 1, **Cluster** > **Create cluster**. In **Profile Config**, set:

- the OCI Pack Registry Password;
- your Ubuntu Pro Token;
- Storage Pool Drive = the data drive printed above (`/dev/nvme1n1` on m5);
- CSI Placement Count and Mongo Replicas: 3, or both 1 for a single node.

Then set VIP = `NLB_PRIVATE_IP` and click **Deploy Cluster**. Within a minute:

```bash
./deploy.sh                       # creates the NLB on the VIP, its target groups and listeners
./status.sh --watch               # live: the NLB's state and each port's health, with the
                                  # elapsed time, until all are healthy (6443, 30003, then 443)
                                  # options: -c <file>  --watch (without it: a snapshot)
./connect.sh ssh 1                # options: ssh [N], N = node number (default 1)
sudo journalctl -u stylus-agent -f    # on the node: follow the install
```

By hand, the NLB:

```bash
aws elbv2 create-load-balancer --name <prefix>-nlb --type network --scheme internal \
  --subnet-mappings SubnetId=<private-subnet-id>,PrivateIPv4Address=10.0.11.210 \
  --security-groups <nlb-sg-id>

for port in 443 6443 30003 5080; do
  tg=$(aws elbv2 create-target-group --name <prefix>-tg-$port --protocol TCP --port $port \
         --vpc-id <vpc-id> --target-type instance --health-check-protocol TCP \
         --query 'TargetGroups[0].TargetGroupArn' --output text)
  aws elbv2 modify-target-group-attributes --target-group-arn "$tg" \
    --attributes Key=preserve_client_ip.enabled,Value=false
  aws elbv2 register-targets --target-group-arn "$tg" \
    --targets Id=<node-1-instance-id> Id=<node-2-instance-id> Id=<node-3-instance-id>
  aws elbv2 create-listener --load-balancer-arn <nlb-arn> --protocol TCP --port $port \
    --default-actions Type=forward,TargetGroupArn=$tg
done
```

## 9. Validate

```bash
./status.sh                       # snapshot: every target group healthy on every node
./connect.sh ssh 1                # then, on node 1:
sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get nodes      # every node Ready
sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get pods -A    # all Running or Completed
curl -sk https://10.0.11.210:6443/healthz                           # ok (or 401/403)
curl -m 5 https://example.com                                       # must fail: no way out
```

The VerteX console from your workstation:

```bash
./connect.sh console              # VIP 443 -> https://localhost:8443 (/system: the system console)
                                  # options: console [port]   (Ctrl-C to stop)
```

The internal registry (Zot) from your workstation:

```bash
./connect.sh registry             # VIP 30003 -> https://localhost:30003: Zot's sign-in page; user
                                  # admin (OCI Pack Registry Username), password = the OCI Pack
                                  # Registry Password; options: registry [port]   (Ctrl-C to stop)
```

kubectl from your workstation:

```bash
./connect.sh kubeconfig           # writes kubeconfig-<NAME_PREFIX>; options: kubeconfig [file]
./connect.sh api                  # in another terminal: VIP 6443 -> localhost:6443 (Ctrl-C to stop)
kubectl --kubeconfig kubeconfig-<NAME_PREFIX> get nodes
```

By hand, point a copy of `admin.conf` at the forward:

```bash
kubectl --kubeconfig <file> config set-cluster kubernetes \
  --server=https://localhost:6443 --tls-server-name=kubernetes
```

## 10. Configure the system console and a tenant

First sign-in: `admin` / `admin`, then a new password and your email. VerteX runs in a 30-day
trial until it is activated.

```bash
cp system.env.example system.env && chmod 600 system.env    # fill in; only the admin block is required
./configure.sh --dry-run          # check the settings and sign in; change nothing
./configure.sh                    # options: -c <file>  -s <system.env>  --url https://<host>  --dry-run
```

With `TENANT_ADMIN_PASSWORD` set, it activates the tenant: it sets the admin's password through
the activation link. Without it, it prints the activation link to open through
`./connect.sh console` (`https://localhost:8443/auth/password/.../activate`).

To give VerteX a domain name and a trusted certificate, see
[DNS-AND-CERTIFICATES.md](DNS-AND-CERTIFICATES.md).

## Optional: public access

```bash
./deploy.sh --public              # internet gateway, public subnet, internet-facing NLB: VerteX on
                                  # https://<public IP>/ (by IP, not DNS name), the registry on
                                  # https://<public IP>:30003, node 1's Local UI on
                                  # https://<NLB DNS name>:5080; only PUBLIC_ACCESS_CIDRS gets in
./status.sh                       # where to connect, who is allowed in, target health
./deploy.sh --airgapped           # removes all of it
                                  # options: -c <file>  --preflight-only
```

## Troubleshooting

Every run writes a log in `logs/`, with passwords and tokens masked. To list the newest, and
follow one live:

```bash
ls -t logs/ | head -5
tail -f "$(ls -t logs/*.log | head -1)"
```

A node's status check stays "impaired" after its reset:

```bash
aws ec2 reboot-instances --instance-ids <node-instance-id>
```

"VIP address is already assigned to a device on the network": remove the NLB, wait about a
minute, create the cluster, then run `./deploy.sh`:

```bash
./teardown.sh --nlb-only
```

## Teardown

```bash
ls deployments/                   # one saved settings file per deployment
./teardown.sh -c deployments/<NAME_PREFIX>.env    # everything, public access included, after you
                                                  # type NAME_PREFIX; then removes that file
./teardown.sh --nlb-only          # just the NLB and its listeners
                                  # options: -c <file>  --nlb-only
```

With Terraform: `terraform destroy` in `terraform/`, then delete `deployments/<name_prefix>.env`.
