#!/usr/bin/env bash
#
# WAL-G 백업, 복구를 AWS 없이 검증한다: SeaweedFS(S3 호환)를 띄우고 postgres 이미지로
#   1) 새 DB 기동 → 베이스 백업
#   2) 행 A 쓰기 → 정상 종료(SIGTERM: WAL 마감) → 디스크 버리고 새 컨테이너 → A 가 복구되는지
#   3) 행 B 쓰고 70초 대기(archive_timeout 60초 경과) → 강제 종료(SIGKILL, 장애) → 디스크 버리고 복구 → B 가 있는지
#   4) 행 C 쓰고 바로 강제 종료 → 복구 → C 는 잃을 수 있다(RPO ≤ 60초의 의미). 결과만 기록
#   5) S3 에 못 닿는 상태로 빈 디스크 기동 → 새 DB 를 만들지 않고 실패 종료해야 한다
#   6) 베이스 백업 없이 WAL 만 있는 경로로 빈 디스크 기동 → 새 DB 를 만들지 않고 실패 종료해야 한다
# 사용법: infra/postgres/test-local.sh   (Docker 필요, 약 4분)
set -euo pipefail
cd "$(dirname "$0")"

NET=gm-walg-test
IMG=gachamind-pg:test
ENV=(-e POSTGRES_USER=gachamind -e POSTGRES_PASSWORD=pw -e POSTGRES_DB=gachamind
     -e WALG_S3_PREFIX=s3://pgbackup/test -e AWS_ACCESS_KEY_ID=minio -e AWS_SECRET_ACCESS_KEY=minio123
     -e AWS_ENDPOINT=http://minio:9000 -e AWS_S3_FORCE_PATH_STYLE=true -e AWS_REGION=us-east-1)

cleanup() { docker rm -f gm-pg gm-minio >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

docker build -q -t "$IMG" . >/dev/null
docker network create "$NET" >/dev/null
# S3 호환 저장소(이름은 minio 로 두지만 SeaweedFS — MinIO 이미지는 더 이상 공개 배포되지 않는다). 인증 없이 연다.
docker run -d --name gm-minio --network "$NET" --network-alias minio chrislusf/seaweedfs server -s3 -s3.port=9000 >/dev/null
for _ in $(seq 1 30); do
  docker run --rm --network "$NET" -e AWS_ACCESS_KEY_ID=minio -e AWS_SECRET_ACCESS_KEY=minio123 -e AWS_DEFAULT_REGION=us-east-1 \
    amazon/aws-cli --endpoint-url http://minio:9000 s3 mb s3://pgbackup >/dev/null 2>&1 && break
  sleep 2
done

start_pg() { docker run -d --name gm-pg --network "$NET" --stop-timeout 120 "${ENV[@]}" "$IMG" >/dev/null; }
wait_log() { # $1 패턴, $2 초
  for _ in $(seq 1 "$2"); do docker logs gm-pg 2>&1 | grep -q "$1" && return 0; sleep 1; done
  echo "TIMEOUT waiting for: $1"; docker logs gm-pg 2>&1 | tail -30; exit 1
}
sql() { docker exec gm-pg psql -U gachamind -d gachamind -Atqc "$1"; }
fresh() { docker rm -f gm-pg >/dev/null; start_pg; } # 컨테이너(=디스크)를 통째로 버리고 새로

t() { date +%s; }
echo "1) 새 DB + 베이스 백업"
start_pg; wait_log "베이스 백업 완료" 90
sql "create table probe(name text primary key, at timestamptz default now())"

echo "2) 행 A → 정상 종료(SIGTERM) → 디스크 버리고 복구"
sql "insert into probe(name) values ('A')"
docker stop gm-pg >/dev/null
docker logs gm-pg 2>&1 | grep "아카이브 대기" || true
s=$(t); fresh; wait_log "베이스 백업 완료" 180
echo "   복구 후 행: $(sql "select string_agg(name, ',' order by name) from probe") (복구+백업 $(( $(t) - s ))초)"

echo "3) 행 B → 70초 대기 → 강제 종료(SIGKILL) → 복구"
sql "insert into probe(name) values ('B')"
sleep 70
docker kill gm-pg >/dev/null
s=$(t); fresh; wait_log "베이스 백업 완료" 180
echo "   복구 후 행: $(sql "select string_agg(name, ',' order by name) from probe") (복구+백업 $(( $(t) - s ))초)"

echo "4) 행 C → 즉시 강제 종료 → 복구 (C 는 잃을 수 있음)"
sql "insert into probe(name) values ('C')"
docker kill gm-pg >/dev/null
fresh; wait_log "베이스 백업 완료" 180
echo "   복구 후 행: $(sql "select string_agg(name, ',' order by name) from probe")"

echo "5) S3 에 못 닿음 → 새 DB 를 만들면 안 된다"
docker rm -f gm-pg >/dev/null
docker run --name gm-pg --network "$NET" "${ENV[@]}" -e AWS_ENDPOINT=http://nohost:9000 -e S3_LIST_RETRIES=2 "$IMG" >/dev/null 2>&1 && rc=0 || rc=$?
if [ "$rc" != 0 ] && ! docker logs gm-pg 2>&1 | grep -q "새 DB 로 시작"; then echo "   OK: 종료 코드 $rc, initdb 안 함"; else echo "   FAIL: rc=$rc"; docker logs gm-pg 2>&1 | tail -5; exit 1; fi

echo "6) WAL 만 있고 베이스 백업이 없는 경로 → 새 DB 를 만들면 안 된다"
docker rm -f gm-pg >/dev/null
docker run --rm --network "$NET" -e AWS_ACCESS_KEY_ID=minio -e AWS_SECRET_ACCESS_KEY=minio123 -e AWS_DEFAULT_REGION=us-east-1 --entrypoint sh \
  amazon/aws-cli -c "echo x > /tmp/w && aws --endpoint-url http://minio:9000 s3 cp /tmp/w s3://pgbackup/walonly/wal_005/000000010000000000000001.lz4" >/dev/null
docker run --name gm-pg --network "$NET" "${ENV[@]}" -e WALG_S3_PREFIX=s3://pgbackup/walonly "$IMG" >/dev/null 2>&1 && rc=0 || rc=$?
if [ "$rc" != 0 ] && docker logs gm-pg 2>&1 | grep -q "WAL 이 있다"; then echo "   OK: 종료 코드 $rc, 거부"; else echo "   FAIL: rc=$rc"; docker logs gm-pg 2>&1 | tail -5; exit 1; fi
echo "ALL OK"
