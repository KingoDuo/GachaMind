# gachaMind

## 개요
[skribbl.io](https://skribbl.io/)를 모티프로 한 웹 캐치마인드(그림 맞추기) 서비스. 플레이어가 자유롭게 방을 만들고 참여하며, 한 방에 최대 100명까지 수용하는 것이 핵심 요구사항이다.

이 프로젝트의 주요 목적은 **여러 서버로 나뉜 아키텍처를 직접 설계·운영해보는 경험**을 쌓는 것이다. 그래서 트래픽이 검증되지 않은 초기 단계에도 역할별 서버 분리, 서비스 간 통신(Redis/MQ/HTTP), 데이터 소유 경계 같은 패턴을 의도적으로 먼저 적용한다. 익명 게스트 플레이는 유지하되, 회원가입/영속 데이터(전적 등)는 별도 서비스로 붙인다.

## 아키텍처

### 서비스 구성
역할이 다른 서버를 포트로 분리한 모노레포(pnpm workspace). 전부 Node/TypeScript.

| 서비스 | 역할 | 프레임워크 | 상태 |
|---|---|---|---|
| **web** | UI 렌더 + BFF(프론트도어). 브라우저의 유일한 진입점 | Next.js (App Router) | 무상태 |
| **matchmaking** | 방 탐색·배정. 어느 replica에 방이 있는지 관리 | Fastify | Redis 공유상태 |
| **game-session** | 실시간 게임 authority(그림·채팅·정답판정·게임루프). 태스크 하나가 샤드 하나, 수평확장 | 프레임워크 없는 `ws` | 인메모리(휘발성) |
| **gs-gateway** | 브라우저 WebSocket 을 방이 있는 샤드로 이어 주는 무상태 TCP 중계기(AWS 전용 경로) | Node `http`+`net` | 무상태 |
| **user** | 가입·로그인·프로필·전적(저장·조회) | NestJS + Postgres | user DB(Postgres)의 주인 |
| **results-worker** | 게임 결과 이벤트 소비 → user 내부 API 로 전달 | Node + amqplib | 무상태 워커 |

인프라: **Redis**(매칭 공유상태, 향후 세션), **Postgres**(user DB), **RabbitMQ**(게임 이벤트 버스).

### 프레임워크 선택 근거
- **game-session은 프레임워크 없이** — 최대 100명이 그림 좌표를 스트리밍하는 핫패스라 순수 처리량·제어권 우선. 방 하나를 한 프로세스가 인메모리로 통째로 들고 있는 authoritative 모델(Colyseus/Socket.IO room과 같은 패턴)이라, 요청-수명주기 중심의 무거운 프레임워크는 오히려 안 맞는다. socket.io도 자체 프로토콜 오버헤드 + native WebSocket 포기 때문에 쓰지 않는다(하트비트·재연결은 직접 구현).
- **user는 NestJS** — CRUD + DI + 인증 + ORM이 필요한 전형적 요청-응답 도메인이라 Nest가 빛나는 자리.
- **web은 Next.js** — 실질적인 UI(캔버스·채팅·타이머)를 렌더하고, 실시간 핫패스는 우회(아래)하므로 처리량 부담이 없다.

### 데이터 소유 원칙 (핵심 규율)
> **각 데이터에는 주인 서비스가 하나뿐이다. 다른 서비스는 그 테이블을 직접 읽거나 쓰지 않는다.**

"소유"는 DB 접속 권한이 아니라 **책임**이다: 그 DB 의 스키마(마이그레이션)를 바꾸는 유일한 서비스이고, 쓰는 유일한 서비스이며, 다른 서비스가 그 데이터를 원하면 주인의 API(HTTP)나 주인이 내보내는 이벤트(MQ)를 통해서만 얻는다. 스키마와 그걸 읽고 쓰는 코드는 같이 바뀌어야 하므로 마이그레이션 파일은 주인 서비스의 저장소에 있고, 기동 시 주인이 적용한다.

- **user DB(Postgres)의 주인은 user 서버**다. 계정(`users`)과 전적(`games` / `game_players` / `user_stats`)이 모두 여기 있고, 스키마는 `apps/user/src/migrations` 의 TypeORM 마이그레이션으로만 바뀐다(기동 시 자동 적용, 이력은 `migrations` 테이블). game-session 상태는 인메모리로 휘발성.
- **results-worker 는 DB 를 만지지 않는다.** `game.events` 를 받아 user 의 내부 API(`POST /internal/games`)로 넘기고 응답 코드로 ack/재시도를 정한다(200 ack, 4xx 버림, 5xx·연결 실패 requeue). 큐가 버퍼라 user 가 잠깐 죽어도 game-session 은 발행만 하고 끝난다.
- 서비스 간 접근은 정해진 통로로만: **Redis**(공유 상태), **RabbitMQ**(이벤트), **HTTP API**(동기 질의).
- "서버마다 DB"가 아니라 "데이터마다 주인 하나". web/matchmaking/game-session/results-worker 는 자기 테이블이 없다(무상태).
- 전적에 남는 닉네임(`game_players.nickname`, `user_stats.nickname`)은 게임 당시 스냅샷이고, 지금 닉네임은 `users` 가 답한다. `game_players.user_id` → `users` 외래키는 두지 않는다(게스트 행이 있고, 판의 기록은 계정과 별개로 남는다).

### 엣지 vs 내부 (통신 경로)
상호작용의 성격에 따라 경로를 나눈다.

- **엣지(브라우저가 직접 접근, 호스트 포트 공개):**
  - `web`(3000) — UI/BFF.
  - `game-session`(4001~) — 클라이언트가 **WebSocket으로 직접 접속**. 초당 수백~수천 건 실시간이라 web을 거치지 않는다.

**샤드는 미리 정한 목록이 아니라 "지금 떠 있는 프로세스"다.** game-session 프로세스는 뜰 때 자기 이름(AWS 는 ECS 태스크 id, 로컬은 포트)과 닿을 수 있는 주소(인스턴스 사설 IP + 동적 호스트 포트)를 정해 Redis `session:{shard}`에 등록하고 TTL 로 유지한다(`config.ts` — 태스크 id·호스트 포트는 태스크 메타데이터 엔드포인트 v4, 인스턴스 IP 는 컨테이너 메타데이터 파일. Service Connect 가 붙은 bridge 태스크는 포트 매핑이 pause 컨테이너에 걸려 파일의 PortMappings 가 비어 있다). 그래서 샤드가 늘고 줄어도(오토스케일링·크래시) 아무도 목록을 관리하지 않는다: matchmaking 은 `session:*` 를 스캔해 후보를 고르고, gs-gateway 는 접속 경로 `/gs/{shard}` 의 이름을 같은 키로 실제 주소로 바꿔 TCP 로 이어 준다. 로컬(pnpm dev/compose)은 게이트웨이 없이 브라우저가 샤드 포트로 직접 붙는다(샤드 이름 = 포트).
- **내부(web/서비스만 호출):**
  - `matchmaking`·`user`·`results-worker` — 브라우저는 직접 안 부른다.

**유저 데이터 조회는 BFF 경로**로: `브라우저 → web → user`. web은 데이터를 소유/캐싱하지 않는 통로이자, 세션쿠키↔토큰 변환 지점이며, user 서비스를 외부에 노출하지 않는 방패다. user 의 내부 API(`GET /users/{username}/profile|games`, `GET /leaderboard[/{username}]`, `POST /internal/games`)는 인증이 없다 — 누구의 것을 보여줄지는 web 이 정한다.

### 방 배정(매칭) 흐름
1. 브라우저가 web(BFF)에 요청 → web이 **matchmaking**에 위임.
2. matchmaking이 Redis를 조회해 배정을 정함:
   - `room:{roomId}` Hash `{ shard, capacity, playerCount, phase }`, `rooms:joinable` Set(정원 남은 방), `session:{shard}` Hash(샤드별 부하).
   - **빠른 매칭**: `rooms:joinable`에서 무작위로 하나 골라 난입("진행 중인 방에 랜덤 난입"이 기본 옵션). 없으면 새 방.
   - **새 방**: **binpack** — 접속 수 상한(`SHARD_CONNECTION_LIMIT`, 기본 200) 아래에서 가장 찬 샤드에 배정, 전부 넘었으면 가장 빈 샤드. 웹 서버와 반대로 몰아 채우는 이유는 빈 샤드가 생겨야 오토스케일링이 줄일 수 있어서다.
3. 클라이언트는 배정받은 샤드로 WS 연결. 프로덕션은 `wss://도메인/gs/{shard}` → ALB → gs-gateway → (Redis 에서 주소 조회) → 그 샤드. 로컬은 `ws://host:{shard}` 직결.
4. game-session은 **occupancy(playerCount)와 joinable 소속만** Redis에 갱신하고, 방이 비면 matchmaking에 정리 콜백(DELETE)을 보낸다.

방 코드는 사람이 부르고 받아 적는 값이라 5자리 Crockford Base32(`packages/shared`의 `generateRoomCode`)다. 짧은 만큼 충돌이 가능해서 matchmaking이 Redis `HSETNX`로 코드를 선점해야 확정된다. 코드를 받는 입구(web 입장 폼·URL, matchmaking 조회, game-session join)는 전부 `normalizeRoomCode`를 통과시켜 대소문자·O/0 표기 차이를 흡수한다.

핵심: **occupancy의 source of truth는 game-session 인메모리**이고 Redis는 그 projection(사본)이다. matchmaking의 Redis 조회는 "제안"일 뿐, 정원 최종 판정은 authority인 game-session이 WS join 시점에 한다(꽉 차면 `room-full`로 튕김).

### Redis
- **확정 용도 — 방 매칭 공유상태**: game-session이 여러 샤드에 흩어져 있으므로, 어떤 방이 어느 샤드에 열려 있고 입장 가능한지를 프로세스 경계 너머로 공유해야 한다. matchmaking이 이 인덱스를 읽는다.
- **세션/신원 브릿지에는 쓰지 않는다**: user가 발급한 JWT를 game-session이 같은 `JWT_SECRET`으로 로컬 검증한다(아래 "계정과 세션"). join 핫패스에 Redis 조회가 생기지 않는다.
- **클라이언트는 `ioredis`로 통일** — Redis를 쓰는 모든 서비스는 node-redis가 아니라 ioredis를 쓴다(자동 연결·재연결, Cluster/Sentinel 성숙, BullMQ 등 생태계 호환). 명령어는 소문자(`hset`/`hgetall`).
- 휘발성 원칙에 따라 영속 볼륨 없이 운영.

### RabbitMQ (메시지 큐)
- **용도 — 게임 종료 후처리**: game-session이 게임 종료 시 결과 이벤트를 `game.events` 큐에 발행 → **results-worker**가 소비해 user 의 내부 API 로 넘김 → user 가 전적(`games`/`game_players`)과 회원별 누적 집계(`user_stats`)를 한 트랜잭션에 기록(gameId 로 멱등). 휘발성 게임 도메인 → 영속 유저 도메인을 잇는 **비동기 브릿지**.
- 로비↔게임 사이의 "연결"용이 아니라(그건 Redis/HTTP로 충분), 게임서버 "뒤"의 비동기 side-work용이다.

### 화면 렌더링
- 로비/인게임 화면 모두 **같은 Next.js 앱**의 다른 라우트로 렌더링. game-session은 화면을 그리지 않는 headless 서버.
- 화면은 다섯: `/`(닉네임 입력) → `/lobby`(방 목록·방 만들기·빠른 시작·코드 입장) → `/room/{코드}`(게임), 그리고 `/profile/{아이디}`(프로필: 계정 + 누적 전적 + 최근 게임 목록. 누구나 볼 수 있고 `/profile`은 내 것으로 리다이렉트), `/leaderboard`(랭킹: 누적 점수·1등 횟수·한 판 최고점 탭, 회원 상위 100명·전체 기간, 로그인했으면 내 순위. 로비처럼 진입 1회 + 새로고침).
- 방 목록은 `GET /api/rooms` → matchmaking `GET /rooms`. **최초 진입 1회 + 새로고침 버튼**으로만 받는 스냅샷이다(폴링·구독 없음). 참여 가능한 방(`rooms:joinable`)만 나오므로 정원이 찬 방과 아직 아무도 접속하지 않은 예약 방은 빠진다.
- 닉네임은 sessionStorage(`gachamind:nickname`)에 둔다. 쿼리스트링으로 나르면 방 링크를 복사해 줄 때 남의 닉네임이 따라간다. 닉네임 없이 방 링크로 들어오면 `/?next=/room/{코드}`로 보내 입력받고 되돌린다. 로그인한 사람도 같은 자리에 계정 닉네임을 넣으므로 로비·방 화면은 게스트/회원을 구분하지 않는다.

### 계정과 세션
- **게스트와 회원이 공존**한다. 입구(`/`)에서 아이디/비밀번호로 가입·로그인하거나, 닉네임만 넣고 "게스트로 플레이"한다. 회원은 `users.username`(로그인 아이디, unique, 공백 뺀 출력 가능 ASCII)과 `users.nickname`(표시용, 중복 허용, 게스트와 같은 규칙)을 갖는다. 비밀번호는 1~72자(bcrypt 한계) 출력 가능 ASCII. 규칙 상수는 `packages/shared`에 있고, user 서비스는 빌드 제약으로 `apps/user/src/auth/rules.ts`에 같은 값을 한 벌 더 둔다.
- **세션은 httpOnly 쿠키**(`gachamind_session`, 7일). 브라우저 → web `/api/auth/{signup,login,logout,me}` → user `/auth/*`. web이 user가 준 JWT를 쿠키로 심고, 다시 부를 땐 쿠키를 Bearer로 바꿔 user에 전달한다. 브라우저 JS는 토큰을 만지지 않고, user 서비스는 외부에 노출되지 않는다.
- **game-session은 WS 핸드셰이크의 쿠키로 "누구"인지 안다.** 같은 도메인(로컬은 같은 호스트)이라 쿠키가 자동으로 실리고, `JWT_SECRET`으로 로컬 검증한다(`apps/game-session/src/auth.ts`). 유효하면 닉네임·userId를 토큰에서 쓰고(join 메시지의 닉네임은 무시, 사칭 방지), 없거나 깨졌으면 게스트(userId null). 접속을 막지는 않는다.
- 전적(`game_players.user_id`)은 회원만 채워지고 게스트는 null. 조회는 `브라우저 → web /api/profiles/{아이디}[/games] → user /users/{아이디}/profile|games`. 게임 목록은 (finished_at, game_id) keyset 커서 페이지네이션.

### 제외/유보된 것
- **Nginx/게이트웨이**: 로컬 개발 범위에선 제외(각 서비스에 직접 포트로 접속). 라우팅이 복잡해지면 그때 도입.
- **하트비트·자동 재연결**: 아직 미구현. game-session에 ping/pong(죽은 연결 정리)과 클라 재연결은 반드시 채워야 할 자리.
- **로그인 강제**: 게스트(익명 닉네임) 플레이를 유지하고, 회원가입은 선택.
- **비밀번호 찾기·닉네임 변경·refresh 토큰**: 없음. 세션은 7일 JWT 하나로 끝.

## 디렉토리 구조
```
apps/
  web/             # Next.js — UI + BFF.  /api/rooms 는 matchmaking, /api/auth·/api/profiles·/api/leaderboard 는 user 로 프록시(세션 쿠키↔토큰)
                   #   app/(입구) app/lobby app/room/[roomId] app/profile/[username] app/leaderboard, features/{auth,lobby,room,player,profile,leaderboard,ui}
  matchmaking/     # Fastify — 방 배정 (Redis 매칭 상태 소유)
  game-session/    # ws — 실시간 authority. src/room.ts(Room/RoomManager), src/index.ts, src/config.ts(샤드 이름·주소 결정)
  gs-gateway/      # /gs/{shard} WebSocket 을 Redis 의 session:{shard} 주소로 이어 주는 중계기
  user/            # NestJS + TypeORM(Postgres). user DB 의 주인. src/auth(가입·로그인·JWT) src/user(계정) src/history(전적 저장·조회·리더보드) src/migrations
  results-worker/  # Node + amqplib — game.events 소비 → user POST /internal/games 로 전달
packages/
  shared/          # 서비스 간 계약 (메시지 타입, Redis 키, MQ 이벤트 스키마)
infra/
  docker-compose.yml   # redis + postgres + rabbitmq + 6개 서비스
Dockerfile         # 6개 서비스 공용. SERVICE 빌드 인자로 어느 앱의 이미지인지 정한다
```

## 실행 방법
```bash
pnpm install

# A) 인프라만 docker + 서비스는 로컬 개발
./docker.sh infra      # redis + postgres + rabbitmq
pnpm dev:web           # dev:web / dev:matchmaking / dev:game-session / dev:user / dev:worker

# B) 전부 docker
./docker.sh start      # 5개 서비스 + 인프라 빌드/기동  (내리기: ./docker.sh stop)
```
도커 오케스트레이션은 루트 `docker.sh`로 일원화(`start`/`rebuild`/`stop`/`restart`/`infra`/`logs`/`ps`/`clean`). `./docker.sh help` 참고.
Docker 이미지는 루트 `Dockerfile` 하나로 만든다(`--build-arg SERVICE=<앱이름>`, 멀티스테이지 → 서비스별로 그 앱의 prod 의존성만 든 얇은 이미지). build context는 repo 루트다(shared + lockfile 때문). 서비스 간엔 컨테이너명(`redis`/`postgres`/`rabbitmq`/`matchmaking`)으로 통신한다. 환경변수 예시는 `.env.example` 참고.

> **주의:** pnpm 11.10은 Node 22.13+를 요구한다(`packageManager` 핀).

## AWS 배포
계정 `472227100986` / 서울(`ap-northeast-2`) / 도메인 `gachamind.com`(Route53). 인프라는 `infra/terraform`(Terraform, 상태는 S3 `gachamind-tfstate-…`), 배포는 `infra/deploy.sh`.
- **요구사항(2026-12 정함)**: AZ 하나가 죽어도 웹은 즉시, 로그인·전적은 30분 안에 자동 복구(A2·C2) / DB 손실 ≤ 1분(B2) / 평소 꺼 둠, 꺼 둔 동안 비용 최소(D1) / 평일 18~24시 피크(E2) / 샤드 장애 시 그 방은 끊겨도 됨(F1) / 관리형 대신 직접 구성(H2) / 상태 서버는 사설망(I2) / 알람 없음(J1). 아래 구조는 전부 이 요구사항에서 나왔다. 그림은 `infra/architecture.drawio`.
- **현재 형태**: ECS on EC2, 인스턴스는 두 부류이고 둘 다 ASG(arm64, `bridge` 네트워크·동적 호스트 포트). ECS 서비스 9개(redis/postgres/rabbitmq/web/matchmaking/gs-gateway/user/results-worker/game-session). game-session 은 서비스 하나에 태스크 N개(`game_session_count` 초기값, 이후 desired 는 Terraform 이 무시)이고 태스크 하나가 샤드 하나다. VPC 는 AZ 두 곳에 공개·사설 서브넷 하나씩(`network.tf`).
  - **core** ASG(`gachamind-core`, t4g.small, **min=max=1**, 사설 서브넷 두 AZ): redis/rabbitmq/postgres. 늘리려는 게 아니라 "죽으면 다른 AZ 에 다시 띄운다"만 쓴다. 공인 IP 없음, SG 는 app 인스턴스에서 오는 동적 포트만 받는다. core 서비스는 `attribute:role == core` 로 배치되므로 새 인스턴스를 그대로 따라간다.
  - **Postgres 의 원본은 S3** 다(`backup.tf`, `infra/postgres`). 공식 postgres:16 + WAL-G 이미지가 WAL 을 60초(`archive_timeout`)마다, 베이스 백업을 기동 직후·24시간마다 `s3://gachamind-pg-backup-<계정>/pg` 에 올린다(7벌, 버저닝 7일). 인스턴스 디스크(`/data/postgres`)는 캐시라 비어 있으면 S3 에서 복구하며 뜬다(베이스 + WAL 재생 → 승격). SIGTERM 을 받으면 `pg_switch_wal` 로 마지막 WAL 을 올리고 내린다(stopTimeout 120). 로컬 검증은 `infra/postgres/test-local.sh`(SeaweedFS). WALG_S3_PREFIX 가 없으면(compose) 그냥 공식 이미지처럼 돈다.
  - **NAT 인스턴스** AZ 마다 1대(`nat.tf`, t4g.nano, iptables MASQUERADE): 사설 서브넷의 기본 경로. NAT Gateway 는 정지가 안 돼 D1 에 안 맞는다. AZ 마다 두는 건 한 AZ 가 죽어도 다른 AZ 의 core 가 나가서 복구할 수 있게. S3 는 게이트웨이 엔드포인트(무료)로 NAT 를 안 거친다.
  - **app** ASG(`gachamind-app`, t4g.medium, 공개 서브넷 두 AZ, env.sh up 때 **min 2**~max 4): web/matchmaking/gs-gateway/user/worker/game-session. 이 ASG 는 **ECS capacity provider** `gachamind-app` 으로 묶여 있고, app 서비스는 `launch_type` 대신 이 capacity provider 로 뜬다. 대수는 ECS 관리형 스케일링이 정한다 — 태스크를 놓을 자리가 모자라면 인스턴스 +1, 비면 -1(target 100, 단 min 아래로는 안 내림). 줄일 때 managed draining 이 태스크를 정상 종료시키지만 그 인스턴스의 game-session 샤드 방은 끊긴다. **무상태 서비스(web/gs-gateway/matchmaking/user)는 태스크 2개**이고 배치는 AZ → 인스턴스 순 spread 라 AZ 마다 하나씩 있다. **웜 풀**(정지 상태 대기, `ECS_WARM_POOLS_CHECK`)로 스케일아웃 때 새로 부팅하지 않고 꺼내 쓴다.
  - **game-session 오토스케일링**(`aws_appautoscaling_*`, `game_session_scaling` 변수: min 1 / max 8 / CPU 60%): 태스크 = 샤드이므로 이게 샤드를 늘리고 줄이는 장치다. 태스크 cpu 1024(vCPU 1개, Node 단일 스레드라 그 이상 못 씀) 대비 서비스 평균 CPU 가 목표를 넘으면 태스크 +, 밑돌면 -. 인스턴스는 capacity provider 가 따라온다. **피크 스케줄**(`game_session_peak`): 평일 18시 KST 에 최소 3, 자정에 1 로(scheduled action 이 min 을 바꾸므로 Terraform 은 target 의 min/max 를 무시한다). **줄일 때 방이 있는 태스크는 안 죽는다** — game-session 이 방이 생기면 자기 태스크에 scale-in 보호를 걸고(`protection.ts`, 태스크 롤 `ecs:UpdateTaskProtection`, 60분 만료·하트비트 갱신) 방이 없어지면 푼다. ECS 는 보호 안 된 빈 태스크부터 내리고, 전부 보호 중이면 기다린다. 배포도 보호된 옛 태스크는 비워질 때까지 못 내리므로 게임 중엔 배포가 그만큼 늦게 끝난다. 빈 샤드가 생기게 하려고 matchmaking 이 새 방을 binpack 으로 몰아 넣는다.
- **켜고 끄기는 `infra/env.sh up [max] | down | status`**. 켜기 = 입구(ALB·DNS) 생성 → NAT 시작 → core ASG 1 → app ASG min 2. 끄기 = postgres 정상 종료(마지막 WAL → S3 확인) → app·core ASG 0(인스턴스 **종료**) → NAT 정지 → 입구 삭제. 그래서 **켤 때마다 DB 를 S3 에서 복구한다**(= 매번 재해 복구를 연습). Terraform 은 ASG 의 min/max/desired 변경을 무시한다. **입구는 `edge_enabled` 변수**로 Terraform 이 만들고 지운다(ALB 는 트래픽이 없어도 시간당 과금) — 콘솔에서 지우면 state 와 어긋난다. 배포(deploy.sh·Actions)는 지금 ALB 유무를 그대로 넘긴다. 꺼 둔 동안 남는 비용은 NAT EBS·S3 백업·Route53 존(월 ~$1). 켜 둔 동안 시간당 ~$0.19. 서비스 간 호출은 **ECS Service Connect** 로 compose 와 같은 이름(`http://matchmaking:4000`, `redis://redis:6379`, `postgres:5432`)을 쓴다 — 태스크마다 붙는 프록시가 이름을 실제 (인스턴스, 포트)로 풀어주므로 인스턴스가 바뀌어도 env 값이 안 바뀐다.
- **ALB ↔ ECS 연동**: 타깃그룹의 내용물은 Terraform 이 아니라 **ECS 가 채운다**(`aws_ecs_service.load_balancer`). 태스크가 뜨면 (인스턴스, 동적 포트)가 등록되고 내려가면 빠진다. 무상태 서비스와 game-session(샤드 = 태스크라 새 태스크는 새 이름)은 롤링(min 100/max 200)이고, postgres 만 "내리고 올리기"(min 0/max 100). web `desired_count` 를 2로 올리면 ALB 가 두 태스크로 분산한다. **game-session 은 ALB 뒤에 없다** — 방이 특정 프로세스에 있어 ALB 가 고를 수 없으므로 gs-gateway 가 Redis 를 보고 잇는다. ALB 는 "어느 서비스로"만 정하고, "그 서비스의 어느 프로세스로"는 무상태면 ALB 가 아무 데나, 상태 있으면 게이트웨이가 정한다.
- **입구는 ALB + ACM(HTTPS)**: Route53 apex/www → ALB Alias. `:80`→443 리다이렉트, `:443` 기본 → web 타깃그룹, **`/gs/*` → gs-gateway 타깃그룹**(경로 규칙 하나). EC2 SG 는 동적 포트 범위(32768~65535)를 ALB 와 같은 SG(Service Connect 프록시 간)에서만 받는다. 클라이언트는 https 페이지면 `wss://도메인/gs/{shard}`, http(로컬)면 `ws://host:{shard}` 로 붙는다(`useRoomSocket.ts`). game-session 은 같은 포트에 `GET /health`와 30s WS ping(ALB idle timeout·유령 연결 정리)을 가진다. app 인스턴스는 `ECS_ENABLE_CONTAINER_METADATA=true` 라 컨테이너가 자기 태스크 id·인스턴스 IP·호스트 포트를 메타데이터 파일로 받는다. 헬스체크는 web `/api/health`, gs-gateway `/health`.
- 비밀값(Postgres 비밀번호, `DATABASE_URL`, `JWT_SECRET`)은 Terraform 이 생성해 SSM Parameter Store 에 두고 태스크 정의가 ARN 으로 참조한다.
- 브랜치: 기본 브랜치는 **`dev`**(작업 브랜치). `main` 은 배포 브랜치라 직접 push 를 막고 **dev → main PR 머지로만** 반영한다(GitHub ruleset `protect-main`: PR 필수·force push/삭제 금지). main 에 머지되는 순간이 배포 시점. 환경이 꺼져 있으면(env.sh down) apply 는 성공하되 새 태스크는 켤 때까지 대기한다(circuit breaker 가 롤백했으면 `deploy.sh apply` 로 다시 밀기).
- 배포: **main 에 push 되면 GitHub Actions**(`.github/workflows/deploy.yml`)가 바뀐 앱만 arm64 이미지로 빌드(QEMU)·ECR push(태그 = 커밋 sha)하고, `image_tags` map(바뀐 앱 = 새 sha, 나머지 = 지금 배포된 태그)으로 `terraform apply` → 바뀐 서비스만 재배포(무상태 서비스는 무중단, 샤드는 몇 초 끊김). `packages/shared`·`Dockerfile`·lockfile 이 바뀌면 전부. AWS 권한은 OIDC 롤 `gachamind-github-deploy`(main 브랜치만). 수동 배포는 `infra/deploy.sh [all|build|push|apply] [service ...]`.
- **운영 중 배운 것(2026-09-12 첫 라이브)**:
  - core 인스턴스 타입을 바꾸면(in-place) ECS 에이전트가 "Container instance type changes are not supported" 로 등록을 거부한다. 옛 컨테이너 인스턴스를 `deregister-container-instance --force` 하고 인스턴스에서 `systemctl stop ecs; rm -rf /var/lib/ecs/data/*; systemctl start ecs` 로 다시 등록시킨다(ID 기반 placement constraint 는 그대로 맞는다).
  - Service Connect 클라이언트 태스크는 **시작 시점**에 네임스페이스에 있던 이름만 /etc/hosts 에 받는다. 서버 서비스(redis 등)가 나중에 처음 등록되면 먼저 뜬 클라이언트는 `ENOTFOUND` — 클라이언트를 `update-service --force-new-deployment` 로 한 번 재시작하면 된다. 이름이 한 번 생긴 뒤에는(태스크가 0개여도) 다시 생기지 않는 문제.
  - core 가 안 붙어 있는 동안 배포가 돌면 circuit breaker 가 core 서비스(redis/rabbitmq)를 **옛 태스크 정의로 롤백**할 수 있다. `update-service --task-definition gachamind-<svc> --force-new-deployment` 로 최신 리비전으로 되돌린다.
  - 운영 DB 스키마가 옛 `synchronize` 시절 것이면 마이그레이션이 `IF NOT EXISTS` 로 건너뛰어 컬럼이 안 맞는다(`column User.username does not exist`). 데이터가 없으면 앱 테이블(`users`, `games`, `game_players`, `user_stats`, `migrations`)을 지우고 user 를 재시작한다.
  - 전체 종료 때 managed draining 은 동작하지 않는다 — 롤링(min 100%) 서비스는 대체 태스크를 다른 인스턴스에 먼저 놓아야 옛 태스크를 내리는데 놓을 곳이 없어 `Terminating:Wait` 에서 hook 만료(1시간)까지 멈춘다. 그래서 `env.sh down` 은 lifecycle 액션을 바로 CONTINUE 로 완료해 인스턴스를 끈다. draining 이 의미 있는 건 인스턴스가 여럿 남는 스케일인뿐.
- **2026-12-06 새 구조 검증에서 배운 것**(결과: `infra/test/results/REPORT.md`):
  - postgres entrypoint 에서 `wal-g backup-list | grep -q` 를 pipefail 아래 쓰면 grep 이 먼저 끝날 때 SIGPIPE 로 "백업 없음" 판정 → 빈 DB 생성. 종료 코드로 없음/실패를 가르고, 파이프 대신 here-string. 백업 경로가 오염되면 `pg_backup_generation` 을 올린다.
  - t4g.nano(NAT)에서 `dnf install` 은 OOM 으로 죽는다 — 설치 중 스왑.
  - 태스크 메타데이터의 컨테이너 순서는 태스크마다 다르다(Service Connect 프록시가 먼저 올 수 있음). 이름 순서가 아니라 포트로 찾는다.
  - ALB 를 지운 동안엔 타깃그룹이 연결된 ECS 서비스를 갱신할 수 없다 → load_balancer 블록도 edge_enabled 를 따른다.
  - ASG 서브넷을 바꾸면 AZ 재균형으로 인스턴스가 교체되고, 그 위 gs-gateway 를 지나는 WebSocket 이 끊긴다(클라 재연결 필요). game-session 샤드는 scale-in 보호로 방이 끝날 때까지 남는다.
  - 측정값: core/AZ 장애 RTO(로그인, 데이터 포함) 94~126초, web 끊김 0초, 75초 전 데이터 생존. CPU 목표 추적은 60% 초과 후 새 샤드까지 약 5분 30초 — 예측 가능한 피크는 스케줄로 미리 늘린다.
- 접속/로그: SSH 없음. `aws ssm start-session --target <instance_id>`, 로그는 CloudWatch `/gachamind/<service>`(Service Connect 프록시 로그는 같은 그룹의 `service-connect/` 스트림).
- **검증 테스트**: `infra/test`(smoke·drill·load·snapshot). 결과는 `infra/test/results` 에 NDJSON 원시 데이터로 쌓고(`runs.ndjson` 색인 + `runs/<run_id>/events.ndjson`), `--stage` 로 인프라 단계별 비교. 스키마·DuckDB 예시는 `infra/test/README.md`. drill 은 인스턴스를 실제로 종료한다(core / AZ 장애).
- `deploy.sh` 의 이미지 목록은 앱 6개 + `postgres`(`infra/postgres` 를 빌드). `deploy.sh plan` 은 apply 와 같은 변수로 plan 만.
- 다음 단계(미정): CPU 대신 샤드당 접속 수 커스텀 지표, redis/rabbitmq 의 남은 단일 장애점(ElastiCache/Amazon MQ 또는 복제), 알람(J2). web 은 오토스케일링 안 붙임.

## 현재 상태
- matchmaking: Redis 매칭·least-conn 배정·방 목록 구현됨.
- game-session: 드로잉/채팅/정답판정/게임루프, Redis occupancy 동기화, matchmaking 콜백, 세션 쿠키 신원 확인 구현됨. 클라이언트 자동 재연결은 없음.
- user: 가입/로그인/`me`, 전적 저장(`POST /internal/games`, gameId 멱등 + `user_stats` 집계 한 트랜잭션), 프로필·전적 조회(`GET /users/{username}/profile|games`) 구현됨. 스키마는 TypeORM 마이그레이션(`synchronize: false`, 기동 시 `migrationsRun`). Baseline 마이그레이션이 기존 테이블(`users`, worker 시절의 `games`/`game_players`)을 IF NOT EXISTS 로 받아들이고, 이후 마이그레이션이 `player_count`·`user_stats`·인덱스를 더하며 기존 데이터를 백필한다. 마이그레이션은 컬럼 추가만 하고 지우거나 이름을 바꾸지 않는다(롤링 배포 중 옛 태스크와 공존).
- results-worker: `game.events` 소비 → user 내부 API 전달(멱등은 user 가 보장). DB 접속 정보 없음.
- 프로필 화면(`/profile/{아이디}`) 구현됨. 랭킹(`/leaderboard`)은 `user_stats` 를 정렬 기준별 인덱스로 읽는다(동점은 같은 등수, 전체 기간만. 주간·월간은 없음). 닉네임 변경은 없다(JWT 본문에 닉네임이 들어 있어 바꾸려면 재발급 설계가 필요).
- 공유 계약(`packages/shared`)에 이미 메시지 타입/Redis 키/이벤트 스키마의 뼈대가 있다.
