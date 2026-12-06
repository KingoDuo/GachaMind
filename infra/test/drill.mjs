#!/usr/bin/env node
// 장애 시연(요구사항 A2, B2, C2): 일부러 장애를 내고 서비스가 얼마나 끊겼는지(RTO), 데이터를 얼마나 잃었는지(RPO)를 잰다.
// ⚠️ AWS 인스턴스를 실제로 종료한다. 켜져 있는 환경(env.sh up)에서만.
//
//   node infra/test/drill.mjs --target https://gachamind.com --stage final --scenario core
//   node infra/test/drill.mjs --target https://gachamind.com --stage final --scenario az
//
// 시나리오
//   core  core 인스턴스(redis/rabbitmq/postgres)를 강제 종료 → ASG 가 새로 띄우고 postgres 가 S3 에서 복구
//   az    core 가 있는 AZ 를 통째로 잃은 상황을 흉내 낸다: 두 ASG 에서 그 AZ 서브넷을 빼고, 그 AZ 의 app, core
//         인스턴스를 전부 종료하고, 그 AZ 의 NAT 도 정지. 끝나면 서브넷, NAT 를 원래대로 돌린다(--no-restore 로 생략).
//
// 측정
//   probe   1초마다 네 경로를 찌른다: web(/api/health), 매칭(/api/rooms: matchmaking+redis)
//           회원(/api/leaderboard: user+postgres), 로그인(기존 회원으로 실제 로그인 = 데이터까지 돌아왔는지)
//           복구 판정(RTO)은 "로그인" 기준이다. leaderboard 는 빈 DB 에서도 200 일 수 있어 데이터 복구를 보장하지 못한다
//           (2026-12-06 AZ 시연에서 빈 DB 를 복구로 오판했다).
//   회원    장애 75초 전에 가입한 기존 회원과 장애 직전에 가입한 회원. 복구 후 로그인이 되는지로 데이터 손실을 본다.
//           old 는 반드시 살아야 하고(아카이브 주기 60초 경과), new 는 잃을 수 있다(B2: ≤60초 손실 허용).
//   요약    경로별 실패 probe 수와 최장 연속 실패(초), 로그인 복구 시간(RTO), 두 회원의 생존 여부, core AZ 이동

import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { snapshotAws } from "./lib/aws.mjs";
import { createRun, parseArgs } from "./lib/record.mjs";

const sh = promisify(execFile);
const args = parseArgs();
const target = String(args.target ?? "https://gachamind.com").replace(/\/$/, "");
const scenario = String(args.scenario ?? "core");
const restore = !args["no-restore"];
const REGION = process.env.AWS_REGION ?? "ap-northeast-2";
const RECOVERY_TIMEOUT_MS = Number(args["recovery-timeout"] ?? 20 * 60_000);
const STABLE_SECONDS = 10; // 회원 경로가 이만큼 연속 성공하면 복구로 본다

if (!["core", "az"].includes(scenario)) throw new Error(`unknown scenario ${scenario}`);
const run = createRun({ test: `drill-${scenario}`, stage: String(args.stage ?? "adhoc"), target, params: { scenario, restore } });
const log = (m) => console.log(`  [${Math.round(run.elapsed() / 1000)}s] ${m}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function aws(...a) {
  const { stdout } = await sh("aws", [...a, "--region", REGION, "--output", "json"], { maxBuffer: 16 << 20 });
  return stdout.trim() ? JSON.parse(stdout) : null;
}

// ── probe ──
const PROBES = { web: "/api/health", match: "/api/rooms", member: "/api/leaderboard" };
const probeLog = { web: [], match: [], member: [], login: [] }; // { t, ok }
let probing = true;
async function probeLoop(name, path, init = {}) {
  while (probing) {
    const started = performance.now();
    let status = 0;
    let error = null;
    try {
      const res = await fetch(target + path, { ...init, signal: AbortSignal.timeout(3000) });
      status = res.status;
      await res.arrayBuffer();
    } catch (err) {
      error = err.cause?.code ?? err.name;
    }
    const ok = status === 200;
    probeLog[name].push({ t: run.elapsed(), ok });
    run.event("probe", { probe: name, path, status, ok, duration_ms: Math.round(performance.now() - started), error });
    await sleep(Math.max(0, 1000 - (performance.now() - started)));
  }
}

// ── 확인용 회원(기존 회원, 직전 가입 회원) ──
async function signup(username) {
  const res = await fetch(`${target}/api/auth/signup`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ username, password: "drill-pw", nickname: "drill" }),
    signal: AbortSignal.timeout(5000),
  });
  run.event("canary", { action: "signup", username, status: res.status });
  if (!res.ok) throw new Error(`canary signup ${username}: ${res.status}`);
}
async function canLogin(username) {
  try {
    const res = await fetch(`${target}/api/auth/login`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ username, password: "drill-pw" }),
      signal: AbortSignal.timeout(5000),
    });
    run.event("canary", { action: "login", username, status: res.status });
    return res.status === 200;
  } catch (err) {
    run.event("canary", { action: "login", username, status: 0, error: err.message });
    return false;
  }
}

// ── AWS 대상 ──
async function asg(name) {
  return (await aws("autoscaling", "describe-auto-scaling-groups", "--auto-scaling-group-names", name)).AutoScalingGroups[0];
}
async function instanceAz(id) {
  const r = await aws("ec2", "describe-instances", "--instance-ids", id);
  return r.Reservations[0].Instances[0].Placement.AvailabilityZone;
}
async function subnetsOf(ids) {
  const r = await aws("ec2", "describe-subnets", "--subnet-ids", ...ids);
  return r.Subnets.map((s) => ({ id: s.SubnetId, az: s.AvailabilityZone }));
}

// ── 실행 ──
const tag = run.runId.slice(0, 16).toLowerCase();
const oldUser = `drill-${tag}-old`;
const newUser = `drill-${tag}-new`;
console.log(`drill ${scenario} → ${target} (run ${run.runId})`);
run.event("aws_snapshot", { phase: "start", ...(await snapshotAws()) });

const coreBefore = (await asg("gachamind-core")).Instances.find((i) => i.LifecycleState === "InService");
if (!coreBefore) throw new Error("InService core 인스턴스가 없다 — env.sh up 이 끝났는지 확인");
const coreAzBefore = coreBefore.AvailabilityZone;
log(`core ${coreBefore.InstanceId} in ${coreAzBefore}`);

const probes = Object.entries(PROBES).map(([n, p]) => probeLoop(n, p));

await signup(oldUser);
probes.push(probeLoop("login", "/api/auth/login", {
  method: "POST",
  headers: { "content-type": "application/json" },
  body: JSON.stringify({ username: oldUser, password: "drill-pw" }),
}));
log(`기존 회원 ${oldUser} 가입. WAL 아카이브 주기(60초)가 지나도록 75초 대기`);
await sleep(75_000);
await signup(newUser);
log(`직전 가입 회원 ${newUser} 가입 직후 장애 주입`);

const faultAt = run.elapsed();
let restoreSteps = [];
if (scenario === "core") {
  await aws("autoscaling", "terminate-instance-in-auto-scaling-group", "--instance-id", coreBefore.InstanceId,
    "--no-should-decrement-desired-capacity");
  run.event("drill", { action: "terminate", instance: coreBefore.InstanceId, az: coreAzBefore });
  log(`core ${coreBefore.InstanceId} 종료`);
} else {
  const deadAz = coreAzBefore;
  for (const name of ["gachamind-core", "gachamind-app"]) {
    const g = await asg(name);
    const subs = await subnetsOf(g.VPCZoneIdentifier.split(","));
    const keep = subs.filter((s) => s.az !== deadAz).map((s) => s.id);
    await aws("autoscaling", "update-auto-scaling-group", "--auto-scaling-group-name", name, "--vpc-zone-identifier", keep.join(","));
    restoreSteps.push({ name, subnets: g.VPCZoneIdentifier });
    run.event("drill", { action: "remove-az-from-asg", asg: name, az: deadAz, kept: keep });
  }
  const victims = [];
  for (const name of ["gachamind-core", "gachamind-app"]) {
    for (const i of (await asg(name)).Instances) {
      if (i.AvailabilityZone === deadAz && i.LifecycleState === "InService") victims.push(i.InstanceId);
    }
  }
  const nats = await aws("ec2", "describe-instances", "--filters", "Name=tag:Name,Values=gachamind-nat-*",
    "Name=availability-zone,Values=" + deadAz, "Name=instance-state-name,Values=running");
  const natIds = nats.Reservations.flatMap((r) => r.Instances.map((i) => i.InstanceId));
  for (const id of victims) {
    await aws("autoscaling", "terminate-instance-in-auto-scaling-group", "--instance-id", id, "--no-should-decrement-desired-capacity");
  }
  if (natIds.length) await aws("ec2", "stop-instances", "--instance-ids", ...natIds);
  restoreSteps.push({ nat: natIds });
  run.event("drill", { action: "kill-az", az: deadAz, instances: victims, nat: natIds });
  log(`AZ ${deadAz} 장애: 인스턴스 ${victims.join(",")} 종료, NAT ${natIds.join(",")} 정지`);
}
run.event("aws_snapshot", { phase: "after-fault", ...(await snapshotAws()) });

// 로그인(데이터 포함)이 STABLE_SECONDS 연속 성공할 때까지
let recoveredAt = null;
const deadline = Date.now() + RECOVERY_TIMEOUT_MS;
let lastReport = 0;
while (Date.now() < deadline) {
  await sleep(1000);
  const tail = probeLog.login.filter((p) => p.t > faultAt).slice(-STABLE_SECONDS);
  const sawFailure = probeLog.login.some((p) => p.t > faultAt && !p.ok);
  if (tail.length === STABLE_SECONDS && tail.every((p) => p.ok) && (sawFailure || run.elapsed() - faultAt > 120_000)) {
    recoveredAt = tail[0].t;
    break;
  }
  if (run.elapsed() - lastReport > 30_000) {
    lastReport = run.elapsed();
    const last = (n) => (probeLog[n].at(-1)?.ok ? "ok" : "FAIL");
    log(`web=${last("web")} match=${last("match")} member=${last("member")} login=${last("login")}`);
  }
}
log(recoveredAt ? `로그인(데이터 포함) 복구` : `복구 시간 초과`);
await sleep(5000);
probing = false;
await Promise.all(probes);

const oldOk = await canLogin(oldUser);
const newOk = await canLogin(newUser);
const coreAfter = (await asg("gachamind-core")).Instances.find((i) => i.LifecycleState === "InService");
const coreAzAfter = coreAfter ? coreAfter.AvailabilityZone : null;
log(`기존 회원 ${oldOk ? "생존" : "유실"}, 직전 가입 회원 ${newOk ? "생존" : "유실"}, core ${coreAzBefore} → ${coreAzAfter}`);
run.event("aws_snapshot", { phase: "recovered", ...(await snapshotAws()) });

if (scenario === "az" && restore) {
  for (const s of restoreSteps) {
    if (s.name) await aws("autoscaling", "update-auto-scaling-group", "--auto-scaling-group-name", s.name, "--vpc-zone-identifier", s.subnets);
    if (s.nat?.length) await aws("ec2", "start-instances", "--instance-ids", ...s.nat);
  }
  run.event("drill", { action: "restore", steps: restoreSteps });
  log("ASG 서브넷, NAT 원상 복구");
}

function outage(name) {
  const after = probeLog[name].filter((p) => p.t >= faultAt);
  let longest = 0;
  let cur = 0;
  for (const p of after) {
    cur = p.ok ? 0 : cur + 1;
    longest = Math.max(longest, cur);
  }
  return { probes: after.length, failed: after.filter((p) => !p.ok).length, longest_gap_s: longest };
}

const summary = {
  scenario,
  core_az_before: coreAzBefore,
  core_az_after: coreAzAfter,
  rto_login_s: recoveredAt ? Math.round((recoveredAt - faultAt) / 1000) : null,
  web: outage("web"),
  match: outage("match"),
  member: outage("member"),
  login: outage("login"),
  canary_old_survived: oldOk,
  canary_new_survived: newOk,
};
// 통과 조건: 복구됨(C2: 30분 이내) + 75초 전 데이터 생존(B2). az 시나리오는 web 이 거의 안 끊겨야 한다(A2).
const pass =
  recoveredAt !== null &&
  summary.rto_login_s <= 30 * 60 &&
  oldOk &&
  (scenario !== "az" || summary.web.longest_gap_s <= 30);
run.finish(pass ? "pass" : "fail", summary);
console.log(JSON.stringify(summary, null, 2));
console.log(`${pass ? "PASS" : "FAIL"} → ${run.dir}`);
process.exit(pass ? 0 : 1);
