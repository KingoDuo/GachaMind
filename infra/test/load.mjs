#!/usr/bin/env node
// 부하 테스트(요구사항 E2): 게스트 봇으로 방 여러 개를 채우고 출제자가 계속 그림을 그리게 해서
// game-session CPU 를 올린다. 그동안 game-session 태스크 수와 app 인스턴스 수가 어떻게 따라오는지(스케일아웃) 기록한다.
//
//   node infra/test/load.mjs --target https://gachamind.com --stage final --rooms 20 --bots 8 --rate 30 --minutes 12
//     --rooms    방 수
//     --bots     방당 봇 수(정원 이하)
//     --rate     출제자가 초당 보내는 stroke 수(그림 좌표 팬아웃이 CPU 를 쓴다)
//     --points   stroke 하나의 점 개수(기본 16)
//     --minutes  부하 유지 시간. 끝나면 봇을 전부 끊고 --cooldown 분 동안 스케일인을 더 지켜본다(기본 0)
//     --ramp-minutes  방을 한꺼번에 만들지 않고 이 시간에 걸쳐 고르게 만든다(기본 0 = 한꺼번에).
//                방은 만들어진 샤드에 계속 있으므로, 스케일아웃으로 생긴 새 샤드가 새 방을 받는지 보려면 천천히 만들어야 한다.
//
// 기록(events.ndjson):
//   load_tick   10초마다 봇 연결 수, 보낸/받은 메시지 수, 오류 수(그 10초 동안)
//   aws_scale   30초마다 game-session desired/running, app ASG desired/인스턴스 수, 샤드별 접속 수(session:* 는 못 보니 ECS 기준)
//   cw_metric   끝에 CloudWatch 의 game-session CPU(1분 평균)를 구간 전체로 받아 남긴다
// 게임 규칙: 정답을 맞히지 않으므로 라운드는 60초씩 끝까지 간다. 게임이 끝나면 다시 시작한다.

import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { createRun, parseArgs } from "./lib/record.mjs";
import { snapshotAws } from "./lib/aws.mjs";

const sh = promisify(execFile);
const args = parseArgs();
const target = String(args.target ?? "http://localhost:3000").replace(/\/$/, "");
const ROOMS = Number(args.rooms ?? 10);
const BOTS = Number(args.bots ?? 8);
const RATE = Number(args.rate ?? 20);
const POINTS = Number(args.points ?? 16);
const MINUTES = Number(args.minutes ?? 10);
const COOLDOWN = Number(args.cooldown ?? 0);
const RAMP_MINUTES = Number(args["ramp-minutes"] ?? 0);
const REGION = process.env.AWS_REGION ?? "ap-northeast-2";
const onAws = target.startsWith("https://");

const run = createRun({
  test: "load",
  stage: String(args.stage ?? "adhoc"),
  target,
  params: { rooms: ROOMS, bots: BOTS, rate: RATE, points: POINTS, minutes: MINUTES, cooldown: COOLDOWN, ramp_minutes: RAMP_MINUTES },
});

const counters = { sent: 0, recv: 0, errors: 0, closed: 0 };
const sockets = new Set();
let stopping = false;

function wsUrl(shard) {
  const u = new URL(target);
  return u.protocol === "https:" ? `wss://${u.host}/gs/${shard}` : `ws://${u.hostname}:${shard}`;
}

function stroke() {
  const pts = [];
  let x = Math.random();
  let y = Math.random();
  for (let i = 0; i < POINTS; i += 1) {
    x = Math.min(1, Math.max(0, x + (Math.random() - 0.5) * 0.05));
    y = Math.min(1, Math.max(0, y + (Math.random() - 0.5) * 0.05));
    pts.push({ x: +x.toFixed(4), y: +y.toFixed(4) });
  }
  return { points: pts, color: "#222222", width: 3 };
}

/** 봇 하나. 방에 들어가 있다가 자기가 출제자인 동안 RATE 로 그림을 보낸다. 첫 봇은 게임을 시작하고, 끝나면 다시 시작한다. */
function startBot(room, idx) {
  return new Promise((resolve) => {
    const ws = new WebSocket(wsUrl(room.shard));
    sockets.add(ws);
    let me = null;
    let drawTimer = null;
    const send = (m) => {
      if (ws.readyState !== WebSocket.OPEN) return;
      ws.send(JSON.stringify(m));
      counters.sent += 1;
    };
    const stopDrawing = () => {
      clearInterval(drawTimer);
      drawTimer = null;
    };
    ws.onopen = () => {
      send({ type: "join", roomId: room.roomId, nickname: `load-${room.roomId}-${idx}` });
      resolve(true);
    };
    ws.onerror = () => {
      counters.errors += 1;
      resolve(false);
    };
    ws.onclose = () => {
      stopDrawing();
      counters.closed += 1;
      sockets.delete(ws);
    };
    ws.onmessage = (e) => {
      counters.recv += 1;
      const m = JSON.parse(e.data);
      if (m.type === "room-state") me = m.you.id;
      // 방장 역할(idx 0): 인원이 다 차면 시작, 끝나면 다시 시작
      if (idx === 0 && !stopping) {
        if (m.type === "player-joined" && m.playerCount >= BOTS) send({ type: "start-game" });
        if (m.type === "game-ended") setTimeout(() => send({ type: "start-game" }), 1000);
      }
      if (m.type === "round-started") {
        stopDrawing();
        if (m.drawerId === me) drawTimer = setInterval(() => send({ type: "draw", stroke: stroke() }), 1000 / RATE);
      }
      if (m.type === "round-ended" || m.type === "game-ended") stopDrawing();
    };
  });
}

async function createRoom() {
  const res = await fetch(`${target}/api/rooms`, { method: "POST", signal: AbortSignal.timeout(10_000) });
  if (!res.ok) throw new Error(`POST /api/rooms ${res.status}`);
  return res.json();
}

// ── AWS 관찰 ──
async function awsJson(...a) {
  try {
    const { stdout } = await sh("aws", [...a, "--region", REGION, "--output", "json"]);
    return JSON.parse(stdout);
  } catch {
    return null;
  }
}

async function gsTasks() {
  const ids = [];
  for (const status of ["RUNNING", "STOPPED"]) {
    const r = await awsJson("ecs", "list-tasks", "--cluster", "gachamind", "--service-name", "game-session", "--desired-status", status);
    ids.push(...(r?.taskArns ?? []));
  }
  const out = [];
  for (let i = 0; i < ids.length; i += 100) {
    const d = await awsJson("ecs", "describe-tasks", "--cluster", "gachamind", "--tasks", ...ids.slice(i, i + 100));
    for (const t of d?.tasks ?? []) out.push({ task: t.taskArn.split("/").pop(), created: t.createdAt ?? null, started: t.startedAt ?? null, stopped: t.stoppedAt ?? null, stop_code: t.stopCode ?? null, az: t.availabilityZone ?? null });
  }
  return out;
}

async function scaleTick() {
  const [svc, asg] = await Promise.all([
    awsJson("ecs", "describe-services", "--cluster", "gachamind", "--services", "game-session"),
    awsJson("autoscaling", "describe-auto-scaling-groups", "--auto-scaling-group-names", "gachamind-app"),
  ]);
  const s = svc?.services?.[0];
  const g = asg?.AutoScalingGroups?.[0];
  run.event("aws_scale", {
    gs_desired: s?.desiredCount ?? null,
    gs_running: s?.runningCount ?? null,
    gs_pending: s?.pendingCount ?? null,
    app_desired: g?.DesiredCapacity ?? null,
    app_instances: g ? g.Instances.filter((i) => i.LifecycleState === "InService").length : null,
    app_warm: g ? g.Instances.filter((i) => i.LifecycleState.startsWith("Warmed")).length : null,
  });
}

// ── 실행 ──
console.log(`load → ${target}  rooms=${ROOMS} bots=${BOTS} rate=${RATE}/s points=${POINTS} for ${MINUTES}m (run ${run.runId})`);
if (onAws) run.event("aws_snapshot", { phase: "start", ...(await snapshotAws()) });
const startedAt = new Date();

let last = { ...counters };
const tick = setInterval(() => {
  const d = Object.fromEntries(Object.keys(counters).map((k) => [k, counters[k] - last[k]]));
  last = { ...counters };
  run.event("load_tick", { connected: sockets.size, sent: d.sent, recv: d.recv, errors: d.errors, closed: d.closed });
  console.log(`  t=${Math.round(run.elapsed() / 1000)}s connected=${sockets.size} sent/10s=${d.sent} recv/10s=${d.recv} err=${d.errors}`);
}, 10_000);
const scaler = onAws ? setInterval(scaleTick, 30_000) : null;
if (onAws) await scaleTick();

const rooms = [];
const loadStartedAt = Date.now();
const rampGapMs = ROOMS > 1 ? (RAMP_MINUTES * 60_000) / (ROOMS - 1) : 0;
for (let r = 0; r < ROOMS; r += 1) {
  if (r > 0 && rampGapMs > 0) await new Promise((res) => setTimeout(res, Math.max(0, loadStartedAt + r * rampGapMs - Date.now())));
  try {
    const room = await createRoom();
    rooms.push(room);
    run.event("room", { room_id: room.roomId, shard: room.shard, index: r });
    for (let b = 0; b < BOTS; b += 1) await startBot(room, b);
  } catch (err) {
    counters.errors += 1;
    run.event("room_error", { error: err.message });
  }
}
run.event("ramp_done", { rooms: rooms.length, connected: sockets.size });
console.log(`  ramp done: ${rooms.length} rooms, ${sockets.size} sockets on shards ${[...new Set(rooms.map((r) => r.shard))].join(",")}`);

// 부하 유지 시간은 첫 방을 만든 시점부터 센다(램프 시간 포함).
await new Promise((res) => setTimeout(res, Math.max(0, loadStartedAt + MINUTES * 60_000 - Date.now())));
stopping = true;
for (const ws of sockets) ws.close();
run.event("load_stopped", {});
if (COOLDOWN > 0) {
  console.log(`  load stopped, watching scale-in for ${COOLDOWN}m`);
  await new Promise((res) => setTimeout(res, COOLDOWN * 60_000));
}
clearInterval(tick);
if (scaler) clearInterval(scaler);

// CloudWatch: game-session 서비스 평균 CPU(1분) — 구간 전체
if (onAws) {
  const cw = await awsJson("cloudwatch", "get-metric-statistics", "--namespace", "AWS/ECS", "--metric-name", "CPUUtilization",
    "--dimensions", "Name=ClusterName,Value=gachamind", "Name=ServiceName,Value=game-session",
    "--start-time", startedAt.toISOString(), "--end-time", new Date().toISOString(),
    "--period", "60", "--statistics", "Average", "Maximum");
  for (const p of (cw?.Datapoints ?? []).sort((a, b) => a.Timestamp.localeCompare(b.Timestamp))) {
    run.event("cw_metric", { metric: "game-session.CPUUtilization", at: p.Timestamp, avg: p.Average, max: p.Maximum });
  }
  await scaleTick();
  // game-session 태스크별 실제 생성, 시작, 종료 시각. 30초 조회(aws_scale)보다 정확한 "샤드가 언제 떴나"의 근거.
  // ECS 는 멈춘 태스크를 약 1시간만 보여 주므로 테스트가 끝나자마자 남긴다.
  run.event("gs_tasks", { source: "ecs", tasks: await gsTasks() });
  run.event("aws_snapshot", { phase: "end", ...(await snapshotAws()) });
}

const shards = [...new Set(rooms.map((r) => r.shard))];
run.finish(rooms.length === ROOMS ? "pass" : "fail", {
  rooms: rooms.length,
  shards,
  sent: counters.sent,
  recv: counters.recv,
  errors: counters.errors,
});
console.log(`done → ${run.dir}`);
process.exit(0);
