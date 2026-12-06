# VPC 하나, AZ 두 곳. AZ 마다 공개 서브넷 하나 + 사설 서브넷 하나.
#   공개(public-0/1)   ALB 노드, app 인스턴스(무상태 앱·game-session 샤드), NAT 인스턴스.
#                      app 은 공인 IP 가 있지만 SG 가 ALB·같은 SG 에서 오는 것만 받는다.
#   사설(private-0/1)  core 인스턴스(redis/rabbitmq/postgres). 공인 IP 가 없고 인터넷에서 들어오는 경로가 아예 없다.
#                      나가는 길(이미지 pull, ECS·SSM·로그 API)은 같은 AZ 의 NAT 인스턴스로, S3(백업)는 게이트웨이 엔드포인트로.
# 이렇게 두 AZ 가 대칭이라 한 AZ 가 통째로 죽어도 다른 AZ 에서 app 은 계속 돌고, core 는 ASG 가 다시 띄운다(ec2.tf).

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "gachamind" }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "gachamind" }
}

# AZ 두 개에 공개 서브넷 하나씩(10.0.0.0/24, 10.0.1.0/24).
resource "aws_subnet" "public" {
  count                   = 2
  vpc_id                  = aws_vpc.main.id
  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = true
  tags                    = { Name = "gachamind-public-${count.index}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = { Name = "gachamind-public" }
}

resource "aws_route_table_association" "public" {
  count          = length(aws_subnet.public)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# ── 사설 서브넷 (core) ──
# 10.0.10.0/24, 10.0.11.0/24. 라우팅 테이블을 AZ 마다 따로 둔다 — 기본 경로가 "같은 AZ 의 NAT" 여야
# 한 AZ 가 죽었을 때 다른 AZ 의 core 가 살아 있는 NAT 로 나갈 수 있다(NAT 하나를 공유하면 그게 단일 장애점).
resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, 10 + count.index)
  availability_zone = data.aws_availability_zones.available.names[count.index]
  tags              = { Name = "gachamind-private-${count.index}" }
}

resource "aws_route_table" "private" {
  count  = 2
  vpc_id = aws_vpc.main.id
  route {
    cidr_block           = "0.0.0.0/0"
    network_interface_id = aws_instance.nat[count.index].primary_network_interface_id
  }
  tags = { Name = "gachamind-private-${count.index}" }
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# S3 게이트웨이 엔드포인트: 라우팅 테이블에 "S3 는 여기로" 경로를 넣어 준다. 무료이고 NAT 를 안 거친다.
# Postgres WAL/베이스 백업(backup.tf)과 ECR 이미지 레이어(실제 저장소가 S3)가 이 길로 간다.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = concat(aws_route_table.private[*].id, [aws_route_table.public.id])
  tags              = { Name = "gachamind-s3" }
}

# app 인스턴스 SG. (리소스 이름 ecs_host 와 AWS 이름 gachamind-ecs-host 는 인스턴스가 한 대이던 시절의 것이다.
#  이름을 바꾸면 SG 가 교체되며 인스턴스·launch template 을 줄줄이 흔들어서 그대로 둔다.)
# EC2 는 인터넷에서 직접 못 들어온다.
# 태스크는 bridge 네트워크의 동적 호스트 포트(32768~65535)로 열리므로 그 범위를
#   - ALB 에서(web/game-session 타깃)
#   - 같은 SG 의 인스턴스에서(Service Connect 프록시끼리 — 인스턴스가 여러 대일 때)
# 만 받는다. SSH 도 열지 않는다 — 접속은 SSM Session Manager 로 한다.
resource "aws_security_group" "ecs_host" {
  name        = "gachamind-ecs-host"
  description = "gachamind ECS container instance"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "ECS dynamic host ports from ALB"
    from_port       = 32768
    to_port         = 65535
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  ingress {
    description = "ECS dynamic host ports between container instances (Service Connect)"
    from_port   = 32768
    to_port     = 65535
    protocol    = "tcp"
    self        = true
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "gachamind-ecs-host" }
}

# core 인스턴스 SG. app 인스턴스(Service Connect 프록시)에서 오는 동적 포트만 받는다.
# ALB 도, 인터넷도 여기 닿지 않는다 — core 의 redis/postgres/rabbitmq 는 app 의 서비스만 부른다.
resource "aws_security_group" "core" {
  name        = "gachamind-core"
  description = "gachamind core instance (redis/rabbitmq/postgres)"
  vpc_id      = aws_vpc.main.id

  ingress {
    description     = "ECS dynamic host ports from app instances (Service Connect)"
    from_port       = 32768
    to_port         = 65535
    protocol        = "tcp"
    security_groups = [aws_security_group.ecs_host.id]
  }

  ingress {
    description = "ECS dynamic host ports between core instances (during replacement)"
    from_port   = 32768
    to_port     = 65535
    protocol    = "tcp"
    self        = true
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "gachamind-core" }
}
