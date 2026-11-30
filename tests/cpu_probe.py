"""Measure prompt-reading speed of each Ollama replica with unique prompts.

Run from florida-poly-dining/ (with deploy.env loaded):
  docker compose -f compose.yml -f compose.ai.yml exec -T web \
      python - < ../tests/cpu_probe.py
Unique prompts defeat Ollama's prompt cache, so this is a fair fresh-question
timing. Read the "read" column (tokens/s the model reads the prompt).
"""
import concurrent.futures as cf
import os
import random
import time

import requests

MODEL = os.environ.get("CHAT_MODEL", "qwen2.5:1.5b-instruct")


def run(host, threads=None):
    opts = {"num_ctx": 2048, "num_predict": 20, "temperature": 0}
    if threads:
        opts["num_thread"] = threads
    parts = []
    for _ in range(60):
        parts.append("item%.6f cal %d" % (random.random(), random.randint(1, 999)))
    prompt = " ".join(parts) + " Summarize in five words."
    body = {
        "model": MODEL,
        "stream": False,
        "keep_alive": -1,
        "options": opts,
        "messages": [{"role": "user", "content": prompt}],
    }
    t0 = time.time()
    url = "http://%s:11434/api/chat" % host
    r = requests.post(url, json=body, timeout=400).json()
    tokens = r["prompt_eval_count"]
    read = tokens / (r["prompt_eval_duration"] / 1e9)
    total = time.time() - t0
    return "%s threads=%s prompt=%d tok read=%.0f tok/s total=%.1fs" % (
        host, threads, tokens, read, total)


def show(label, text):
    print("%-18s %s" % (label, text), flush=True)


show("1 default", run("ollama-1"))
show("1 default again", run("ollama-1"))
show("2 threads=2", run("ollama-1", 2))
show("2 threads=2 again", run("ollama-1", 2))
with cf.ThreadPoolExecutor(2) as ex:
    for line in ex.map(lambda h: run(h, 2), ["ollama-1", "ollama-2"]):
        show("3 both parallel", line)