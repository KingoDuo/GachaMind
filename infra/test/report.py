#!/usr/bin/env python3
"""results/ 의 원시 데이터(NDJSON)에서 시각 보고서 results/report.html 을 만든다.

    python3 infra/test/report.py

어떤 실행을 그림에 쓸지는 아래 RUNS 에서 고른다. 데이터는 HTML 안에 JSON 으로 들어가므로
만든 파일 하나만 브라우저로 열면 된다(외부 라이브러리 없음).
"""
import datetime
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
RESULTS = os.path.join(HERE, "results")

RUNS = {
    "drills": [  # 위에서부터 그린다
        "20261206T085916Z-drill-az-final-fix1",
        "20261206T085519Z-drill-core-final-fix1",
        "20261206T092331Z-drill-core-final-fix2",
        "20261206T084030Z-drill-az-final",  # 결함 1 로 실패한 실행(남겨서 보여 준다)
    ],
    "load": "20261206T100410Z-load-final-fix3",
    "smoke": "20261206T085456Z-smoke-final-fix1",
}


def events(run_id):
    with open(os.path.join(RESULTS, "runs", run_id, "events.ndjson")) as f:
        return [json.loads(line) for line in f]


def main():
    with open(os.path.join(RESULTS, "runs.ndjson")) as f:
        runs = [json.loads(line) for line in f]
    by_id = {r["run_id"]: r for r in runs}

    drills = []
    for rid in RUNS["drills"]:
        ev = events(rid)
        fault = next(e["t_ms"] for e in ev if e["kind"] == "drill" and e["action"] in ("terminate", "kill-az"))
        probes = {}
        for e in ev:
            if e["kind"] == "probe":
                probes.setdefault(e["probe"], []).append([round((e["t_ms"] - fault) / 1000, 1), 1 if e["ok"] else 0])
        drills.append({"run_id": rid, "result": by_id[rid]["result"], "summary": by_id[rid]["summary"], "probes": probes})

    rid = RUNS["load"]
    ev = events(rid)
    start = datetime.datetime.fromisoformat(by_id[rid]["started_at"].replace("Z", "+00:00"))
    load = {
        "run_id": rid,
        "params": next(e["params"] for e in ev if e["kind"] == "run_start"),
        "scale": [[round(e["t_ms"] / 1000), e["gs_desired"], e["gs_running"], e["app_instances"]]
                  for e in ev if e["kind"] == "aws_scale" and e["gs_desired"] is not None],
        "cpu": [[round((datetime.datetime.fromisoformat(e["at"]) - start).total_seconds()), round(e["avg"], 1), round(e["max"], 1)]
                for e in ev if e["kind"] == "cw_metric"],
        "ticks": [[round(e["t_ms"] / 1000), e["connected"], e["recv"]] for e in ev if e["kind"] == "load_tick"],
        "rooms": [[round(e["t_ms"] / 1000), e["index"], e["shard"]] for e in ev if e["kind"] == "room"],
        "stopped": next(round(e["t_ms"] / 1000) for e in ev if e["kind"] == "load_stopped"),
        # 태스크별 실제 시작과 종료(초, 실행 시작 기준). 있으면 30초 조회 대신 이걸로 "실행 중 샤드 수"를 센다.
        "tasks": [],
        "tasks_source": None,
    }
    rel = lambda iso: None if not iso else round((datetime.datetime.fromisoformat(iso) - start).total_seconds())
    for e in ev:
        if e["kind"] == "gs_tasks":
            load["tasks"] = [[rel(t["started"]), rel(t["stopped"])] for t in e["tasks"] if t.get("started")]
            load["tasks_source"] = e.get("source")

    smoke = {"run_id": RUNS["smoke"], "steps": [{"name": e["name"], "ms": e["duration_ms"]} for e in events(RUNS["smoke"]) if e["kind"] == "step"]}

    data = {
        "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "runs": [{k: r.get(k) for k in ("run_id", "test", "stage", "result", "started_at", "duration_ms", "summary")} for r in runs],
        "drills": drills,
        "load": load,
        "smoke": smoke,
    }

    with open(os.path.join(HERE, "report-template.html")) as f:
        html = f.read()
    html = html.replace("/*__DATA__*/null", json.dumps(data, ensure_ascii=False, separators=(",", ":")))
    out = os.path.join(RESULTS, "report.html")
    with open(out, "w") as f:
        f.write(html)
    print(out)


if __name__ == "__main__":
    main()
