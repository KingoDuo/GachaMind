#!/usr/bin/env bash
#
# Postgres + WAL-G 래퍼. 하는 일:
#   1) 기동 시 데이터 디렉토리가 비어 있고 S3 에 백업이 있으면 → 복구(베이스 백업 받기 + WAL 재생 후 승격)
#      비어 있고 백업도 없으면 → 새 DB(initdb)
#      S3 에 닿지 못하면 → 새 DB 를 만들지 않고 실패로 끝낸다(ECS 가 다시 띄운다).
#        "조회 실패"를 "백업 없음"으로 착각해 빈 DB 를 만들면 데이터가 사라진 것처럼 보이고, 그 빈 DB 가 같은 경로에
#        WAL 을 덮어써 백업 계보까지 망가진다(2026-12-06 AZ 장애 시연에서 실제로 일어났다).
#   2) Postgres 를 WAL 아카이빙 켠 채로 띄운다: WAL 세그먼트가 차거나 archive_timeout(60초)이 지나면 S3 로 보낸다.
#      → 장애 시 잃는 데이터는 최대 ~60초(RPO)
#   3) 뜬 직후 베이스 백업 한 번, 이후 24시간마다. 베이스 백업은 7개만 남긴다.
#   4) SIGTERM(ECS 가 태스크를 내릴 때)을 받으면 현재 WAL 을 강제로 마감(pg_switch_wal)해 S3 로 보낸 뒤 내린다.
#      → 계획된 종료(env.sh down)에서는 잃는 데이터가 없다.
#
# WALG_S3_PREFIX 가 없으면 아카이빙 없이 공식 이미지 그대로 동작한다(로컬 개발).
set -euo pipefail

log() { echo "[gachamind-pg] $*"; }

if [ -z "${WALG_S3_PREFIX:-}" ]; then
  log "WALG_S3_PREFIX 없음 → 백업 없이 기동"
  exec docker-entrypoint.sh postgres
fi

export PGDATA="${PGDATA:-/var/lib/postgresql/data}"
# wal-g backup-push 가 로컬 소켓으로 접속할 때 쓰는 값
export PGHOST=/var/run/postgresql PGUSER="${POSTGRES_USER:-postgres}" PGDATABASE=postgres
BACKUP_INTERVAL_SECONDS="${BACKUP_INTERVAL_SECONDS:-86400}"
BACKUP_RETAIN="${BACKUP_RETAIN:-7}"
# 같은 이름의 WAL 이 이미 S3 에 있으면 덮어쓰지 않고 실패한다(서로 다른 DB 가 한 경로에 섞이는 사고 방지).
export WALG_PREVENT_WAL_OVERWRITE="${WALG_PREVENT_WAL_OVERWRITE:-true}"

mkdir -p "$PGDATA"
chown postgres:postgres "$PGDATA"
chmod 700 "$PGDATA"

walg() { gosu postgres wal-g "$@"; }

# S3 의 베이스 백업 목록. 성공하면 0 과 함께 BACKUPS 에 목록, 끝내 못 닿으면 1.
# wal-g backup-list: 백업이 없으면 "No backups found" 와 함께 0, 저장소 오류면 1 을 돌려준다.
list_backups() {
  local i
  local n="${S3_LIST_RETRIES:-30}"
  for i in $(seq 1 "$n"); do
    if BACKUPS=$(walg backup-list 2>/tmp/walg-list.err); then return 0; fi
    log "S3 백업 목록 조회 실패 ($i/$n): $(grep -m1 ERROR /tmp/walg-list.err | cut -c1-200)"
    sleep 5
  done
  return 1
}

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  if ! list_backups; then
    log "S3 에 닿지 못함 → 새 DB 를 만들지 않고 종료한다(ECS 가 다시 띄운다)"
    exit 1
  fi
  # 파이프(echo | grep -q)를 쓰지 않는다: pipefail 아래에서 grep -q 가 먼저 끝나면 앞쪽이 SIGPIPE 로 실패해
  # "백업 없음"으로 잘못 판정될 수 있다(예전 코드 'wal-g backup-list | grep -q' 의 유력한 사고 원인).
  if grep -q '^base_' <<<"$BACKUPS"; then
    started=$(date +%s)
    log "데이터 디렉토리가 비어 있음 → S3 에서 복구 시작 ($WALG_S3_PREFIX)"
    walg backup-fetch "$PGDATA" LATEST
    # recovery.signal: 기동하면 restore_command 로 S3 의 WAL 을 끝까지 재생하고 새 타임라인으로 승격한다.
    gosu postgres touch "$PGDATA/recovery.signal"
    log "베이스 백업 받음 ($(( $(date +%s) - started ))초). WAL 재생은 Postgres 기동 중에 진행"
  else
    # 베이스 백업은 없는데 WAL 이 남아 있으면 누군가 쓰던 경로다. 새 DB 로 덮지 않는다.
    WALS=$(walg st ls wal_005/ 2>/dev/null || true)
    if grep -q '0000000' <<<"$WALS"; then
      log "S3 에 베이스 백업은 없는데 WAL 이 있다($WALG_S3_PREFIX) → 새 DB 를 만들지 않고 종료. 경로를 확인하라"
      exit 1
    fi
    log "데이터 디렉토리도 S3 백업도 없음 → 새 DB 로 시작"
  fi
fi

docker-entrypoint.sh postgres \
  -c wal_level=replica \
  -c archive_mode=on \
  -c "archive_command=wal-g wal-push %p" \
  -c archive_timeout=60 \
  -c "restore_command=wal-g wal-fetch %f %p" &
pg=$!

# 종료 신호: 현재 WAL 을 마감해 아카이브시키고, 아카이버가 다 보낼 때까지 기다린 뒤 fast shutdown.
shutdown() {
  log "SIGTERM → WAL 마감 후 종료"
  gosu postgres psql -Atqc "select pg_switch_wal()" >/dev/null 2>&1 || true
  for _ in $(seq 1 60); do
    ls "$PGDATA"/pg_wal/archive_status/*.ready >/dev/null 2>&1 || break
    sleep 1
  done
  pending=$(ls "$PGDATA"/pg_wal/archive_status/*.ready 2>/dev/null | wc -l || true)
  log "아카이브 대기 중인 WAL: ${pending}개"
  kill -INT "$pg" 2>/dev/null || true
  wait "$pg" || true
  log "종료"
  exit 0
}
trap shutdown TERM INT

# 베이스 백업: 기동 직후(복구했으면 새 타임라인의 기준점) + 주기적으로.
(
  until gosu postgres pg_isready -q; do sleep 2; done
  # 복구 중이면(recovery.signal 이 남아 있는 동안) 승격을 기다린다
  while [ -f "$PGDATA/recovery.signal" ]; do sleep 2; done
  while true; do
    started=$(date +%s)
    if walg backup-push "$PGDATA"; then
      log "베이스 백업 완료 ($(( $(date +%s) - started ))초)"
      walg delete retain FULL "$BACKUP_RETAIN" --confirm >/dev/null 2>&1 || true
    else
      log "베이스 백업 실패"
    fi
    sleep "$BACKUP_INTERVAL_SECONDS"
  done
) &

wait "$pg"
