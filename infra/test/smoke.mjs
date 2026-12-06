#!/usr/bin/env node
// 스모크 테스트: 사용자가 하는 일을 봇 두 명으로 처음부터 끝까지 한 번 해 본다.
//   헬스 → 가입, 로그인 → 방 만들기 → 방 목록 → WebSocket 입장 → 채팅 → 게임 한 판(그림, 정답) → 전적, 랭킹 반영
// 실패하면 그 단계에서 멈추고 나머지는 skipped 로 남긴다. 각 단계, HTTP 요청, WS 메시지가 원시 이벤트로 기록된다.
//
// 사용법:
//   node infra/test/smoke.mjs --target https://gachamind.com --stage baseline [--snapshot]
//   node infra/test/smoke.mjs --target http://localhost:3000 --stage local
//     --snapshot   시작, 끝에 AWS 상태(EC2, ASG, ALB 타깃, ECS 서비스)를 같이 기록
//
// 주의: 실제 회원 두 명(smoke-<시각>-a/b)이 가입되고 한 판이 전적, 랭킹에 남는다.

import { snapshotAws } from "./lib/aws.mjs";
import { createRun, parseArgs } from "./lib/record.mjs";

const args = parseArgs();
const target = String(args.target ?? "http://localhost:3000").replace(/\/$/, "");
const stage = String(args.stage ?? "adhoc");
const STEP_TIMEOUT_MS = Number(args["step-timeout"] ?? 15_000);
const GAME_TIMEOUT_MS = Number(args["game-timeout"] ?? 180_000);
const RESULT_TIMEOUT_MS = Number(args["result-timeout"] ?? 60_000);

const run = createRun({ test: "smoke", stage, target, params: { snapshot: !!args.snapshot } });
const tag = run.runId.slice(0, 16).toLowerCase(); // 20261204t153012z
const metrics = {};

// ── HTTP ──
async function http(method, path, { body, cookie, label } = {}) {
  const started = performance.now();
  let status = 0;
  let json = null;
  let setCookie = [];
  let error = null;
  try {
    const res = await fetch(target + path, {
      method,
      headers: { ...(body ? { "content-type": "application/json" } : {}), ...(cookie ? { cookie } : {}) },
      body: body ? JSON.stringify(body) : undefined,
      redirect: "manual",
      signal: AbortSignal.timeout(STEP_TIMEOUT_MS),
    });
    status = res.status;
    setCookie = res.headers.getSetCookie();
    const text = await res.text();
    try {
      json = text ? JSON.parse(text) : null;
    } catch {
      json = { raw: text.slice(0, 200) };
    }
  } catch (err) {
    error = err.cause?.code ?? err.name ?? String(err);
  }
  const duration = Math.round(performance.now() - started);
  run.event("http", { method, path, label: label ?? null, status, duration_ms: duration, error });
  return { status, json, setCookie, duration, error };
}

function sessionCookie(setCookie) {
  const c = setCookie.find((v) => v.startsWith("gachamind_session="));
  return c ? c.split(";")[0] : null;
}

// ── WebSocket 봇 ──
function wsUrl(shard) {
  const u = new URL(target);
  return u.protocol === "https:" ? `wss://${u.host}/gs/${shard}` : `ws://${u.hostname}:${shard}`;
}

class Bot {
  constructor(name, cookie) {
    this.name = name;
    this.cookie = cookie;
    this.inbox = [];
    this.waiters = [];
    this.closed = null;
  }

  connect(url) {
    const started = performance.now();
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(url, { headers: this.cookie ? { cookie: this.cookie } : {} });
      this.ws = ws;
      const timer = setTimeout(() => reject(new Error(`ws open timeout ${url}`)), STEP_TIMEOUT_MS);
      ws.onopen = () => {
        clearTimeout(timer);
        const d = Math.round(performance.now() - started);
        run.event("ws_open", { client: this.name, url, duration_ms: d });
        resolve(d);
      };
      ws.onerror = (e) => {
        clearTimeout(timer);
        run.event("ws_error", { client: this.name, url, error: e.message ?? "error" });
        reject(new Error(`ws error ${url}`));
      };
      ws.onclose = (e) => {
        this.closed = { code: e.code, reason: e.reason };
        run.event("ws_close", { client: this.name, code: e.code, reason: e.reason });
        for (const w of this.waiters) w.reject(new Error(`ws closed (${e.code}) while waiting for ${w.label}`));
        this.waiters = [];
      };
      ws.onmessage = (e) => {
        const raw = typeof e.data === "string" ? e.data : String(e.data);
        const msg = JSON.parse(raw);
        const item = { msg, at: performance.now(), used: false };
        this.inbox.push(item);
        run.event("ws_recv", { client: this.name, type: msg.type, bytes: raw.length });
        for (const w of [...this.waiters]) {
          if (!item.used && w.pred(msg)) {
            item.used = true;
            this.waiters.splice(this.waiters.indexOf(w), 1);
            clearTimeout(w.timer);
            w.resolve(item);
          }
        }
      };
    });
  }

  send(msg) {
    const raw = JSON.stringify(msg);
    this.ws.send(raw);
    run.event("ws_send", { client: this.name, type: msg.type, bytes: raw.length });
  }

  /** 아직 소비하지 않은 메시지 중 조건에 맞는 첫 번째를 기다린다(이미 와 있으면 바로). */
  waitFor(pred, label, timeout = STEP_TIMEOUT_MS) {
    const found = this.inbox.find((i) => !i.used && pred(i.msg));
    if (found) {
      found.used = true;
      return Promise.resolve(found);
    }
    if (this.closed) return Promise.reject(new Error(`ws already closed while waiting for ${label}`));
    return new Promise((resolve, reject) => {
      const w = { pred, label, resolve, reject };
      w.timer = setTimeout(() => {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        reject(new Error(`${this.name}: timeout waiting for ${label}`));
      }, timeout);
      this.waiters.push(w);
    });
  }

  close() {
    try {
      this.ws?.close();
    } catch {
      // 이미 닫힘
    }
  }
}

// ── 단계 ──
const steps = [];
let failed = null;

async function step(name, fn) {
  if (failed) {
    run.event("step", { name, status: "skipped" });
    steps.push({ name, status: "skipped" });
    return undefined;
  }
  const started = performance.now();
  try {
    const detail = await fn();
    const d = Math.round(performance.now() - started);
    run.event("step", { name, status: "pass", duration_ms: d, detail: detail ?? null });
    steps.push({ name, status: "pass", duration_ms: d });
    console.log(`  ✓ ${name} (${d}ms)`);
    return detail;
  } catch (err) {
    const d = Math.round(performance.now() - started);
    failed = name;
    run.event("step", { name, status: "fail", duration_ms: d, error: err.message });
    steps.push({ name, status: "fail", duration_ms: d, error: err.message });
    console.log(`  ✗ ${name} (${d}ms): ${err.message}`);
    return undefined;
  }
}

function expect(cond, message) {
  if (!cond) throw new Error(message);
}

// ── 시나리오 ──
const users = ["a", "b"].map((k) => ({
  key: k,
  username: `smoke-${tag}-${k}`,
  password: `pw-${tag}`,
  nickname: `smoke-${k.toUpperCase()}`,
  cookie: null,
}));
let room = null;
let bots = [];
let gameEndedAt = null;

console.log(`smoke → ${target} (run ${run.runId})`);
if (args.snapshot) run.event("aws_snapshot", { phase: "start", ...(await snapshotAws()) });

await step("web health", async () => {
  const r = await http("GET", "/api/health");
  expect(r.status === 200, `status ${r.status} ${r.error ?? ""}`);
  return { ms: r.duration };
});

await step("signup x2", async () => {
  for (const u of users) {
    const r = await http("POST", "/api/auth/signup", {
      body: { username: u.username, password: u.password, nickname: u.nickname },
      label: `signup-${u.key}`,
    });
    expect(r.status === 200 || r.status === 201, `signup ${u.key}: ${r.status} ${JSON.stringify(r.json)}`);
    u.cookie = sessionCookie(r.setCookie);
    expect(u.cookie, `signup ${u.key}: 세션 쿠키 없음`);
  }
});

await step("login", async () => {
  const u = users[0];
  const r = await http("POST", "/api/auth/login", { body: { username: u.username, password: u.password }, label: "login-a" });
  expect(r.status === 200, `login: ${r.status}`);
  u.cookie = sessionCookie(r.setCookie) ?? u.cookie;
});

await step("me (세션 쿠키 → user)", async () => {
  const r = await http("GET", "/api/auth/me", { cookie: users[0].cookie });
  expect(r.status === 200 && r.json?.user?.username === users[0].username, `me: ${r.status} ${JSON.stringify(r.json)}`);
});

await step("create room (web → matchmaking)", async () => {
  const r = await http("POST", "/api/rooms", { cookie: users[0].cookie });
  expect(r.status === 200 && r.json?.roomId && r.json?.shard, `rooms POST: ${r.status} ${JSON.stringify(r.json)}`);
  room = r.json;
  return room;
});

await step("ws connect x2 (gs-gateway → shard)", async () => {
  bots = users.map((u) => new Bot(u.key, u.cookie));
  const url = wsUrl(room.shard);
  const times = [];
  for (const b of bots) times.push(await b.connect(url));
  metrics.ws_open_ms = times;
  return { url, open_ms: times };
});

await step("join room x2", async () => {
  for (const b of bots) {
    b.send({ type: "join", roomId: room.roomId, nickname: `bot-${b.name}` });
    const { msg } = await b.waitFor((m) => ["room-state", "room-full", "room-not-found"].includes(m.type), "room-state");
    expect(msg.type === "room-state", `join ${b.name}: ${msg.type}`);
    // 회원이면 닉네임은 토큰에서 온다(join 메시지의 닉네임은 무시) — 쿠키 신원 확인이 game-session 까지 닿았는지
    const me = users.find((u) => u.key === b.name);
    expect(msg.you.nickname === me.nickname, `join ${b.name}: nickname ${msg.you.nickname} (JWT 신원 확인 실패?)`);
    b.playerId = msg.you.id;
  }
});

await step("room listed (game-session → Redis → matchmaking)", async () => {
  // occupancy 는 join 직후 비동기로 반영되므로 잠깐 재시도한다.
  for (let i = 0; i < 10; i += 1) {
    const r = await http("GET", "/api/rooms", { label: "rooms-list" });
    const found = r.json?.rooms?.find((x) => x.roomId === room.roomId);
    if (found) {
      expect(found.playerCount === 2, `playerCount ${found.playerCount}`);
      return { tries: i + 1 };
    }
    await new Promise((res) => setTimeout(res, 500));
  }
  throw new Error("방 목록에 없음");
});

await step("chat relay", async () => {
  const text = `hello-${tag}`;
  const started = performance.now();
  bots[0].send({ type: "chat", text });
  await bots[1].waitFor((m) => m.type === "chat" && m.text === text, "chat");
  metrics.chat_relay_ms = Math.round(performance.now() - started);
  return { ms: metrics.chat_relay_ms };
});

await step("play full game", async () => {
  const startedAt = performance.now();
  bots[0].send({ type: "start-game" });
  const { msg: gs } = await bots[0].waitFor((m) => m.type === "game-started", "game-started");
  await bots[1].waitFor((m) => m.type === "game-started", "game-started");
  const rounds = [];

  for (;;) {
    const next = await bots[0].waitFor((m) => m.type === "round-started" || m.type === "game-ended", "round-started|game-ended", GAME_TIMEOUT_MS);
    if (next.msg.type === "game-ended") {
      gameEndedAt = Date.now();
      await bots[1].waitFor((m) => m.type === "game-ended", "game-ended");
      break;
    }
    const r = next.msg;
    const other = await bots[1].waitFor((m) => m.type === "round-started" && m.round === r.round, `round-started ${r.round}`);
    const drawerBot = bots.find((b) => b.playerId === r.drawerId);
    const guesserBot = bots.find((b) => b !== drawerBot);
    const word = drawerBot === bots[0] ? r.word : other.msg.word;
    expect(word, `round ${r.round}: 출제자에게 제시어가 안 옴`);

    const t = performance.now();
    drawerBot.send({ type: "draw", stroke: { points: [{ x: 0.1, y: 0.1 }, { x: 0.5, y: 0.5 }], color: "#000000", width: 4 } });
    await guesserBot.waitFor((m) => m.type === "draw", "draw");
    const drawMs = Math.round(performance.now() - t);

    const g = performance.now();
    guesserBot.send({ type: "chat", text: word });
    await guesserBot.waitFor((m) => m.type === "correct-answer", "correct-answer");
    const answerMs = Math.round(performance.now() - g);
    await guesserBot.waitFor((m) => m.type === "round-ended" && m.round === r.round, "round-ended");
    run.event("round", { round: r.round, total: r.totalRounds, draw_relay_ms: drawMs, answer_ack_ms: answerMs });
    rounds.push({ round: r.round, draw_relay_ms: drawMs, answer_ack_ms: answerMs });
  }
  metrics.game_ms = Math.round(performance.now() - startedAt);
  metrics.rounds = rounds;
  expect(rounds.length === gs.totalRounds, `rounds ${rounds.length}/${gs.totalRounds}`);
  return { total_rounds: gs.totalRounds, ms: metrics.game_ms, rounds };
});

for (const b of bots) b.close();

await step("result persisted (game-session → MQ → worker → user)", async () => {
  // 게임 종료 이벤트가 비동기로 흘러가 전적이 생길 때까지 걸린 시간 = 결과 파이프라인 지연
  const deadline = Date.now() + RESULT_TIMEOUT_MS;
  let tries = 0;
  while (Date.now() < deadline) {
    tries += 1;
    const r = await http("GET", `/api/profiles/${encodeURIComponent(users[0].username)}`, { label: "profile-poll" });
    if (r.status === 200 && r.json?.stats?.gamesPlayed >= 1) {
      metrics.result_pipeline_ms = Date.now() - gameEndedAt;
      return { ms: metrics.result_pipeline_ms, tries, stats: r.json.stats };
    }
    await new Promise((res) => setTimeout(res, 500));
  }
  throw new Error(`${RESULT_TIMEOUT_MS}ms 안에 전적이 반영되지 않음`);
});

await step("game history", async () => {
  const r = await http("GET", `/api/profiles/${encodeURIComponent(users[1].username)}/games`);
  expect(r.status === 200 && r.json?.games?.[0]?.playerCount === 2, `games: ${r.status} ${JSON.stringify(r.json)}`);
});

await step("leaderboard", async () => {
  const r = await http("GET", "/api/leaderboard");
  expect(r.status === 200 && Array.isArray(r.json?.entries), `leaderboard: ${r.status}`);
  const me = await http("GET", `/api/leaderboard/${encodeURIComponent(users[0].username)}`);
  expect(me.status === 200 && me.json?.entry, `leaderboard rank: ${me.status} ${JSON.stringify(me.json)}`);
  return { rank: me.json.entry.rank };
});

if (args.snapshot) run.event("aws_snapshot", { phase: "end", ...(await snapshotAws()) });

const passed = steps.filter((s) => s.status === "pass").length;
const summary = {
  steps_total: steps.length,
  steps_passed: passed,
  failed_step: failed,
  room_id: room?.roomId ?? null,
  shard: room?.shard ?? null,
  ...metrics,
};
run.finish(failed ? "fail" : "pass", summary);
console.log(`${failed ? "FAIL" : "PASS"} ${passed}/${steps.length} → ${run.dir}`);
process.exit(failed ? 1 : 0);
