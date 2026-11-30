"""Florida Poly Dining: RAG web app (the `web` service in compose.ai.yml).

POST /api/chat flow:
  1. embed the question locally (Ollama, nomic-embed-text:v1.5, "search_query: " prefix)
  2. nearest-neighbour search over rag_embeddings in MariaDB (VEC_DISTANCE_COSINE)
  3. ask the local LLM to answer from the retrieved chunks only, then return the answer
     together with the sources (document, page, URL) that were used.

Everything is local: no external LLM or embedding API. Ollama is reached through the
internal Nginx alias http://ollama:11434, which balances across ollama-1 and ollama-2.
Also serves /healthz (readiness) and /metrics (Prometheus text format, internal only).
"""
import os
import socket
import time

import pymysql
import pymysql.cursors
import requests
from flask import Flask, Response, g, jsonify, request, send_from_directory
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

HOST = socket.gethostname()  # container id; returned in X-Served-By to prove load balancing
app = Flask(__name__, static_folder="static", static_url_path="/static")

OLLAMA_URL = os.environ.get("OLLAMA_URL", "http://ollama:11434").rstrip("/")
EMBED_MODEL = os.environ.get("EMBED_MODEL", "nomic-embed-text:v1.5")
# compose.ai.yml passes CHAT_MODEL; LLM_MODEL is accepted as an alias.
LLM_MODEL = os.environ.get("CHAT_MODEL") or os.environ.get("LLM_MODEL") or "qwen2.5:1.5b-instruct"
TOP_K = int(os.environ.get("TOP_K", "4"))
NUM_CTX = int(os.environ.get("NUM_CTX", "2048"))
NUM_PREDICT = int(os.environ.get("NUM_PREDICT", "200"))
NUM_THREAD = int(os.environ.get("NUM_THREAD", "0"))
THREAD_OPT = {"num_thread": NUM_THREAD} if NUM_THREAD else {}

DB_HOST = os.environ.get("DB_HOST", "mariadb")
DB_NAME = os.environ.get("DB_NAME", "flpoly_dining")
DB_USER = os.environ.get("DB_USER", "dining_app")
DB_PASSWORD_FILE = os.environ.get("DB_PASSWORD_FILE", "/run/secrets/dining_db_password")

SYSTEM_PROMPT = (
    "You answer questions about Florida Polytechnic University dining using only "
    "the numbered context passages provided. Cite the passages you use like [1] or [2]. "
    "If the context does not contain the answer, say you do not have that information. "
    "Keep answers short and plain."
)

# ---- Prometheus metrics (one gunicorn worker + threads, so in-process counters are exact) ----
REQS = Counter("web_requests_total", "HTTP requests", ["route", "status"])
LATENCY = Histogram("web_request_seconds", "HTTP request latency", ["route"],
                    buckets=(.01, .05, .1, .25, .5, 1, 2.5, 5, 10, 20, 40, 80, 160))
TTFT = Histogram("ai_time_to_first_token_seconds",
                 "Retrieval + model load + prompt evaluation (approximate time to first token)",
                 buckets=(.25, .5, 1, 2, 4, 8, 16, 32, 64))
TPS = Histogram("ai_tokens_per_second", "Generation speed reported by Ollama",
                buckets=(1, 2, 5, 10, 15, 20, 30, 50, 100))
AI_ERRORS = Counter("ai_errors_total", "Failed AI requests", ["stage"])


def connect():
    with open(DB_PASSWORD_FILE, encoding="utf-8") as f:
        password = f.read().strip()
    return pymysql.connect(
        host=DB_HOST, user=DB_USER, password=password, database=DB_NAME,
        connect_timeout=5, read_timeout=20, autocommit=True, charset="utf8mb4",
        cursorclass=pymysql.cursors.DictCursor,
    )


def ollama_post(path, payload, timeout):
    r = requests.post(OLLAMA_URL + path, json=payload, timeout=timeout)
    r.raise_for_status()
    return r.json()


def embed(question):
    # nomic-embed-text expects a task prefix; documents are embedded with "search_document: ".
    data = ollama_post("/api/embed",
                       {"model": EMBED_MODEL, "input": "search_query: " + question,
                        "keep_alive": -1}, timeout=60)
    return data["embeddings"][0]


# Schema comes from init/01_dining.sql: rag_chunks(chunk_id, content, source_id, source_page),
# rag_embeddings(chunk_id, model, embedding), sources(id, filename, source_url).
RETRIEVE_SQL = """
    SELECT c.chunk_id AS id, c.content AS text, c.source_page AS page,
           s.filename AS filename, s.source_url AS url,
           VEC_DISTANCE_COSINE(e.embedding, VEC_FromText(%s)) AS dist
    FROM rag_embeddings e
    JOIN rag_chunks c ON c.chunk_id = e.chunk_id
    JOIN sources s ON s.id = c.source_id
    WHERE e.model = %s
    ORDER BY dist
    LIMIT %s
"""


def retrieve(vector):
    vec_text = "[" + ",".join(f"{x:.6f}" for x in vector) + "]"
    conn = connect()
    try:
        with conn.cursor() as cur:
            cur.execute(RETRIEVE_SQL, (vec_text, EMBED_MODEL, TOP_K))
            return cur.fetchall()
    finally:
        conn.close()


def generate(question, rows):
    context = "\n\n".join(f"[{i + 1}] {r['text']}" for i, r in enumerate(rows))
    return ollama_post(
        "/api/chat",
        {
            "model": LLM_MODEL,
            "stream": False,
            "keep_alive": -1,
                        "options": {"temperature": 0.2, "num_ctx": NUM_CTX, "num_predict": NUM_PREDICT},
            "messages": [
                {"role": "system", "content": SYSTEM_PROMPT},
                {"role": "user", "content": f"Context:\n{context}\n\nQuestion: {question}"},
            ],
        },
        timeout=180,
    )


@app.before_request
def start_timer():
    g.t0 = time.time()


@app.after_request
def tag_response(resp):
    resp.headers["X-Served-By"] = HOST
    route = request.url_rule.rule if request.url_rule else "other"
    if route != "/metrics":
        REQS.labels(route, str(resp.status_code)).inc()
        LATENCY.labels(route).observe(time.time() - g.get("t0", time.time()))
    return resp


@app.get("/")
def index():
    return send_from_directory(app.static_folder, "index.html")


@app.get("/metrics")
def metrics():
    # Not routed by the public Nginx; Prometheus scrapes the containers on the internal network.
    return Response(generate_latest(), mimetype=CONTENT_TYPE_LATEST)


@app.get("/healthz")
def healthz():
    """Readiness: the database must answer. Inference is NOT required, so the site
    stays up (and shows 'AI unavailable') when every Ollama replica is down."""
    try:
        conn = connect()
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT 1")
        finally:
            conn.close()
    except Exception as exc:  # health must never raise
        app.logger.error("health check failed: %s", exc)
        return jsonify(status="degraded", host=HOST), 503
    return jsonify(status="ok", host=HOST)


@app.post("/api/chat")
def chat():
    question = ((request.get_json(silent=True) or {}).get("question") or "").strip()
    if not question:
        return jsonify(error="Enter a question."), 400
    if len(question) > 500:
        return jsonify(error="Questions are limited to 500 characters."), 400

    started = time.time()
    try:
        rows = retrieve(embed(question))
    except (requests.RequestException, pymysql.MySQLError, KeyError, IndexError, OSError) as exc:
        AI_ERRORS.labels("retrieve").inc()
        app.logger.error("retrieval failed: %s", exc)
        return jsonify(error="The AI assistant is temporarily unavailable. "
                             "The rest of the site still works."), 503
    if not rows:
        return jsonify(error="No dining documents are loaded yet."), 503
    retrieved_at = time.time()

    try:
        data = generate(question, rows)
        answer = data["message"]["content"].strip()
    except (requests.RequestException, KeyError) as exc:
        AI_ERRORS.labels("generate").inc()
        app.logger.error("generation failed: %s", exc)
        return jsonify(error="The AI assistant is temporarily unavailable. "
                             "The rest of the site still works."), 502

    # Ollama reports durations in nanoseconds. Without token streaming, time to first token
    # is approximated as retrieval + model load + prompt evaluation.
    ttft = (retrieved_at - started) + (data.get("load_duration", 0) + data.get("prompt_eval_duration", 0)) / 1e9
    tps = None
    if data.get("eval_count") and data.get("eval_duration"):
        tps = data["eval_count"] / (data["eval_duration"] / 1e9)
        TPS.observe(tps)
    TTFT.observe(ttft)

    sources = [
        {
            "n": i + 1,
            "id": r["id"],
            "source": f"{r['filename']}, p. {r['page']}",
            "url": r["url"],
            "snippet": (r["text"] or "")[:240],
            "score": round(1 - float(r["dist"]), 3),
        }
        for i, r in enumerate(rows)
    ]
    return jsonify(
        answer=answer,
        sources=sources,
        served_by=HOST,
        seconds=round(time.time() - started, 1),
        ttft_seconds=round(ttft, 2),
        tokens_per_second=round(tps, 1) if tps else None,
    )
