# Public access, off unless public_access = true, as ../deploy.sh --public: an internet gateway, a
# public subnet with its own route table, and an internet-facing NLB with VerteX on 443 and the
# registry on 30003 (every node), and node 1's Local UI on 5080, open only to
# public_access_cidrs. The nodes keep no public
# IP, and the private subnet's route table keeps no default route. public_access = false
# removes all of it (airgapped).

locals {
  public_count = var.public_access ? 1 : 0
  # VerteX and the registry on every node; Local UI on node 1 only: each node has its own Local UI
  # and sign-in, and a browser shares cookies across ports on one host name. Only ports the nodes
  # accept from the NLB group, which the public NLB joins.
  public_ports = var.public_access ? { for p in [443, 30003, 5080] : tostring(p) => p if contains(var.app_ports, p) } : {}
  public_targets = merge([
    for port in keys(local.public_ports) : {
      for i in(port == "5080" ? [0] : range(var.app_count)) : "${port}-node-${i + 1}" => { port = port, node = i }
    }
  ]...)
  public_rules = {
    for pair in setproduct(var.public_access_cidrs, values(local.public_ports)) :
    "${pair[0]}-${pair[1]}" => { cidr = pair[0], port = pair[1] }
  }

  vpc_prefix    = tonumber(split("/", var.vpc_cidr)[1])
  public_prefix = tonumber(split("/", var.public_cidr)[1])
  public_in_vpc = (local.public_prefix >= local.vpc_prefix
  && cidrsubnet("${cidrhost(var.public_cidr, 0)}/${local.vpc_prefix}", 0, 0) == cidrsubnet(var.vpc_cidr, 0, 0))
  # Two ranges overlap when they match at the shorter prefix.
  shorter_prefix = min(local.public_prefix, local.private_prefix)
  public_overlaps_private = (cidrsubnet("${cidrhost(var.public_cidr, 0)}/${local.shorter_prefix}", 0, 0)
  == cidrsubnet("${cidrhost(var.private_cidr, 0)}/${local.shorter_prefix}", 0, 0))
}

resource "aws_internet_gateway" "public" {
  count  = local.public_count
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name_prefix}-igw" }
}

resource "aws_subnet" "public" {
  count  = local.public_count
  vpc_id = aws_vpc.main.id
  # In the nodes' zone: an NLB sends traffic only to targets in its own zones.
  cidr_block              = var.public_cidr
  availability_zone       = local.az
  map_public_ip_on_launch = false
  tags                    = { Name = "${var.name_prefix}-public" }

  lifecycle {
    precondition {
      condition     = length(var.public_access_cidrs) > 0
      error_message = "public_access = true needs the addresses to allow in public_access_cidrs, for example [\"203.0.113.10/32\"]."
    }
    precondition {
      condition     = local.public_in_vpc && !local.public_overlaps_private
      error_message = "public_cidr ${var.public_cidr} must be inside vpc_cidr ${var.vpc_cidr} and apart from private_cidr ${var.private_cidr}."
    }
  }
}

# The only route table with a default route, and only the public subnet uses it.
resource "aws_route_table" "public" {
  count  = local.public_count
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.name_prefix}-public-rtb" }
}

resource "aws_route" "public_default" {
  count                  = local.public_count
  route_table_id         = aws_route_table.public[0].id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.public[0].id
}

resource "aws_route_table_association" "public" {
  count          = local.public_count
  subnet_id      = aws_subnet.public[0].id
  route_table_id = aws_route_table.public[0].id
}

# Only the allowed addresses, only on the public ports. No outbound rules: traffic on to the nodes
# goes out under the NLB group's.
resource "aws_security_group" "public" {
  count       = local.public_count
  name        = "${var.name_prefix}-public-sg"
  description = "Public NLB: VerteX, the registry and Local UI from the allowed addresses"
  vpc_id      = aws_vpc.main.id
  tags        = { Name = "${var.name_prefix}-public-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "public" {
  for_each          = local.public_rules
  security_group_id = aws_security_group.public[0].id
  cidr_ipv4         = each.value.cidr
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
  description       = "public access"
}

resource "aws_lb" "public" {
  count              = local.public_count
  name               = "${var.name_prefix}-public-nlb"
  internal           = false
  load_balancer_type = "network"
  # The NLB group too: the nodes accept the app ports from it, so their rules don't change.
  security_groups = [aws_security_group.nlb.id, aws_security_group.public[0].id]
  subnets         = [aws_subnet.public[0].id]
  tags            = { Name = "${var.name_prefix}-public-nlb" }

  # An internet-facing NLB needs the gateway and the route in place.
  depends_on = [aws_route.public_default, aws_route_table_association.public]
}

resource "aws_lb_target_group" "public" {
  for_each = local.public_ports
  # <prefix>-pub-<port>: AWS allows 32 characters.
  name        = "${var.name_prefix}-pub-${each.key}"
  port        = each.value
  protocol    = "TCP"
  vpc_id      = aws_vpc.main.id
  target_type = "instance"
  # Off, as on the internal NLB: the nodes see the NLB's address, which their rules allow.
  preserve_client_ip = "false"
  tags               = { Name = "${var.name_prefix}-pub-${each.key}" }

  health_check {
    protocol = "TCP"
  }
}

resource "aws_lb_target_group_attachment" "public" {
  for_each         = local.public_targets
  target_group_arn = aws_lb_target_group.public[each.value.port].arn
  target_id        = aws_instance.node[each.value.node].id
  port             = local.public_ports[each.value.port]
}

resource "aws_lb_listener" "public" {
  for_each          = local.public_ports
  load_balancer_arn = aws_lb.public[0].arn
  port              = each.value
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.public[each.key].arn
  }
}

# The NLB's public IP: VerteX is reached by IP address, because it reads a host name's first label
# as a tenant name, and tenant sign-in through the NLB's DNS name fails.
data "aws_network_interface" "public_nlb" {
  count = local.public_count
  filter {
    name   = "description"
    values = ["ELB ${aws_lb.public[0].arn_suffix}"]
  }
}

check "public_access_open_to_all" {
  assert {
    condition     = !(var.public_access && contains(var.public_access_cidrs, "0.0.0.0/0"))
    error_message = "public_access_cidrs has 0.0.0.0/0: anyone on the internet reaches the VerteX, registry and Local UI sign-in pages."
  }
}
