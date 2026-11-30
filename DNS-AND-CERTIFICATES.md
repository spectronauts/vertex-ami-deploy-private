# DNS and certificates for VerteX

VerteX installs with the cluster VIP as its address and a self-signed certificate. That works, with
a browser warning, as long as users reach it by IP address. To give it a name users trust, you need
DNS records for that name and a TLS certificate for it. This page lists what is required, where
each piece goes, and when, following the Spectro Cloud documentation ([sources](#sources)).

It is optional: see "How users reach VerteX" in the [README's decision matrix](README.md#decision-matrix).

The examples use `vertex.example.com` as the name and `10.0.11.210` as the VIP (`NLB_PRIVATE_IP`
in `config.env`, or `nlb_private_ip` with Terraform).

## What you need

| Item | Needed | Where it goes | When |
| --- | --- | --- | --- |
| DNS record: `vertex.example.com` → VIP | To use a name instead of the IP | A Route 53 private hosted zone for the VPC, and the DNS your users use | Before VerteX is given the name |
| DNS record: `*.vertex.example.com` → VIP | Recommended. Once a tenant uses single sign-on, its users sign in at `<tenant>.vertex.example.com`, and the wildcard covers every tenant. | Same | Same |
| TLS certificate, key and CA for the name | To replace the self-signed certificate | System console: **Administration** > **System Address** (or `./configure.sh`) | Any time after install |
| Local UI certificate (port 5080) | No action | | |
| Internal registry certificate (VIP port 30003) | No action at install; rotation from 4.10.25 on (below) | | |

## 1. Choose the name

Pick one fully qualified domain name (FQDN) for VerteX, such as `vertex.example.com`. Tenants get a
subdomain of it: a tenant named `tenant1` is at `tenant1.vertex.example.com`.

With one tenant, local accounts and single sign-on (SSO) off, users can reach VerteX at its IP
address or any name that resolves to it. Once a tenant uses SSO, its users sign in at the tenant's
subdomain, which is why Spectro Cloud recommends the wildcard record.

You can give VerteX the name at either of two points:

- **At install (simplest):** in Local UI, **Profile Config** > **Management Plane** > **Root
  Domain** (INSTALL.md Step 8). Its default is the VIP; enter the FQDN instead. Create the DNS
  records (section 2) before you click **Deploy Cluster**.
- **After install:** in the system console, **Administration** > **System Address**, together with
  the certificate (section 3). Clusters that VerteX deployed before the change may need their
  address updated (section 4).

## 2. Add the DNS records

**The name must resolve inside the VPC.** Spectro Cloud requires the system address to be
reachable from the system console, and the clusters VerteX manages connect back to it by that
address. In this private-only VPC, that means a Route 53 private hosted zone associated with the
VPC. Private hosted zones need the VPC's DNS support and DNS hostnames on, which
`./create-aws-infra.sh` (and Terraform) turn on.

| Name | Type | Value |
| --- | --- | --- |
| `vertex.example.com` | A | `10.0.11.210` (the VIP) |
| `*.vertex.example.com` | A | `10.0.11.210` |

Point both at the VIP: it is the NLB's fixed private IP, and the NLB forwards VerteX's port 443
to the nodes.

With the AWS CLI (replace the VPC ID; the zone ID is in the first command's output):

```
aws route53 create-hosted-zone --name vertex.example.com --caller-reference vertex-$(date +%s) \
  --vpc VPCRegion=us-gov-west-1,VPCId=<vpc-id> --hosted-zone-config PrivateZone=true

cat > records.json <<'EOF'
{"Changes": [
  {"Action": "UPSERT", "ResourceRecordSet": {"Name": "vertex.example.com", "Type": "A", "TTL": 300,
    "ResourceRecords": [{"Value": "10.0.11.210"}]}},
  {"Action": "UPSERT", "ResourceRecordSet": {"Name": "*.vertex.example.com", "Type": "A", "TTL": 300,
    "ResourceRecords": [{"Value": "10.0.11.210"}]}}
]}
EOF
aws route53 change-resource-record-sets --hosted-zone-id <zone-id> --change-batch file://records.json
```

Check it from a node (`./connect.sh ssh 1`):

```
getent hosts vertex.example.com tenant1.vertex.example.com     # both print 10.0.11.210
```

**Your users' workstations** don't see a private hosted zone. Either:

- your DNS team adds the same two records to the DNS your users use, or forwards
  `vertex.example.com` to a Route 53 Resolver inbound endpoint in the VPC; or
- through `./connect.sh console`, which forwards the VIP's port 443 to local port 8443, add the
  names to `/etc/hosts` on the workstation and use port 8443. A hosts file takes no wildcards, so
  list each tenant:

  ```
  127.0.0.1  vertex.example.com tenant1.vertex.example.com
  ```

  Then open `https://vertex.example.com:8443/system`.

## 3. Add the certificate

**Requirements:**

- An x509 certificate and its private key, in PEM format. The certificate file must contain the
  full chain. Your security team or certificate authority provides these.
- The certificate authority (CA) certificate that issued it, also in PEM format.
- Subject Alternative Names (SANs) that cover:
  - `vertex.example.com`;
  - `*.vertex.example.com`, if tenants will use their subdomains (SSO);
  - **the previous address.** The certificate must also include the DNS name or IP address VerteX
    used before. After an install with the default Root Domain, that is the VIP, as an IP SAN
    (`10.0.11.210`).
- Not expired. VerteX validates the address, certificate, key and CA together, and shows an error
  if they don't match.

For example, a certificate request with:

```
subjectAltName = DNS:vertex.example.com, DNS:*.vertex.example.com, IP:10.0.11.210
```

**Where to add it:**

- **The system console:** **Administration** > **System Address**. Enter the FQDN in **System
  Address (UI and API)**. The **Certificate**, **Key** and **Certificate Authority** fields take
  base64-encoded files:

  ```
  base64 < certificate.crt | tr -d '\n'
  ```

  Repeat for the key and the CA file, paste each into its field, and click **Update**.
- **Or `./configure.sh`:** in `system.env`, set `DOMAIN_HOST` to the FQDN, and `TLS_CERT_FILE`,
  `TLS_KEY_FILE` and `TLS_CA_CERT_FILE` to the PEM files. It base64-encodes them, checks that the
  certificate hasn't expired and names `DOMAIN_HOST`, and uploads them.

VerteX then refreshes its listening ports and starts using the new certificate. Sign out of the
system console and close the browser, which keeps the old connection open. Then open
`https://vertex.example.com/system`.

To see the certificate VerteX now serves, from a node:

```
openssl s_client -connect 10.0.11.210:443 -servername vertex.example.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -enddate -text | grep -E 'Subject:|Not After|DNS:'
```

You can replace the certificate again at any time, before it expires for example, the same way.

## 4. Changing the address later

Changing the system address after VerteX has deployed clusters can disconnect them:

- Keep both the old and the new address resolving, and in the certificate, until every cluster
  uses the new address.
- A cluster that shows **Unknown** after the change needs its address updated by hand:
  1. Sign in to VerteX at the new address. Under **Clusters**, select the cluster, and on its
     **Overview** tab download its kubeconfig.
  2. `export KUBECONFIG=<path-to-the-kubeconfig>`
  3. `kubectl get namespaces`, and note the one named `cluster-<id>`.
  4. `kubectl edit configmap hubble-info --namespace cluster-<id>`, set `apiEndpoint` to the new
     address, then save and exit.

  Repeat for each cluster that shows **Unknown**.

Setting the name at install (section 1) avoids this.

## Certificates that need no action

- **Local UI (port 5080 on each node)** uses a self-signed certificate. The browser warning is
  expected.
- **The internal registry (VIP port 30003)** gets its certificate from the appliance. From VerteX
  4.10.25, the appliance can rotate it automatically, but rotation is off after an upgrade:
  1. Don't turn it on during the upgrade.
  2. After upgrading, resume any paused agent upgrades and wait for them to finish.
  3. In Local UI, open **Cluster** > **Configuration** > **Applications Config** > **Container
     Registry**, turn on **Enable Certificate Rotation**, and click **Update**.

  An upgrade to 4.10.25 itself includes a one-time script; follow Spectro Cloud's upgrade guide.
  Without rotation, the registry certificate is never renewed. It eventually expires, and clusters
  then can't pull images from the registry.
- **An external registry** applies only if you set **In Cluster Registry** to `False`. Its CA
  certificate goes in **OCI Pack Registry Ca Cert** under **Profile Config** > **Container
  Registry**, base64-encoded on one line (`base64 < ca.crt | tr -d '\n'`).

## Optional: reverse proxy (Spectro Proxy)

If you add Spectro Proxy so users can reach the APIs of clusters that VerteX manages, it needs its
own domain name (a CNAME record pointing to its load balancer) and a certificate that matches that
name. `system.env` has its settings; see Spectro Cloud's reverse proxy guide below.

## Sources

Spectro Cloud documentation for VerteX 4.10:

- [VerteX Management Appliance](https://version-4-10.legacy.docs.spectrocloud.com/vertex/install-palette-vertex/vertex-management-appliance/):
  Root Domain, the registry settings and self-signed certificates at install
- [System Address Management](https://docs.spectrocloud.com/vertex/system-management/ssl-certificate-management/):
  the system address, certificate requirements and upload, and reconciling clusters
- [Install VerteX on VMware](https://docs.spectrocloud.com/vertex/install-palette-vertex/install-on-vmware/install/):
  tenant subdomains and the wildcard DNS record
- [Upgrade the VerteX Management Appliance](https://docs.spectrocloud.com/vertex/upgrade/vertex-management-appliance/):
  registry certificate rotation
- [Reverse Proxy](https://docs.spectrocloud.com/vertex/system-management/reverse-proxy/)

AWS documentation:

- [Working with private hosted zones](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/hosted-zones-private.html)
- [Route 53 Resolver](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resolver.html):
  inbound endpoints, for resolving the private zone from your network
