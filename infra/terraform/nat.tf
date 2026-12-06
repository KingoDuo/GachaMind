# NAT 인스턴스: 사설 서브넷의 core 가 밖으로 "나가기만" 하는 길(ECR, Docker Hub 이미지, ECS, SSM, CloudWatch API).
#
# 관리형 NAT Gateway 대신 인스턴스를 쓰는 이유(요구사항 D1: 평소 꺼 둠):
#   NAT Gateway 는 켜 두는 시간만큼 과금되고(서울 시간당 ~$0.059, 한 달 ~$43 × AZ 수) 정지가 없다.
#   t4g.nano 는 시간당 $0.0052 이고 env.sh down 때 정지하면 EBS 값만 남는다.
#   대신 이 인스턴스의 가용성, 패치는 우리 몫이다(Gateway 는 AWS 가 AZ 안에서 이중화한다).
# AZ 마다 하나씩 둔다 — 하나를 공유하면 그 AZ 가 죽을 때 다른 AZ 의 core 도 밖으로 못 나가 복구가 막힌다.
#
# 원리: 사설 서브넷 라우팅 테이블의 기본 경로가 이 인스턴스의 ENI 를 가리킨다(network.tf).
# 인스턴스는 IP 포워딩을 켜고, VPC 에서 온 패킷의 출발지를 자기 주소로 바꿔(MASQUERADE) 인터넷으로 내보낸다.
# 자기 주소가 아닌 패킷을 받아야 하므로 source_dest_check 를 끈다.

data "aws_ssm_parameter" "al2023_arm64" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

resource "aws_security_group" "nat" {
  name        = "gachamind-nat"
  description = "gachamind NAT instance: forward traffic from the VPC"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "anything from inside the VPC (to be forwarded)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "gachamind-nat" }
}

# SSM 접속만 되는 롤(문제 생기면 aws ssm start-session 으로 들어가 iptables 를 본다).
resource "aws_iam_role" "nat" {
  name               = "gachamind-nat"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "nat_ssm" {
  role       = aws_iam_role.nat.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "nat" {
  name = "gachamind-nat"
  role = aws_iam_role.nat.name
}

resource "aws_instance" "nat" {
  count                  = 2
  ami                    = data.aws_ssm_parameter.al2023_arm64.value
  instance_type          = "t4g.nano"
  subnet_id              = aws_subnet.public[count.index].id
  vpc_security_group_ids = [aws_security_group.nat.id]
  iam_instance_profile   = aws_iam_instance_profile.nat.name
  source_dest_check      = false

  # 부팅마다 다시 적용되도록 systemd 서비스로 둔다(정지 → 시작해도 NAT 가 살아난다).
  user_data                   = <<-EOT
    #!/bin/bash
    set -eux
    # t4g.nano(메모리 0.5GB)에선 dnf 가 메모리 부족으로 죽는다(OOM Killed). 설치 동안만 스왑 512MB 를 붙인다.
    dd if=/dev/zero of=/swapfile bs=1M count=512
    chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
    for i in 1 2 3; do dnf install -y --setopt=install_weak_deps=False iptables-nft && break; sleep 5; done
    swapoff /swapfile && rm -f /swapfile
    cat > /usr/local/sbin/gachamind-nat.sh <<'SH'
    #!/bin/bash
    set -eu
    sysctl -w net.ipv4.ip_forward=1
    IF=$(ip route show default | awk '{print $5; exit}')
    iptables -t nat -C POSTROUTING -o "$IF" -s ${aws_vpc.main.cidr_block} -j MASQUERADE 2>/dev/null \
      || iptables -t nat -A POSTROUTING -o "$IF" -s ${aws_vpc.main.cidr_block} -j MASQUERADE
    iptables -P FORWARD ACCEPT
    SH
    chmod +x /usr/local/sbin/gachamind-nat.sh
    cat > /etc/systemd/system/gachamind-nat.service <<'UNIT'
    [Unit]
    Description=gachamind NAT (ip_forward + MASQUERADE)
    After=network-online.target
    Wants=network-online.target
    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/gachamind-nat.sh
    RemainAfterExit=yes
    [Install]
    WantedBy=multi-user.target
    UNIT
    systemctl daemon-reload
    systemctl enable --now gachamind-nat.service
  EOT
  user_data_replace_on_change = true

  metadata_options {
    http_tokens = "required" # IMDSv2
  }

  tags = { Name = "gachamind-nat-${count.index}" }

  lifecycle {
    ignore_changes = [ami]
  }
}
