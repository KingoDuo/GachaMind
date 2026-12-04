# ALB 하나가 모든 외부 트래픽의 입구다.
#   :80  → 443 으로 리다이렉트
#   :443 (ACM 인증서)
#        기본           → web 타깃그룹
#        /gs/*          → gs-gateway 타깃그룹   ← 브라우저는 wss://도메인/gs/{shard} 로 붙고, 게이트웨이가 그 샤드로 이어 준다
# ALB 는 "어느 서비스로"만 정한다. 무상태 서비스(web, gs-gateway)는 타깃 사이를 그냥 나누면 되지만,
# game-session 은 방이 특정 프로세스에 있어 ALB 로는 고를 수 없다 — 그 판단은 Redis 를 보는 gs-gateway 가 한다.
# 타깃그룹의 내용물(어느 인스턴스의 어느 포트)은 Terraform 이 아니라 ECS 가 채운다(ecs.tf 의 load_balancer 블록).
# 태스크가 뜨면 등록되고 내려가면 빠지므로, 여기선 그릇(타깃그룹)과 라우팅 규칙만 정의한다.
#
# 켜고 끄기(var.edge_enabled): ALB 는 트래픽이 없어도 시간당 과금되고 공인 IPv4 2개도 붙는다(꺼 둔 동안 월 ~$24).
# 그래서 ALB·리스너·DNS 레코드는 edge_enabled 일 때만 만든다. env.sh up/down 이 이 값을 바꿔 apply 한다.
# 타깃그룹·보안 그룹은 무료이고 ECS 서비스가 참조하므로 항상 둔다(ALB 가 없는 동안 타깃은 "unused" 로 남는다).

resource "aws_security_group" "alb" {
  name        = "gachamind-alb"
  description = "gachamind ALB"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "gachamind-alb" }
}

resource "aws_lb" "main" {
  count              = var.edge_enabled ? 1 : 0
  name               = "gachamind"
  load_balancer_type = "application"
  subnets            = aws_subnet.public[*].id
  security_groups    = [aws_security_group.alb.id]

  # WebSocket 은 메시지가 없으면 idle 로 본다. game-session 이 30s 마다 ping 하므로 60s 로 충분하지만 여유를 둔다.
  idle_timeout = 120
}

# ── 타깃그룹: web ──
resource "aws_lb_target_group" "web" {
  name        = "gachamind-web"
  vpc_id      = aws_vpc.main.id
  port        = 80 # ECS 가 등록할 때 실제(동적) 포트로 덮어쓴다. 형식상 필요한 값.
  protocol    = "HTTP"
  target_type = "instance"

  # 새 태스크가 헬스체크를 통과해야 트래픽을 받고, 그때서야 옛 태스크가 빠진다(무중단 배포의 근거).
  # 옛 태스크가 빠질 때 진행 중 요청을 기다리는 시간. web 은 짧은 요청뿐이라 길 필요 없다.
  deregistration_delay = 10

  health_check {
    path                = "/api/health"
    matcher             = "200"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

# ── 타깃그룹: gs-gateway ──
resource "aws_lb_target_group" "gs_gateway" {
  name        = "gachamind-gs-gateway"
  vpc_id      = aws_vpc.main.id
  port        = 4100 # 형식상 값. 실제 포트는 ECS 가 등록한다.
  protocol    = "HTTP"
  target_type = "instance"

  # 게이트웨이가 빠질 때 그 위로 지나가던 WebSocket 은 끊긴다(무상태라 재접속하면 같은 샤드로 다시 이어진다).
  deregistration_delay = 10

  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

# ── 리스너 ──
resource "aws_lb_listener" "http" {
  count             = var.edge_enabled ? 1 : 0
  load_balancer_arn = aws_lb.main[0].arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  count             = var.edge_enabled ? 1 : 0
  load_balancer_arn = aws_lb.main[0].arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate_validation.main.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

resource "aws_lb_listener_rule" "gs_gateway" {
  count        = var.edge_enabled ? 1 : 0
  listener_arn = aws_lb_listener.https[0].arn
  priority     = 101

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.gs_gateway.arn
  }

  condition {
    path_pattern {
      values = ["/gs/*"]
    }
  }
}

# count 를 붙이기 전 주소에서 옮긴다(state 의 기존 리소스를 지우고 다시 만들지 않게).
moved {
  from = aws_lb.main
  to   = aws_lb.main[0]
}
moved {
  from = aws_lb_listener.http
  to   = aws_lb_listener.http[0]
}
moved {
  from = aws_lb_listener.https
  to   = aws_lb_listener.https[0]
}
moved {
  from = aws_lb_listener_rule.gs_gateway
  to   = aws_lb_listener_rule.gs_gateway[0]
}
