# VPC 1개, public subnet 1개. NAT Gateway는 쓰지 않는다(시간당 과금).
# 공인 IP는 패키지·이미지 다운로드용이고, 외부 인바운드는 보안 그룹에서 전부 막는다. 접속은 SSM Session Manager.

resource "aws_vpc" "lab" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = local.name }
}

resource "aws_subnet" "lab" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = var.subnet_cidr
  availability_zone       = var.availability_zone
  map_public_ip_on_launch = true
  tags                    = { Name = "${local.name}-public" }
}

resource "aws_route_table" "lab" {
  vpc_id = aws_vpc.lab.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
  tags = { Name = local.name }
}

resource "aws_route_table_association" "lab" {
  subnet_id      = aws_subnet.lab.id
  route_table_id = aws_route_table.lab.id
}

# 결과 업로드는 S3 gateway endpoint로 (무료, 인터넷을 거치지 않음)
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.lab.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.lab.id]
  tags              = { Name = "${local.name}-s3" }
}

# 호스트끼리는 모두 허용, 외부 인바운드는 없음
resource "aws_security_group" "lab" {
  name        = "${local.name}-hosts"
  description = "todongsan bench lab: intra-group only, no public ingress"
  vpc_id      = aws_vpc.lab.id
  tags        = { Name = "${local.name}-hosts" }
}

resource "aws_vpc_security_group_ingress_rule" "intra" {
  security_group_id            = aws_security_group.lab.id
  referenced_security_group_id = aws_security_group.lab.id
  ip_protocol                  = "-1"
  description                  = "all traffic between lab hosts"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.lab.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "packages, images, SSM, ECR"
}

resource "aws_placement_group" "lab" {
  count    = var.use_placement_group ? 1 : 0
  name     = "${local.name}-cluster"
  strategy = "cluster"
}
