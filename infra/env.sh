#!/usr/bin/env bash
#
# gachaMind AWS 환경 켜고 끄기(요구사항 D1: 평소 꺼 둠). 켜고 끄는 대상:
#   입구   ALB + 리스너 + Route53 레코드. 꺼 둔 동안에도 시간당 과금되므로 Terraform(edge_enabled)으로 만들고 지운다.
#   NAT    AZ 마다 NAT 인스턴스 1대(aws_instance). 정지/시작.
#   core   ASG 1대(사설 서브넷 두 AZ). redis/rabbitmq/postgres. 끌 때 인스턴스가 "종료"된다 — 켤 때마다
#          postgres 가 S3 백업에서 DB 를 복구하며 뜬다. 그래서 끄기 전에 postgres 를 정상 종료시켜 마지막 WAL 을 S3 로 보낸다.
#   app    ASG(공개 서브넷 두 AZ). 대수는 ECS capacity provider 가 정하고, env.sh 는 min/max 만 정한다.
#          up 은 min 2(AZ 마다 1대), down 은 0.
#
# 사용법: infra/env.sh up [max=4] | down | status
#   up      입구 생성(terraform, 2~3분) → NAT 시작 → core 1대 → app min 2. core 가 뜨고 DB 복구까지 3~6분.
#   down    postgres 정상 종료(WAL 마감, S3 확인) → app, core 인스턴스 종료 → NAT 정지 → 입구 삭제.
#   status  입구, 인스턴스, ECS 서비스, 최근 백업 상태.
#
# 꺼 둔 동안 남는 비용: NAT 인스턴스 EBS 2개(8GB), S3 백업, Route53 존.
#
set -euo pipefail

REGION="${AWS_REGION:-ap-northeast-2}"
CLUSTER="gachamind"
APP_ASG="gachamind-app"
CORE_ASG="gachamind-core"
APP_MAX_DEFAULT=4 # infra/terraform/variables.tf 의 app_instance_max 와 같게
APP_MIN=2         # AZ 마다 1대
DEPLOY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/deploy.sh"
BUCKET="gachamind-pg-backup-$(aws sts get-caller-identity --query Account --output text)"

# 입구만 켜고 끈다. 이미지 태그는 지금 배포된 그대로(deploy.sh apply 는 서비스를 안 적으면 태그를 바꾸지 않는다).
edge() {
  echo "==> 입구(ALB, DNS) edge_enabled=$1"
  EDGE_ENABLED="$1" "$DEPLOY" apply
}

nat_ids() {
  aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Name,Values=gachamind-nat-*" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

asg_count() {
  aws autoscaling describe-auto-scaling-groups --region "$REGION" --auto-scaling-group-names "$1" \
    --query 'length(AutoScalingGroups[0].Instances)' --output text
}

set_asg() { # name min max desired
  aws autoscaling update-auto-scaling-group --region "$REGION" --auto-scaling-group-name "$1" \
    --min-size "$2" --max-size "$3" --desired-capacity "$4"
}

# 지금 postgres 태스크 정의가 쓰는 백업 경로(버킷 아래). s3://<버킷>/<경로>
pg_prefix() {
  aws ecs describe-task-definition --region "$REGION" --task-definition gachamind-postgres \
    --query 'taskDefinition.containerDefinitions[0].environment[?name==`WALG_S3_PREFIX`]|[0].value' --output text | sed "s|^s3://$BUCKET/||"
}

# 가장 최근 WAL 이 S3 에 올라간 시각(UTC)
last_wal() {
  aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "$(pg_prefix)/wal_005/" \
    --query 'sort_by(Contents,&LastModified)[-1].LastModified' --output text 2>/dev/null || echo "None"
}

up() {
  local max="${1:-$APP_MAX_DEFAULT}"
  edge true
  echo "==> NAT 인스턴스 시작"
  # shellcheck disable=SC2046
  aws ec2 start-instances --region "$REGION" --instance-ids $(nat_ids) >/dev/null
  echo "==> core ASG 1대 (빈 디스크면 postgres 가 S3 에서 복구)"
  set_asg "$CORE_ASG" 1 1 1
  echo "==> app ASG min=$APP_MIN max=$max (AZ 마다 최소 1대, 나머지는 ECS 가 정한다)"
  aws autoscaling update-auto-scaling-group --region "$REGION" --auto-scaling-group-name "$APP_ASG" \
    --min-size "$APP_MIN" --max-size "$max"
  echo "진행은 'infra/env.sh status' 로. core 등록 → postgres 복구 → user 기동까지 3~6분."
}

down() {
  # 1) postgres 를 먼저 정상 종료: SIGTERM → 현재 WAL 마감 → S3 업로드 → 종료 (entrypoint.sh)
  #    인스턴스를 그냥 끄면 마지막 ~60초가 S3 에 없을 수 있다.
  local before
  before=$(last_wal)
  echo "==> postgres 정상 종료 (마지막 WAL 을 S3 로) — 직전 WAL: $before"
  aws ecs update-service --region "$REGION" --cluster "$CLUSTER" --service postgres --desired-count 0 >/dev/null
  for _ in $(seq 1 30); do
    n=$(aws ecs describe-services --region "$REGION" --cluster "$CLUSTER" --services postgres --query 'services[0].runningCount' --output text)
    [ "$n" = "0" ] && break
    sleep 5
  done
  echo "    마지막 WAL: $(last_wal)"

  # 2) app ASG 0. managed draining 은 "다른 인스턴스로 옮긴 뒤 끄기"인데 전체 종료엔 옮길 곳이 없어
  #    대체 태스크가 PROVISIONING 에 멈추고 hook 이 최대 1시간을 기다린다. 기다릴 이유가 없으니 바로 CONTINUE 한다.
  echo "==> app ASG 0, core ASG 0"
  set_asg "$APP_ASG" 0 0 0
  set_asg "$CORE_ASG" 0 0 0
  for _ in $(seq 1 60); do
    a=$(asg_count "$APP_ASG"); c=$(asg_count "$CORE_ASG")
    [ "$a" = "0" ] && [ "$c" = "0" ] && break
    for id in $(aws autoscaling describe-auto-scaling-groups --region "$REGION" --auto-scaling-group-names "$APP_ASG" \
        --query 'AutoScalingGroups[0].Instances[?LifecycleState==`Terminating:Wait`].InstanceId' --output text); do
      aws autoscaling complete-lifecycle-action --region "$REGION" --auto-scaling-group-name "$APP_ASG" \
        --lifecycle-hook-name ecs-managed-draining-termination-hook --instance-id "$id" --lifecycle-action-result CONTINUE >/dev/null \
        && echo "    $id 종료 진행"
    done
    echo "    app ${a}대 / core ${c}대 정리 중…"; sleep 10
  done

  echo "==> NAT 인스턴스 정지"
  # shellcheck disable=SC2046
  aws ec2 stop-instances --region "$REGION" --instance-ids $(nat_ids) >/dev/null
  # 3) 입구 삭제. 이 apply 가 ECS 서비스 desired 를 Terraform 값(postgres 1 등)으로 되돌리지만,
  #    인스턴스가 없으니 태스크는 다음 up 까지 대기한다.
  edge false
}

status() {
  echo "── 입구(ALB)"
  aws elbv2 describe-load-balancers --region "$REGION" --names gachamind \
    --query 'LoadBalancers[0].{dns:DNSName,state:State.Code}' --output table 2>/dev/null || echo "  없음 (edge_enabled=false)"
  echo "── EC2"
  aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Name,Values=gachamind-*" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].{name:Tags[?Key==`Name`]|[0].Value,id:InstanceId,type:InstanceType,az:Placement.AvailabilityZone,state:State.Name}' --output table
  echo "── ASG"
  aws autoscaling describe-auto-scaling-groups --region "$REGION" --auto-scaling-group-names "$CORE_ASG" "$APP_ASG" \
    --query 'AutoScalingGroups[].{name:AutoScalingGroupName,min:MinSize,max:MaxSize,desired:DesiredCapacity,instances:length(Instances)}' --output table
  echo "── ECS 컨테이너 인스턴스"
  local arns
  arns=$(aws ecs list-container-instances --region "$REGION" --cluster "$CLUSTER" --query 'containerInstanceArns' --output text)
  if [ -n "$arns" ] && [ "$arns" != "None" ]; then
    # shellcheck disable=SC2086
    aws ecs describe-container-instances --region "$REGION" --cluster "$CLUSTER" --container-instances $arns \
      --query 'containerInstances[].{ec2:ec2InstanceId,status:status,agent:agentConnected,tasks:runningTasksCount,role:attributes[?name==`role`]|[0].value,az:attributes[?name==`ecs.availability-zone`]|[0].value}' --output table
  fi
  echo "── ECS 서비스 (desired/running)"
  local names
  names=$(aws ecs list-services --region "$REGION" --cluster "$CLUSTER" --query 'serviceArns[]' --output text | tr '\t' ' ')
  # shellcheck disable=SC2086
  aws ecs describe-services --region "$REGION" --cluster "$CLUSTER" --services $names \
    --query 'services[].{name:serviceName,desired:desiredCount,running:runningCount,rollout:deployments[0].rolloutState}' --output table
  echo "── Postgres 백업 (s3://$BUCKET/$(pg_prefix))"
  echo "  최근 WAL: $(last_wal)"
  aws s3api list-objects-v2 --region "$REGION" --bucket "$BUCKET" --prefix "$(pg_prefix)/basebackups_005/" --delimiter / \
    --query 'CommonPrefixes[].Prefix' --output text 2>/dev/null | tr '\t' '\n' | tail -3 | sed 's/^/  베이스: /' || true
}

cmd="${1:-status}"; shift || true
case "$cmd" in
  up)     up "$@" ;;
  down)   down ;;
  status) status ;;
  *) echo "usage: $0 up [app max] | down | status" >&2; exit 1 ;;
esac
