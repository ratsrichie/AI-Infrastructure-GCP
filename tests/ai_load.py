#!/usr/bin/env python3
"""AI load test: concurrent users asking RAG questions through the load balancer.

Runs the AI endpoint at 1, 5 and 10 concurrent users (configurable) and records, per level:
  - latency p50 / p95 (seconds, successful requests, one attempt)
  - tokens per second and time to first token (as reported by the app in each answer)
  - error rate and throughput (successful requests per second)
Then writes a log, a CSV of every request, a JSON summary and an SVG chart to tests/results/,
prints a pass/fail line per level and a short bottleneck analysis.

Run on the VM (needs only the Python standard library):
    python3 tests/ai_load.py
    python3 tests/ai_load.py --users 1,5,10 --requests-per-user 4 --note "built with Claude"

PASS CRITERIA (per level; thresholds are arguments, justified in docs/memory-sizing.md and the report):
  - error rate <= --max-error-rate (default 5%). An error is any answer that is not HTTP 200 with
    a non-empty "answer" field. HTTP 429 from the rate limiter is NOT an error here: the request
    is retried after the Retry-After delay and counted separately (the rate limit has its own test).
  - p95 latency <= --max-p95 seconds (default 60). CPU inference of a 1.5B model takes several
    seconds per answer and queues when more users than replicas ask at once; 60 s is the longest
    wait a person would tolerate, and is well under the 300 s Nginx read timeout.
Exit code: 0 all levels pass, 1 any level fails.
"""
import argparse
import csv
import json
import math
import statistics
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_QUESTIONS = [
    "How many calories are in the Dill Pickle Spears?",
    "What vegetarian options does The Fuse have?",
    "Which items are gluten free?",
    "What is the price of the all-you-can-eat buffet?",
    "Does the dining hall serve any soup?",
    "What are some high protein items on the menu?",
]


def pct(values, p):
    """Nearest-rank percentile; None for an empty list."""
    if not values:
        return None
    s = sorted(values)
    k = max(0, min(len(s) - 1, math.ceil(p / 100 * len(s)) - 1))
    return s[k]


def ask(url, question, timeout):
    """One POST. Returns (status, latency, parsed_json_or_None, error_text)."""
    body = json.dumps({"question": question}).encode()
    req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            lat = time.time() - t0
            try:
                return r.status, lat, json.loads(raw), ""
            except ValueError:
                return r.status, lat, None, "response was not JSON"
    except urllib.error.HTTPError as e:
        return e.code, time.time() - t0, None, f"HTTP {e.code}"
    except Exception as e:  # timeout, connection refused, reset
        return 0, time.time() - t0, None, type(e).__name__


def user_loop(idx, url, n_requests, questions, timeout, max_429_retries, sink, lock):
    for i in range(n_requests):
        q = questions[(idx + i) % len(questions)]
        retries = 0
        while True:
            status, lat, data, err = ask(url, q, timeout)
            if status == 429 and retries < max_429_retries:
                retries += 1
                time.sleep(1.0)  # Retry-After is 1 s in nginx.conf
                continue
            break
        ok = status == 200 and bool(data) and bool(str(data.get("answer", "")).strip())
        rec = {
            "user": idx, "question": q, "status": status, "ok": ok,
            "latency": round(lat, 3), "retries_429": retries,
            "tps": (data or {}).get("tokens_per_second"),
            "ttft": (data or {}).get("ttft_seconds"),
            "served_by": (data or {}).get("served_by"),
            "error": "" if ok else (err or "empty answer"),
        }
        with lock:
            sink.append(rec)


def run_level(users, args, url):
    sink, lock = [], threading.Lock()
    threads = [
        threading.Thread(
            target=user_loop,
            args=(u, url, args.requests_per_user, args.questions, args.timeout,
                  args.max_429_retries, sink, lock),
            daemon=True)
        for u in range(users)
    ]
    t0 = time.time()
    for t in threads:
        t.start()
        time.sleep(args.ramp)  # stagger starts so the first second is not one big burst
    for t in threads:
        t.join()
    wall = time.time() - t0

    ok = [r for r in sink if r["ok"]]
    lat = [r["latency"] for r in ok]
    tps = [r["tps"] for r in ok if r["tps"]]
    ttft = [r["ttft"] for r in ok if r["ttft"] is not None]
    total = len(sink)
    res = {
        "users": users, "requests": total, "ok": len(ok), "errors": total - len(ok),
        "error_rate": (total - len(ok)) / total if total else 1.0,
        "retries_429": sum(r["retries_429"] for r in sink),
        "p50": pct(lat, 50), "p95": pct(lat, 95), "max": max(lat) if lat else None,
        "tps_mean": statistics.mean(tps) if tps else None,
        "ttft_p50": pct(ttft, 50), "ttft_p95": pct(ttft, 95),
        "throughput": len(ok) / wall if wall else 0.0, "wall": wall,
        "replicas_seen": sorted({r["served_by"] for r in ok if r["served_by"]}),
    }
    res["pass"] = (res["error_rate"] <= args.max_error_rate
                   and res["p95"] is not None and res["p95"] <= args.max_p95)
    return res, sink


def f(v, nd=2, suffix=""):
    return "n/a" if v is None else f"{v:.{nd}f}{suffix}"


def bottleneck_text(results):
    if len(results) < 2:
        return "Run at least two user levels to analyse the bottleneck."
    lo, hi = results[0], results[-1]
    if not (lo["p50"] and hi["p50"] and lo["throughput"]):
        return "Not enough successful requests to analyse the bottleneck."
    lat_x = hi["p50"] / lo["p50"]
    thr_x = hi["throughput"] / lo["throughput"]
    users_x = hi["users"] / lo["users"]
    lines = [
        f"From {lo['users']} to {hi['users']} users ({users_x:.0f}x): median latency grew {lat_x:.1f}x "
        f"while throughput grew {thr_x:.1f}x.",
    ]
    if lat_x >= 2 and thr_x < users_x * 0.6:
        lines.append(
            "Throughput stopped scaling with users and latency rose: requests are queuing for CPU "
            "inference. Each Ollama replica serves one generation at a time (OLLAMA_NUM_PARALLEL=1), so "
            "2 replicas allow 2 answers in flight; extra users wait. The bottleneck is CPU inference "
            "capacity, not the web tier, database or load balancer. Levers: more vCPUs or replicas, a "
            "smaller model, a shorter num_predict, or a smaller TOP_K.")
    else:
        lines.append(
            "Latency stayed close to the single-user value and throughput scaled with users, so the "
            "inference tier was not saturated at this load. Raise --users to find the saturation point.")
    if hi["ttft_p50"] and hi["p50"]:
        lines.append(f"At {hi['users']} users the median time to first token was {hi['ttft_p50']:.1f} s "
                     f"of a {hi['p50']:.1f} s median answer.")
    return " ".join(lines)


def nice_max(v):
    """Round an axis maximum up to 1, 2, 2.5, 5 or 10 times a power of ten (so 5 ticks are round numbers)."""
    e = 10 ** math.floor(math.log10(v))
    for m in (1, 2, 2.5, 5, 10):
        if m * e >= v:
            return m * e
    return 10 * e


def svg_chart(results, path, title):
    """Hand-built SVG (no plotting library needed on the VM): latency p50/p95 bars + throughput/tps."""
    W, H, pad = 760, 360, 60
    ymax_lat = nice_max(max([r["p95"] or 0 for r in results] + [1]) * 1.1)
    ymax_thr = nice_max(max([r["throughput"] for r in results] + [r["tps_mean"] or 0 for r in results] + [1]) * 1.1)
    n = len(results)
    gw = (W - 2 * pad) / n
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" font-family="sans-serif" font-size="12">',
           f'<rect width="{W}" height="{H}" fill="white"/>',
           f'<text x="{W/2}" y="22" text-anchor="middle" font-size="15" font-weight="bold">{title}</text>']
    base = H - pad
    top = 50
    for i in range(0, 6):
        y = base - (base - top) * i / 5
        out.append(f'<line x1="{pad}" y1="{y:.1f}" x2="{W-pad}" y2="{y:.1f}" stroke="#ddd"/>')
        out.append(f'<text x="{pad-6}" y="{y+4:.1f}" text-anchor="end">{ymax_lat*i/5:g}</text>')
        out.append(f'<text x="{W-pad+6}" y="{y+4:.1f}" text-anchor="start" fill="#c2410c">{ymax_thr*i/5:g}</text>')
    out.append(f'<text x="14" y="{(base+top)/2}" transform="rotate(-90 14 {(base+top)/2})" text-anchor="middle">latency (s)</text>')
    out.append(f'<text x="{W-10}" y="{(base+top)/2}" transform="rotate(90 {W-10} {(base+top)/2})" text-anchor="middle" fill="#c2410c">answers/s and tokens/s</text>')
    pts_thr, pts_tps = [], []
    for i, r in enumerate(results):
        cx = pad + gw * i + gw / 2
        for j, (key, col) in enumerate((("p50", "#0f766e"), ("p95", "#1d4ed8"))):
            v = r[key] or 0
            h = (base - top) * v / ymax_lat
            x = cx - 34 + j * 34
            out.append(f'<rect x="{x:.1f}" y="{base-h:.1f}" width="30" height="{h:.1f}" fill="{col}"/>')
            out.append(f'<text x="{x+15:.1f}" y="{base-h-4:.1f}" text-anchor="middle">{v:.1f}</text>')
        out.append(f'<text x="{cx:.1f}" y="{base+18}" text-anchor="middle">{r["users"]} user{"s" if r["users"] != 1 else ""}</text>')
        pts_thr.append((cx, base - (base - top) * r["throughput"] / ymax_thr))
        if r["tps_mean"] is not None:
            pts_tps.append((cx, base - (base - top) * r["tps_mean"] / ymax_thr))
    for pts, col in ((pts_thr, "#c2410c"), (pts_tps, "#7c3aed")):
        if pts:
            out.append(f'<polyline fill="none" stroke="{col}" stroke-width="2" points="{" ".join(f"{x:.1f},{y:.1f}" for x, y in pts)}"/>')
            for x, y in pts:
                out.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="4" fill="{col}"/>')
    legend = [("#0f766e", "latency p50"), ("#1d4ed8", "latency p95"), ("#c2410c", "answers/s"), ("#7c3aed", "tokens/s")]
    for i, (col, label) in enumerate(legend):
        x = pad + i * 150
        out.append(f'<rect x="{x}" y="{H-24}" width="12" height="12" fill="{col}"/><text x="{x+18}" y="{H-14}">{label}</text>')
    out.append("</svg>")
    Path(path).write_text("\n".join(out), encoding="utf-8")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", default="http://localhost", help="load balancer URL (default http://localhost)")
    ap.add_argument("--path", default="/api/chat")
    ap.add_argument("--users", default="1,5,10", help="comma-separated concurrent user levels")
    ap.add_argument("--requests-per-user", type=int, default=4)
    ap.add_argument("--timeout", type=float, default=300)
    ap.add_argument("--ramp", type=float, default=0.6, help="seconds between user starts (keeps under the 2 req/s limit)")
    ap.add_argument("--max-429-retries", type=int, default=5)
    ap.add_argument("--max-error-rate", type=float, default=0.05)
    ap.add_argument("--max-p95", type=float, default=60.0)
    ap.add_argument("--questions-file", help="text file, one question per line")
    ap.add_argument("--out", default=str(Path(__file__).resolve().parent / "results"))
    ap.add_argument("--note", default="", help="free text for the log, e.g. the AI tool and prompt used to build this test")
    args = ap.parse_args()

    args.questions = DEFAULT_QUESTIONS
    if args.questions_file:
        args.questions = [l.strip() for l in Path(args.questions_file).read_text().splitlines() if l.strip()]
    levels = [int(x) for x in args.users.split(",") if x.strip()]
    url = args.base.rstrip("/") + args.path

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    log_lines = []

    def say(msg=""):
        print(msg, flush=True)
        log_lines.append(msg)

    say(f"=== AI load test {datetime.now(timezone.utc).isoformat(timespec='seconds')} ===")
    say(f"command: {' '.join(sys.argv)}")
    say(f"target: {url}   levels: {levels}   requests/user: {args.requests_per_user}   ramp: {args.ramp}s")
    say(f"pass criteria: error rate <= {args.max_error_rate:.0%}, p95 latency <= {args.max_p95:.0f}s (HTTP 429 retried, counted separately)")
    if args.note:
        say(f"note: {args.note}")

    say("warm-up: one request to load the models ...")
    status, lat, data, err = ask(url, args.questions[0], args.timeout)
    say(f"warm-up -> HTTP {status} in {lat:.1f}s {err}")
    if status != 200:
        say("FAIL: the AI endpoint did not answer the warm-up request; aborting.")
        (out / f"ai_load-{stamp}.log").write_text("\n".join(log_lines) + "\n")
        return 1

    results, all_rows = [], []
    for u in levels:
        say(f"--- {u} concurrent user(s) ---")
        res, rows = run_level(u, args, url)
        results.append(res)
        all_rows += [{"level_users": u, **r} for r in rows]
        say(f"requests={res['requests']} ok={res['ok']} errors={res['errors']} "
            f"error_rate={res['error_rate']:.1%} retries_after_429={res['retries_429']}")
        say(f"latency p50={f(res['p50'], 1, 's')} p95={f(res['p95'], 1, 's')} max={f(res['max'], 1, 's')}   "
            f"ttft p50={f(res['ttft_p50'], 1, 's')} p95={f(res['ttft_p95'], 1, 's')}")
        say(f"tokens/s mean={f(res['tps_mean'], 1)}   throughput={res['throughput']:.2f} answers/s   "
            f"wall={res['wall']:.0f}s   web containers seen={len(res['replicas_seen'])}")
        say(f"[{'PASS' if res['pass'] else 'FAIL'}] {u} users: error rate {res['error_rate']:.1%} "
            f"(limit {args.max_error_rate:.0%}), p95 {f(res['p95'], 1, 's')} (limit {args.max_p95:.0f}s)")
        time.sleep(3)

    say("")
    say("summary table")
    say("users  req  err%   p50(s)  p95(s)  ttft p50  tok/s  answers/s  result")
    for r in results:
        say(f"{r['users']:>5}  {r['requests']:>3}  {r['error_rate']*100:>4.1f}  {f(r['p50'], 1):>6}  "
            f"{f(r['p95'], 1):>6}  {f(r['ttft_p50'], 1):>8}  {f(r['tps_mean'], 1):>5}  "
            f"{r['throughput']:>9.2f}  {'PASS' if r['pass'] else 'FAIL'}")
    say("")
    say("bottleneck: " + bottleneck_text(results))

    base = out / f"ai_load-{stamp}"
    with open(f"{base}.csv", "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=list(all_rows[0].keys()) if all_rows else ["level_users"])
        w.writeheader()
        w.writerows(all_rows)
    (Path(f"{base}.json")).write_text(json.dumps(results, indent=2))
    svg_chart(results, f"{base}.svg", "AI load test: latency and throughput by concurrent users")
    all_pass = all(r["pass"] for r in results)
    say(f"=== summary: {'PASS' if all_pass else 'FAIL'}  (files: {base}.log/.csv/.json/.svg) ===")
    Path(f"{base}.log").write_text("\n".join(log_lines) + "\n")
    return 0 if all_pass else 1


if __name__ == "__main__":
    sys.exit(main())