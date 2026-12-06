# ECS 컨테이너 인스턴스는 두 부류이고, 둘 다 ASG 다. ECS 최적화 AMI(arm64)를 SSM 공개 파라미터에서 가져온다.
#   core  "항상 1대"짜리 ASG. 사설 서브넷 두 곳(AZ 두 곳)에 걸쳐 있다. 상태 있는 것(redis/rabbitmq/postgres)만 뜬다.
#         인스턴스나 AZ 가 죽으면 ASG 가 다른 AZ 에 새로 띄우고, postgres 는 빈 디스크를 S3 백업으로 채운다(backup.tf).
#         즉 core 는 "고정된 그 서버"가 아니라 "언제든 다시 만들 수 있는 1대"다. 데이터의 원본은 S3 다.
#   app   ASG(env.sh up 때 min 2 ~ max N). 공개 서브넷 두 곳에 걸쳐 AZ 마다 최소 1대. 무상태 앱과 game-session 샤드.
#         대수는 ECS capacity provider 가 정한다(ecs.tf).
# 어느 태스크가 어디에 뜨는지는 ecs.tf 의 placement_constraints 가 role 속성(core/app)으로 정한다.
#
# 켜고 끄기: env.sh 가 두 ASG 의 min/max 를 바꾼다(Terraform 은 그 값을 무시한다). 끄면 인스턴스가 "종료"되므로
# 디스크는 남지 않는다 — 켤 때마다 core 는 S3 에서 DB 를 복구하며 뜬다(= 매번 재해 복구를 연습한다).

data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2023/arm64/recommended/image_id"
}

# ── core: launch template + ASG(1대) ──
resource "aws_launch_template" "core" {
  name          = "gachamind-core"
  image_id      = data.aws_ssm_parameter.ecs_ami.value
  instance_type = var.instance_type

  iam_instance_profile {
    name = aws_iam_instance_profile.ecs_instance.name
  }

  # 사설 서브넷이라 공인 IP 없음. 들어오는 건 app 인스턴스의 Service Connect 프록시뿐(network.tf).
  vpc_security_group_ids = [aws_security_group.core.id]

  user_data = base64encode(<<-EOT
    #!/bin/bash
    echo "ECS_CLUSTER=${aws_ecs_cluster.main.name}" >> /etc/ecs/ecs.config
    echo 'ECS_INSTANCE_ATTRIBUTES={"role":"core"}' >> /etc/ecs/ecs.config
    # postgres 데이터 디렉토리(호스트 볼륨). 비어 있으면 postgres 가 S3 에서 복구한다.
    mkdir -p /data/postgres
  EOT
  )

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 30
      volume_type = "gp3"
    }
  }

  metadata_options {
    http_tokens = "required" # IMDSv2
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "gachamind-core" }
  }

  lifecycle {
    ignore_changes = [image_id] # AMI 갱신마다 버전이 늘지 않게. 갱신하려면 인스턴스를 새로 띄우면 된다.
  }
}

# min = max = desired = 1. 늘리려는 게 아니라 "죽으면 다시 띄운다"(자가 복구)와 "다른 AZ 로 옮겨 띄운다"만 쓴다.
# capacity provider 에 묶지 않는다 — core 서비스는 launch_type EC2 로 이 인스턴스에만 뜬다(role=core).
resource "aws_autoscaling_group" "core" {
  name                = "gachamind-core"
  min_size            = 1
  max_size            = 1
  desired_capacity    = 1
  vpc_zone_identifier = aws_subnet.private[*].id
  health_check_type   = "EC2"

  launch_template {
    id      = aws_launch_template.core.id
    version = "$Latest"
  }

  tag {
    key                 = "Name"
    value               = "gachamind-core"
    propagate_at_launch = true
  }

  lifecycle {
    # env.sh 가 up=1 / down=0 으로 움직인다.
    ignore_changes = [min_size, max_size, desired_capacity]
  }

  # 사설 서브넷에서 ECS 에이전트가 등록하려면 NAT 경로가 먼저 있어야 한다.
  depends_on = [aws_route_table_association.private, aws_instance.nat]
}

# ── app 인스턴스: launch template + ASG ──
# core 와 같은 AMI/롤을 쓰고, user_data 로 role=app 속성을 달아 ECS 가 무상태 태스크만 여기 두게 한다.
resource "aws_launch_template" "app" {
  name          = "gachamind-app"
  image_id      = data.aws_ssm_parameter.ecs_ami.value
  instance_type = var.app_instance_type

  iam_instance_profile {
    name = aws_iam_instance_profile.ecs_instance.name
  }

  vpc_security_group_ids = [aws_security_group.ecs_host.id]

  user_data = base64encode(<<-EOT
    #!/bin/bash
    echo "ECS_CLUSTER=${aws_ecs_cluster.main.name}" >> /etc/ecs/ecs.config
    echo 'ECS_INSTANCE_ATTRIBUTES={"role":"app"}' >> /etc/ecs/ecs.config
    # 컨테이너에 자기 태스크 id, 인스턴스 사설 IP, 호스트 포트가 적힌 메타데이터 파일을 넣어 준다.
    # game-session 이 이걸 읽어 "나는 어느 샤드이고 어디로 오면 되는지"를 Redis 에 등록한다.
    echo "ECS_ENABLE_CONTAINER_METADATA=true" >> /etc/ecs/ecs.config
    # 웜 풀에서 미리 데워질 때는 클러스터에 등록하지 않는다(정지 상태로 대기하다가 꺼내질 때 등록).
    echo "ECS_WARM_POOLS_CHECK=true" >> /etc/ecs/ecs.config
  EOT
  )

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 30
      volume_type = "gp3"
    }
  }

  metadata_options {
    http_tokens = "required" # IMDSv2
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "gachamind-app" }
  }

  lifecycle {
    ignore_changes = [image_id] # core 와 같은 이유. 갱신하려면 새 인스턴스를 띄우면 된다(소모품).
  }
}

# 대수는 사람이 아니라 ECS capacity provider(ecs.tf)가 정한다:
#   태스크를 놓을 자리가 모자라면 desired 를 올리고, 인스턴스가 남으면 내린다(단, min 아래로는 안 내려간다).
#   줄일 때는 managed draining 이 그 인스턴스의 태스크를 정상 종료(SIGTERM → 방 정리 콜백)시킨 뒤 끈다.
#   단, 그 인스턴스에 있던 game-session 샤드의 방은 끊긴다(샤드 상태는 메모리라 옮길 수 없다).
# 서브넷 두 곳(AZ 두 곳)에 걸쳐 있어 ASG 가 인스턴스를 AZ 에 번갈아 놓는다. env.sh up 이 min 을 2 로 올려
# AZ 마다 최소 1대가 항상 있게 한다 — 그래야 한 AZ 가 죽어도 다른 AZ 의 web/user/gs-gateway 가 이미 떠 있다(A2).
# min 은 Terraform 에선 0 — env.sh down 이 전부 끌 수 있어야 한다.
resource "aws_autoscaling_group" "app" {
  name                = "gachamind-app"
  min_size            = 0
  max_size            = var.app_instance_max
  desired_capacity    = 0
  vpc_zone_identifier = aws_subnet.public[*].id

  launch_template {
    id      = aws_launch_template.app.id
    version = "$Latest"
  }

  # 웜 풀: 부팅, 에이전트 준비까지 마친 인스턴스를 "정지" 상태로 대기시킨다(요구사항 E2).
  # 피크에 인스턴스가 필요해지면 새로 부팅(2~3분)하는 대신 이걸 켠다(수십 초). 정지 중엔 EBS 값만 든다.
  # 크기는 기본값(ASG max - desired)이라 env.sh down(max 0) 때는 웜 풀도 0 이 된다.
  warm_pool {
    pool_state = "Stopped"
    min_size   = 0
    instance_reuse_policy {
      reuse_on_scale_in = false
    }
  }

  tag {
    key                 = "Name"
    value               = "gachamind-app"
    propagate_at_launch = true
  }

  # capacity provider 가 관리하는 ASG 라는 표시. ECS 가 이 태그로 자기 소유 인스턴스를 가린다.
  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  lifecycle {
    # desired 는 ECS 가, min/max 는 env.sh(down=0 / up=원래값)가 움직인다. apply 가 되돌리면 안 된다.
    ignore_changes = [desired_capacity, min_size, max_size]
  }
}

# EC2 가 "생성"된 뒤 ECS 에이전트가 클러스터에 "등록"되기까지 30~60초가 걸린다(사설 서브넷은 NAT 를 거쳐 조금 더).
# 그 사이에 core 서비스를 만들면 배치 실패가 쌓여 circuit breaker 가 배포를 실패로 굳혀버린다.
# 그래서 서비스는 core 인스턴스가 등록된 뒤에 만든다. core ASG 가 새로 생길 때만 기다린다.
resource "terraform_data" "wait_for_container_instance" {
  triggers_replace = [aws_autoscaling_group.core.id]

  provisioner "local-exec" {
    command = <<-EOT
      for i in $(seq 1 40); do
        n=$(aws ecs list-container-instances --cluster ${aws_ecs_cluster.main.name} --region ${var.region} \
              --filter "attribute:role == core" --query 'length(containerInstanceArns)' --output text)
        [ "$n" != "0" ] && exit 0
        sleep 10
      done
      echo "core container instance did not register in time" >&2; exit 1
    EOT
  }
}
