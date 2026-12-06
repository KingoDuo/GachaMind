#!/usr/bin/env bash
#
# gachaMind AWS 수동 배포. 평소엔 GitHub Actions(.github/workflows/deploy.yml)가 같은 일을 하고,
# 이 스크립트는 로컬에서 급히 올리거나 Actions 가 막혔을 때 쓴다.
#
#   1) 대상 서비스 이미지를 빌드해 ECR 에 push (태그 = git sha, 커밋 안 된 변경이 있으면 -dirty)
#   2) terraform apply -var image_tags={...}
#      대상 서비스 = 새 태그, 나머지 = 지금 ECS 에 배포된 태그 그대로 → 대상 서비스만 재시작된다.
#
# 사용법: infra/deploy.sh [build|push|plan|apply|all] [service ...]
#   서비스를 안 적으면 7개 전부(앱 6개 + postgres). 예) infra/deploy.sh all web game-session
#   plan 은 apply 와 같은 변수로 terraform plan 만 한다(아무것도 바꾸지 않는다).
#
# 입구(ALB) 유무: EDGE_ENABLED=true|false 로 정할 수 있고, 안 주면 "지금 ALB 가 있는지"를 그대로 따른다.
#   배포가 꺼 둔 ALB 를 되살리거나 켜 둔 ALB 를 지우지 않게 하려는 것. env.sh up/down 이 명시적으로 넘긴다.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$ROOT/infra/terraform"
REGION="${AWS_REGION:-ap-northeast-2}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
TAG="${IMAGE_TAG:-$(git -C "$ROOT" rev-parse --short HEAD)$(git -C "$ROOT" diff --quiet HEAD -- . ':!infra' 2>/dev/null || echo -dirty)}"
ALL_SERVICES=(web matchmaking game-session gs-gateway user results-worker postgres)

cmd="${1:-all}"; shift || true
SERVICES=("$@")
# build/push/all 은 서비스를 안 적으면 전부. apply 만 단독으로 부를 땐 "새로 push 한 것"이 없으니
# 서비스를 명시하지 않는 한 지금 배포된 태그를 그대로 다시 적용한다(인프라 변경만 반영).
if [ ${#SERVICES[@]} -eq 0 ] && [ "$cmd" != "apply" ] && [ "$cmd" != "plan" ]; then SERVICES=("${ALL_SERVICES[@]}"); fi

build() {
  for svc in "${SERVICES[@]}"; do
    echo "==> build $svc:$TAG"
    if [ "$svc" = "postgres" ]; then
      # postgres 는 앱이 아니라 infra/postgres 의 이미지(공식 postgres + WAL-G)
      docker build --platform linux/arm64 -t "$REGISTRY/gachamind/$svc:$TAG" "$ROOT/infra/postgres"
    else
      docker build --platform linux/arm64 --build-arg "SERVICE=$svc" \
        -t "$REGISTRY/gachamind/$svc:$TAG" "$ROOT"
    fi
  done
}

push() {
  # 저장소가 먼저 있어야 push 가 된다. 새 앱의 첫 배포를 위해 저장소만 targeted apply 한다.
  terraform -chdir="$TF_DIR" apply -input=false -auto-approve \
    -target=aws_ecr_repository.app -target=aws_ecr_lifecycle_policy.app \
    -var 'image_tags={"web"="x","matchmaking"="x","game-session"="x","gs-gateway"="x","user"="x","results-worker"="x","postgres"="x"}' >/dev/null
  aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY"
  for svc in "${SERVICES[@]}"; do
    echo "==> push $svc:$TAG"
    docker push "$REGISTRY/gachamind/$svc:$TAG"
  done
}

# 지금 ECS 서비스가 실제로 쓰는 태스크 정의의 태그(최신 리비전이 아니라 — 롤백됐을 수 있으니). 서비스가 없으면(첫 배포) 빈 값.
current_tag() {
  local svc="$1"
  local td
  td=$(aws ecs describe-services --region "$REGION" --cluster gachamind --services "$svc"     --query 'services[0].taskDefinition' --output text 2>/dev/null || true)
  [ -z "$td" ] || [ "$td" = "None" ] && return 0
  # 우리 ECR 이미지가 아니면(예: 예전 postgres:16-alpine) 태그가 없는 것으로 본다.
  aws ecs describe-task-definition --region "$REGION" --task-definition "$td" \
    --query 'taskDefinition.containerDefinitions[0].image' --output text 2>/dev/null | grep "^$REGISTRY/" | sed 's/.*://' || true
}

# 지금 ALB 가 있으면 true. EDGE_ENABLED 가 주어지면 그 값.
edge_enabled() {
  if [ -n "${EDGE_ENABLED:-}" ]; then echo "$EDGE_ENABLED"; return; fi
  if aws elbv2 describe-load-balancers --region "$REGION" --names gachamind >/dev/null 2>&1; then echo true; else echo false; fi
}

# apply/plan 공통 변수: image_tags(대상 = 새 태그, 나머지 = 지금 배포된 태그), edge_enabled.
tf_vars() {
  local pairs=()
  for svc in "${ALL_SERVICES[@]}"; do
    local tag
    if [ ${#SERVICES[@]} -gt 0 ] && printf '%s\n' "${SERVICES[@]}" | grep -qx "$svc"; then tag="$TAG"; else tag="$(current_tag "$svc")"; tag="${tag:-$TAG}"; fi
    # 그 태그의 이미지가 ECR 에 실제로 있어야 한다. 없으면 존재하지 않는 이미지로 배포되어 서비스가 내려간다.
    if ! aws ecr describe-images --region "$REGION" --repository-name "gachamind/$svc" --image-ids "imageTag=$tag" >/dev/null 2>&1; then
      # plan 은 아무것도 바꾸지 않으니 경고만 하고 계속한다(아직 push 안 한 이미지로 변경 범위를 미리 볼 때).
      if [ "$cmd" = "plan" ]; then echo "warn: gachamind/$svc:$tag 이미지가 ECR 에 아직 없다(plan 이라 계속)" >&2
      else echo "error: gachamind/$svc:$tag 이미지가 ECR 에 없다 — 배포 중단" >&2; exit 1; fi
    fi
    pairs+=("\"$svc\"=\"$tag\"")
  done
  TF_VARS=(-var "image_tags={$(IFS=,; echo "${pairs[*]}")}" -var "edge_enabled=$(edge_enabled)")
  echo "==> ${TF_VARS[*]}" >&2
}

apply() {
  tf_vars
  terraform -chdir="$TF_DIR" apply -input=false -auto-approve "${TF_VARS[@]}"
}

plan() {
  tf_vars
  terraform -chdir="$TF_DIR" plan -input=false "${TF_VARS[@]}"
}

case "$cmd" in
  build) build ;;
  push)  build; push ;;
  plan)  plan ;;
  apply) apply ;;
  all)   build; push; apply ;;
  *) echo "usage: $0 [build|push|plan|apply|all] [service ...]" >&2; exit 1 ;;
esac
