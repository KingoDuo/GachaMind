#!/usr/bin/env node
// AWS 상태만 한 번 떠서 기록한다(테스트 없이). 인프라 단계를 바꾸기 전후 모양을 남길 때.
//   node infra/test/snapshot.mjs --stage step1-network

import { snapshotAws } from "./lib/aws.mjs";
import { createRun, parseArgs } from "./lib/record.mjs";

const args = parseArgs();
const run = createRun({ test: "snapshot", stage: String(args.stage ?? "adhoc"), target: "aws" });
const snap = await snapshotAws();
run.event("aws_snapshot", { phase: "point", ...snap });
run.finish("pass", {
  ec2: snap.ec2.length,
  azs: [...new Set(snap.ec2.filter((i) => i.state === "running").map((i) => i.az))],
  lb: snap.lb ? snap.lb.state : null,
  services_running: snap.services.reduce((n, s) => n + s.running, 0),
});
console.log(run.dir);
