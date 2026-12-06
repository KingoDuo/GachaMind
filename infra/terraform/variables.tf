variable "region" {
  type    = string
  default = "ap-northeast-2"
}

variable "domain" {
  description = "Route53에 이미 등록된 호스트존 이름"
  type        = string
  default     = "gachamind.com"
}

variable "edge_enabled" {
  description = <<-EOT
    입구(ALB + 리스너 + Route53 레코드)를 둘지. ALB 는 꺼 둔 동안에도 시간당 과금되므로 환경을 켤 때만 만든다.
    infra/env.sh up 은 true, down 은 false 로 apply 한다. 배포(deploy.sh / GitHub Actions)는 "지금 ALB 가 있는지"를
    읽어 그대로 넘긴다 — 배포가 꺼 둔 ALB 를 되살리거나 켜 둔 ALB 를 지우지 않게.
  EOT
  type        = bool
  default     = false
}

variable "instance_type" {
  description = "core 인스턴스(redis/postgres/rabbitmq, ASG 1대). 이미지가 arm64 라 Graviton(t4g) 계열이어야 한다."
  type        = string
  default     = "t4g.small"
}

variable "app_instance_type" {
  description = "app 인스턴스(무상태 앱 + game-session 샤드). ASG 로 늘린다. arm64 → t4g 계열."
  type        = string
  default     = "t4g.medium"
}

variable "app_instance_max" {
  description = <<-EOT
    app ASG 최대 인스턴스 수. 대수는 ECS capacity provider 가 태스크 배치 필요에 따라 0~max 사이에서 자동 조정한다.
    infra/env.sh 가 down 때 max 를 0 으로, up 때 이 값으로 되돌린다(Terraform 은 max/desired 변경을 무시한다).
  EOT
  type        = number
  default     = 4
}

variable "image_tags" {
  description = <<-EOT
    서비스별 ECR 이미지 태그(보통 git sha). 서비스마다 따로 두는 이유:
    태그가 하나면 web 만 고쳐도 6개 태스크 정의가 전부 바뀌어 전부 재시작된다.
    배포 스크립트/워크플로우가 "바뀐 서비스 = 새 sha, 나머지 = 지금 돌고 있는 태그" 로 채워 넘긴다.
  EOT
  type        = map(string)
  validation {
    condition     = alltrue([for s in local.app_services : contains(keys(var.image_tags), s)])
    error_message = "image_tags 에는 web, matchmaking, game-session, gs-gateway, user, results-worker, postgres 키가 모두 있어야 한다."
  }
}

variable "game_session_scaling" {
  description = <<-EOT
    game-session 태스크 오토스케일링 범위와 목표. 태스크당 vCPU 1개(task cpu 1024)를 기준으로
    평균 CPU 사용률이 target 을 넘으면 태스크(샤드)를 늘리고, 밑돌면 줄인다(방이 있는 태스크는 보호되어 안 죽는다).
    max 는 app 인스턴스 최대 대수 × 2(vCPU) 에 맞춘다.
  EOT
  type        = object({ min = number, max = number, target_cpu = number })
  default     = { min = 1, max = 8, target_cpu = 60 }
}

variable "pg_backup_generation" {
  description = <<-EOT
    Postgres 백업 계보의 이름(S3 경로 pg/<세대>). 한 경로에는 한 DB 의 베이스 백업·WAL 만 있어야 한다.
    의도적으로 새 DB 로 시작할 때(또는 경로가 오염됐을 때) 세대를 올린다. 옛 세대는 지우지 않으면 그대로 남는다.
      g1(=pg/ 바로 아래): 2026-12-06 AZ 장애 시연 중 빈 DB 가 섞여 폐기
  EOT
  type        = string
  default     = "g2"
}

variable "game_session_peak" {
  description = <<-EOT
    피크 시간대(기본: 평일 18~24시 KST)에 game-session 최소 태스크(샤드) 수를 미리 올려 둔다.
    start_cron/end_cron 은 Application Auto Scaling cron 식이고 시간대는 Asia/Seoul 로 해석한다.
    24시 = 다음 날 0시라 end 는 화~토 0시다.
  EOT
  type        = object({ min = number, start_cron = string, end_cron = string })
  default     = { min = 3, start_cron = "cron(0 18 ? * MON-FRI *)", end_cron = "cron(0 0 ? * TUE-SAT *)" }
}

variable "game_session_count" {
  description = <<-EOT
    game-session 태스크(샤드) 초기 개수. 샤드는 미리 이름을 정한 목록이 아니라 태스크 하나하나이고,
    태스크가 스스로 Redis 에 이름(태스크 id)과 주소를 등록한다. 이 값은 서비스를 만들 때의 desired_count 일 뿐이고
    이후엔 오토스케일링이 소유한다(Terraform 은 desired_count 변경을 무시한다).
  EOT
  type        = number
  default     = 2
}
