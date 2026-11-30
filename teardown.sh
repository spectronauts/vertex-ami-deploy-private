#!/usr/bin/env bash
# Remove everything create-aws-infra.sh and deploy.sh built for one NAME_PREFIX: public access
# (if on), NLB and target groups, instances, the access path (EC2 Instance Connect Endpoint, or
# SSM endpoints and the jump host's IAM role), route table, subnet, security groups, VPC. Asks first.
# Then removes the deployment's saved settings (deployments/<NAME_PREFIX>.env), once the VPC is gone.
#
# Usage: ./teardown.sh [-c config.env] [--nlb-only]
#   --nlb-only  delete just the NLB and its listeners; keep target groups and everything else

set -euo pipefail
SCRIPT_ARGS=("$@")
NLB_ONLY="false"
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c) CONFIG="$2"; shift 2 ;;
    --nlb-only) NLB_ONLY="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
cd "$(dirname "$0")"
# shellcheck source=lib.sh
source ./lib.sh
require_aws

nlb_gone() {  # wait_until check: NLB_ARN deleted (AWS answers LoadBalancerNotFound)
  local out
  if out=$(aws elbv2 describe-load-balancers --load-balancer-arns "$NLB_ARN" --query 'LoadBalancers[0].State.Code' --output text 2>&1); then
    WAIT_STATE="still $out"; return 1
  fi
  if [[ "$out" == *LoadBalancerNotFound* ]]; then WAIT_STATE="deleted"; return 0; fi
  WAIT_STATE="checking (AWS error; see the log)"; return 1
}
instances_gone() {  # wait_until check: every instance in IDS terminated
  local states s g=0
  states=$(aws_q ec2 describe-instances --instance-ids "${IDS[@]}" --query 'Reservations[].Instances[].State.Name' | tr '\t' '\n') || true
  for s in $states; do if [[ "$s" == terminated ]]; then g=$((g + 1)); fi; done
  WAIT_STATE="$g of ${#IDS[@]} terminated"
  [[ $g -eq ${#IDS[@]} ]]
}

if [[ "$NLB_ONLY" == "true" ]]; then
  NLB_ARN=$(nlb_arn)
  [[ -n "$NLB_ARN" ]] || { log "No ${NAME_PREFIX}-nlb to delete."; exit 0; }
  read -r -p "Delete ${NAME_PREFIX}-nlb (private IP $(nlb_private_ip "$NLB_ARN")) and its listeners? Type the NAME_PREFIX ($NAME_PREFIX): " answer
  logf INFO "Confirmation typed: '$answer'"
  [[ "$answer" == "$NAME_PREFIX" ]] || { echo "Cancelled."; logf INFO "Cancelled"; exit 1; }
  log "Deleting NLB ${NAME_PREFIX}-nlb (target groups kept)"
  aws elbv2 delete-load-balancer --load-balancer-arn "$NLB_ARN"
  wait_until "Deleting NLB ${NAME_PREFIX}-nlb" "NLB ${NAME_PREFIX}-nlb deleted" 600 5 nlb_gone || warn "The NLB is still being deleted; check the console."
  log "NLB deleted. Its IP is free about a minute later; ./deploy.sh re-creates it."
  exit 0
fi

VPC_ID=$(vpc_id)
# For the log: what exists before anything is deleted.
logf INFO "Inventory of '$NAME_PREFIX' before teardown (VPC ${VPC_ID:-not found}):"
log_detail aws ec2 describe-instances --filters "Name=tag:$TAG_KEY,Values=$NAME_PREFIX" --output json --query \
    'Reservations[].Instances[].{Name:Tags[?Key==`Name`]|[0].Value,Id:InstanceId,State:State.Name,Ip:PrivateIpAddress,Volumes:BlockDeviceMappings[].Ebs.VolumeId}'
log_detail aws elbv2 describe-load-balancers --names "${NAME_PREFIX}-nlb" --output json \
    --query 'LoadBalancers[].{Arn:LoadBalancerArn,State:State.Code,Dns:DNSName}'
log_detail aws elbv2 describe-load-balancers --names "${NAME_PREFIX}-public-nlb" --output json \
    --query 'LoadBalancers[].{Arn:LoadBalancerArn,State:State.Code,Dns:DNSName}'
log_detail aws ec2 describe-internet-gateways --filters "Name=tag:$TAG_KEY,Values=$NAME_PREFIX" --output json \
    --query 'InternetGateways[].{Id:InternetGatewayId,Attached:Attachments[].VpcId}'
log_detail aws ec2 describe-instance-connect-endpoints --filters "Name=tag:$TAG_KEY,Values=$NAME_PREFIX" --output json \
    --query 'InstanceConnectEndpoints[].{Id:InstanceConnectEndpointId,State:State}'
if [[ -n "$VPC_ID" ]]; then
  log_detail aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC_ID" --output json \
      --query 'VpcEndpoints[].{Id:VpcEndpointId,Service:ServiceName,State:State}'
  log_detail aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" --output json --query 'Subnets[].{Id:SubnetId,Cidr:CidrBlock}'
  log_detail aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" --output json --query 'SecurityGroups[].{Id:GroupId,Name:GroupName}'
  log_detail aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=$VPC_ID" --output json \
      --query 'NetworkInterfaces[].{Id:NetworkInterfaceId,Type:InterfaceType,Status:Status,Ip:PrivateIpAddress,Description:Description}'
fi
echo "This permanently deletes the '$NAME_PREFIX' deployment in $REGION: public access if it is on,"
echo "the NLB, all instances and their volumes, the access path, and the VPC ${VPC_ID:-<not found>}"
echo "with everything in it."
read -r -p "Type the NAME_PREFIX ($NAME_PREFIX) to continue: " answer
logf INFO "Confirmation typed: '$answer'"
[[ "$answer" == "$NAME_PREFIX" ]] || { echo "Cancelled."; logf INFO "Cancelled"; exit 1; }

# 1. Public access (./deploy.sh --public), if it is on: its NLB, subnet and internet gateway
remove_public_access

# 2. NLB and target groups
NLB_ARN=$(nlb_arn)
if [[ -n "$NLB_ARN" ]]; then
  log "Deleting NLB ${NAME_PREFIX}-nlb"
  aws elbv2 delete-load-balancer --load-balancer-arn "$NLB_ARN"
  wait_until "Deleting NLB ${NAME_PREFIX}-nlb" "NLB ${NAME_PREFIX}-nlb deleted" 600 5 nlb_gone || warn "The NLB is still being deleted; check the console."
fi
for port in $APP_PORTS; do
  tg=$(none_to_empty "$(aws_q elbv2 describe-target-groups --names "${NAME_PREFIX}-tg-$port" --query 'TargetGroups[0].TargetGroupArn' || true)")
  [[ -z "$tg" ]] || { log "Deleting target group ${NAME_PREFIX}-tg-$port"; aws elbv2 delete-target-group --target-group-arn "$tg"; }
done

# 3. Instances (nodes and any jump host)
# shellcheck disable=SC2207
IDS=($(aws_q ec2 describe-instances --filters "Name=tag:$TAG_KEY,Values=$NAME_PREFIX" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'Reservations[].Instances[].InstanceId'))
if [[ ${#IDS[@]} -gt 0 ]]; then
  log "Terminating instances: ${IDS[*]}"
  aws ec2 terminate-instances --instance-ids "${IDS[@]}" >/dev/null
  wait_until "Terminating instances" "${#IDS[@]} instances terminated (volumes deleted with them)" 900 10 instances_gone \
    || warn "Not every instance has terminated yet (${WAIT_STATE}); the next steps retry while they finish."
fi

# 4. Access path: EC2 Instance Connect Endpoint, SSM interface endpoints, jump host role
for eice in $(aws_q ec2 describe-instance-connect-endpoints --filters "Name=tag:$TAG_KEY,Values=$NAME_PREFIX" \
    --query "InstanceConnectEndpoints[?State!='delete-complete'].InstanceConnectEndpointId"); do
  log "Deleting EC2 Instance Connect Endpoint $eice"
  aws ec2 delete-instance-connect-endpoint --instance-connect-endpoint-id "$eice" >/dev/null
done
if [[ -n "$VPC_ID" ]]; then
  # shellcheck disable=SC2207
  EPS=($(aws_q ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC_ID" \
      "Name=vpc-endpoint-state,Values=pending,available" --query 'VpcEndpoints[].VpcEndpointId'))
  if [[ ${#EPS[@]} -gt 0 ]]; then
    log "Deleting VPC endpoints: ${EPS[*]}"
    aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "${EPS[@]}" >/dev/null
  fi
fi
if aws iam get-instance-profile --instance-profile-name "$JUMP_ROLE" >/dev/null 2>&1; then
  log "Deleting instance profile and IAM role $JUMP_ROLE"
  aws iam remove-role-from-instance-profile --instance-profile-name "$JUMP_ROLE" --role-name "$JUMP_ROLE" 2>/dev/null || true
  aws iam delete-instance-profile --instance-profile-name "$JUMP_ROLE"
fi
if aws iam get-role --role-name "$JUMP_ROLE" >/dev/null 2>&1; then
  for p in $(aws_q iam list-attached-role-policies --role-name "$JUMP_ROLE" --query 'AttachedPolicies[].PolicyArn'); do
    aws iam detach-role-policy --role-name "$JUMP_ROLE" --policy-arn "$p"
  done
  aws iam delete-role --role-name "$JUMP_ROLE"
fi

[[ -n "$VPC_ID" ]] || {
  rm -f "$OUTPUT_FILE"
  [[ ! -f "$SETTINGS_FILE" ]] || warn "Kept $SETTINGS_FILE: no VPC was found in $REGION. Delete it if this deployment is gone."
  log "No VPC found. Teardown complete."; exit 0
}

# 5. Route tables, subnet (endpoint interfaces can hold it for a few minutes)
for rtb in $(aws_q ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'RouteTables[?!(Associations[?Main])].RouteTableId'); do
  for assoc in $(aws_q ec2 describe-route-tables --route-table-ids "$rtb" --query 'RouteTables[0].Associations[].RouteTableAssociationId'); do
    aws ec2 disassociate-route-table --association-id "$assoc" >/dev/null 2>&1 || true
  done
  log "Deleting route table $rtb"
  aws ec2 delete-route-table --route-table-id "$rtb"
done
for sn in $(aws_q ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" --query 'Subnets[].SubnetId'); do
  retry 40 "Deleting subnet $sn" "Subnet $sn deleted" aws ec2 delete-subnet --subnet-id "$sn"
done

# 6. Security groups (they reference each other, so empty them first), then the VPC
SGS=$(aws_q ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" --query "SecurityGroups[?GroupName!='default'].GroupId")
for sg in $SGS; do
  for dir in ingress egress; do
    key=IpPermissions; [[ $dir == egress ]] && key=IpPermissionsEgress
    perms=$(aws ec2 describe-security-groups --group-ids "$sg" --output json --query "SecurityGroups[0].$key")
    [[ "$perms" == "[]" ]] || aws ec2 "revoke-security-group-$dir" --group-id "$sg" --ip-permissions "$perms" >/dev/null 2>&1 || true
  done
done
for sg in $SGS; do
  retry 12 "Deleting security group $sg" "Security group $sg deleted" aws ec2 delete-security-group --group-id "$sg"
done
retry 8 "Deleting VPC $VPC_ID" "VPC $VPC_ID deleted" aws ec2 delete-vpc --vpc-id "$VPC_ID"

rm -f "$OUTPUT_FILE"
if [[ -f "$SETTINGS_FILE" ]]; then
  # Only when AWS says the VPC is gone: an error answering is not proof.
  if ! out=$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].State' --output text 2>&1) \
      && [[ "$out" == *InvalidVpcID.NotFound* ]]; then rm -f "$SETTINGS_FILE"; ok "Removed $SETTINGS_FILE"
  else warn "Kept $SETTINGS_FILE: VPC $VPC_ID is still there. Run ./teardown.sh -c $SETTINGS_FILE again."; fi
fi
log "Teardown complete."
