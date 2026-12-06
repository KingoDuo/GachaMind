# infra/test — 인프라 검증 테스트와 결과 원시 데이터

인프라를 바꿀 때마다 같은 테스트를 돌려 **변경 전후를 숫자로 비교**하려고 둔다. 스크립트는 Node 22+ 내장 `fetch`/`WebSocket` 만 써서 의존성이 없다(`pnpm install` 불필요).

| 스크립트 | 하는 일 |
|---|---|
| `smoke.mjs` | 봇 두 명이 가입 → 방 생성 → WS 입장 → 채팅 → 게임 한 판 → 전적, 랭킹 반영까지 실제 사용 흐름을 끝까지 수행 |
| `snapshot.mjs` | AWS 상태(EC2, ASG, ALB 타깃, ECS 서비스)만 기록 |
| `drill.mjs` | 장애 시연(core / AZ). 인스턴스를 실제로 종료하고 RTO, RPO 를 잰다 |
| `load.mjs` | 부하 테스트. 게스트 봇으로 방을 채워 스케일아웃을 관찰 |
| `report.py` | 원시 데이터 → 시각 보고서 `results/report.html` (`report-template.html` 사용) |

```bash
# AWS (환경을 켠 뒤: infra/env.sh up)
node infra/test/smoke.mjs --target https://gachamind.com --stage baseline --snapshot
# 로컬
node infra/test/smoke.mjs --target http://localhost:3000 --stage local
```

`--stage` 는 **어느 인프라 단계에서 돌렸는지** 붙이는 이름이다(`baseline`, `step1-network`, `step2-db-backup` …). 단계 간 비교의 축이므로 같은 단계는 같은 이름을 쓴다.
smoke 는 실제 회원 두 명(`smoke-<시각>-a/b`)을 가입시키고 한 판을 전적, 랭킹에 남긴다.

## 결과 저장 구조

```
results/
  runs.ndjson                       # 색인: 실행마다 한 줄 (요약 포함). 비교는 여기서 시작
  runs/<run_id>/
    meta.json                       # 실행 조건 + 결과 요약 (사람이 보기 좋게 들여쓴 JSON)
    events.ndjson                   # 원시 이벤트, 한 줄에 하나 (append-only)
```

- `run_id` = `<UTC 시작시각>-<test>-<stage>` 예) `20261204T153012Z-smoke-baseline`. 정렬하면 시간순.
- 모든 파일은 git 에 커밋한다(작다). 나중에 커지면 `gzip` 하거나 S3 로 옮겨도 형식은 그대로다.
- 형식이 **NDJSON(줄마다 JSON)** 인 이유: 중간에 죽어도 그때까지의 줄은 남고(append), 스키마를 미리 고정하지 않아도 되며, DuckDB, pandas, jq, 스프레드시트가 그대로 읽는다.

### 이벤트 스키마 (`events.ndjson`)

모든 줄의 공통 필드:

| 필드 | 뜻 |
|---|---|
| `run_id` | 어느 실행인지 |
| `seq` | 실행 안에서의 순번(1부터) |
| `ts` | 기록 시각 ISO8601(UTC, ms) |
| `t_ms` | 실행 시작부터 경과 ms. 그래프의 x 축으로 쓰기 좋다 |
| `kind` | 이벤트 종류 (아래) |

| `kind` | 추가 필드 | 의미 |
|---|---|---|
| `run_start` | `test, stage, target, params` | 실행 시작 |
| `run_end` | `result, summary` | 실행 끝. `result` = pass / fail |
| `step` | `name, status(pass/fail/skipped), duration_ms, detail?, error?` | 시나리오 단계 하나 |
| `http` | `method, path, label, status, duration_ms, error` | HTTP 요청 하나. `status` 0 = 연결 실패 |
| `ws_open` | `client, url, duration_ms` | WebSocket 연결 성립(핸드셰이크 시간) |
| `ws_send` / `ws_recv` | `client, type, bytes` | WS 메시지 하나(본문은 남기지 않음) |
| `ws_close` / `ws_error` | `client, code, reason` / `error` | WS 종료, 오류 |
| `round` | `round, total, draw_relay_ms, answer_ack_ms` | 게임 한 라운드의 지연: 그림 전달, 정답 판정 응답 |
| `aws_snapshot` | `phase, lb, ec2[], asg[], targets[], services[]` | 그 시점 AWS 상태(lib/aws.mjs) |

### smoke 요약(`summary`) 필드

`steps_total, steps_passed, failed_step, room_id, shard, ws_open_ms[], chat_relay_ms, game_ms, rounds[], result_pipeline_ms`

- `result_pipeline_ms`: 게임이 끝난 뒤 전적이 프로필에 보일 때까지(game-session → RabbitMQ → results-worker → user → Postgres). 0.5초 간격 폴링이라 해상도는 ~500ms.

## 조회 예시 (DuckDB)

`brew install duckdb` 후 저장소 루트에서:

```sql
-- 실행 목록
SELECT run_id, test, stage, result, summary.result_pipeline_ms, summary.chat_relay_ms
FROM read_json_auto('infra/test/results/runs.ndjson') ORDER BY started_at;

-- 단계별 HTTP 지연 분포(경로별 p50/p95)
SELECT r.stage, e.path, count(*) n,
       quantile_cont(e.duration_ms, 0.5) p50, quantile_cont(e.duration_ms, 0.95) p95
FROM read_json_auto('infra/test/results/runs/*/events.ndjson', union_by_name=true) e
JOIN read_json_auto('infra/test/results/runs.ndjson') r USING (run_id)
WHERE e.kind = 'http'
GROUP BY ALL ORDER BY r.stage, e.path;

-- 실패한 단계만
SELECT run_id, name, error FROM read_json_auto('infra/test/results/runs/*/events.ndjson', union_by_name=true)
WHERE kind = 'step' AND status = 'fail';

-- CSV/Parquet 로 내보내기(스프레드시트, 노트북용)
COPY (SELECT * FROM read_json_auto('infra/test/results/runs/*/events.ndjson', union_by_name=true))
TO 'events.parquet' (FORMAT parquet);
```

jq 로 빠르게: `jq -c 'select(.kind=="step")' infra/test/results/runs/<run_id>/events.ndjson`
