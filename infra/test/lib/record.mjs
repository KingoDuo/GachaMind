// 테스트 실행(run) 하나의 원시 기록을 남긴다. 모든 테스트(smoke/drill/load)가 이 모양을 공유한다.
//
//   results/runs/<run_id>/meta.json      실행 조건(무엇을, 어디에, 어느 커밋으로) + 끝난 뒤 결과 요약
//   results/runs/<run_id>/events.ndjson  한 줄에 이벤트 하나. 공통 필드 run_id, seq, ts, t_ms, kind + kind 별 필드
//   results/runs.ndjson                  실행마다 한 줄씩 쌓이는 색인(요약). 여러 실행을 비교할 때 여기서 시작한다.
//
// NDJSON 이라 append 만 하고(중간에 죽어도 그때까지는 남는다), DuckDB, pandas, jq 가 그대로 읽는다(README.md).

import { execFileSync } from "node:child_process";
import { appendFileSync, mkdirSync, writeFileSync } from "node:fs";
import { hostname } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

// 스크립트 자체를 고칠 때의 시험 실행은 RESULTS_DIR 을 바꿔 결과 저장소를 더럽히지 않는다.
export const RESULTS_DIR = process.env.RESULTS_DIR ?? join(dirname(fileURLToPath(import.meta.url)), "..", "results");

function git(...args) {
  try {
    return execFileSync("git", args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return null;
  }
}

function compactUtc(d) {
  return d.toISOString().replace(/[-:]/g, "").replace(/\.\d+Z$/, "Z");
}

/**
 * @param {{ test: string, stage: string, target: string, params?: object }} opts
 *   test   테스트 종류(smoke | drill | load …)
 *   stage  어느 인프라 단계에서 돌렸나(baseline, step1-network …). 단계 간 비교의 축이다.
 *   target 대상 URL
 */
export function createRun({ test, stage, target, params = {} }) {
  const startedAt = new Date();
  const runId = `${compactUtc(startedAt)}-${test}-${stage}`;
  const dir = join(RESULTS_DIR, "runs", runId);
  mkdirSync(dir, { recursive: true });
  const eventsPath = join(dir, "events.ndjson");
  const t0 = performance.now();
  let seq = 0;

  const meta = {
    run_id: runId,
    test,
    stage,
    target,
    params,
    started_at: startedAt.toISOString(),
    ended_at: null,
    duration_ms: null,
    result: "running",
    summary: null,
    git: {
      sha: git("rev-parse", "HEAD"),
      branch: git("rev-parse", "--abbrev-ref", "HEAD"),
      dirty: git("status", "--porcelain") ? true : false,
    },
    runner: { host: hostname(), node: process.version, platform: process.platform },
  };
  const writeMeta = () => writeFileSync(join(dir, "meta.json"), JSON.stringify(meta, null, 2) + "\n");
  writeMeta();

  /** 이벤트 한 줄. kind 별 필드는 README.md 의 스키마 표 참고. */
  function event(kind, data = {}) {
    seq += 1;
    const line = {
      run_id: runId,
      seq,
      ts: new Date().toISOString(),
      t_ms: Math.round(performance.now() - t0),
      kind,
      ...data,
    };
    appendFileSync(eventsPath, JSON.stringify(line) + "\n");
    return line;
  }

  /** 실행을 끝낸다. result 는 pass | fail | error. summary 는 테스트별 핵심 숫자. */
  function finish(result, summary = {}) {
    const endedAt = new Date();
    meta.ended_at = endedAt.toISOString();
    meta.duration_ms = endedAt - startedAt;
    meta.result = result;
    meta.summary = summary;
    writeMeta();
    event("run_end", { result, summary });
    appendFileSync(
      join(RESULTS_DIR, "runs.ndjson"),
      JSON.stringify({
        run_id: runId,
        test,
        stage,
        target,
        started_at: meta.started_at,
        ended_at: meta.ended_at,
        duration_ms: meta.duration_ms,
        result,
        git_sha: meta.git.sha,
        git_dirty: meta.git.dirty,
        summary,
      }) + "\n",
    );
  }

  event("run_start", { test, stage, target, params });
  return { runId, dir, event, finish, elapsed: () => Math.round(performance.now() - t0) };
}

/** 명령줄 --key value / --flag 를 객체로. */
export function parseArgs(argv = process.argv.slice(2)) {
  const out = {};
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i];
    if (!a.startsWith("--")) continue;
    const key = a.slice(2);
    const next = argv[i + 1];
    if (next === undefined || next.startsWith("--")) out[key] = true;
    else {
      out[key] = next;
      i += 1;
    }
  }
  return out;
}
