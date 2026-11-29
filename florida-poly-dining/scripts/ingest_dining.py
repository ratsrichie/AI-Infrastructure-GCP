import json
import os
import urllib.error
import urllib.request

OLLAMA_URLS = [
    u.strip().rstrip("/")
    for u in (
            os.getenv("OLLAMA_URLS")
            or os.getenv("OLLAMA_HOST")
            or "http://ollama-1:11434,http://ollama-2:11434"
    ).split(",")
    if u.strip()
]
OLLAMA_MODEL = os.getenv("OLLAMA_EMBED_MODEL") or os.getenv("EMBED_MODEL") or "nomic-embed-text"
OLLAMA_TIMEOUT = float(os.getenv("OLLAMA_TIMEOUT", "60"))
EMBED_BATCH_SIZE = int(os.getenv("EMBED_BATCH_SIZE", "16"))
EXPECTED_DIM = int(os.getenv("EMBED_DIM", "768"))


def embed_batch_ollama(texts: list[str], call_index: int = 0) -> list[list[float]]:
    """Call Ollama's /api/embed endpoint across configured ollama-1 / ollama-2 hosts."""
    if not texts:
        return []
    if not OLLAMA_URLS:
        raise ValueError("No Ollama base URL configured in OLLAMA_URLS or OLLAMA_HOST.")

    base_url = OLLAMA_URLS[call_index % len(OLLAMA_URLS)]
    url = f"{base_url}/api/embed"
    payload = json.dumps({"model": OLLAMA_MODEL, "input": texts}).encode("utf-8")

    req = urllib.request.Request(
        url,
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )

    try:
        with urllib.request.urlopen(req, timeout=OLLAMA_TIMEOUT) as resp:
            body = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Ollama /api/embed HTTP {exc.code} from {url}: {detail}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"Failed to reach Ollama at {url}: {exc.reason}") from exc

    embeddings = body.get("embeddings")
    if not isinstance(embeddings, list) or len(embeddings) != len(texts):
        raise RuntimeError(
            f"Unexpected /api/embed response from {url}: expected {len(texts)} vectors, got {type(embeddings)}"
        )

    for idx, vec in enumerate(embeddings):
        if len(vec) != EXPECTED_DIM:
            raise ValueError(
                f"Embedding dimension mismatch on item {idx} from {OLLAMA_MODEL}: "
                f"got {len(vec)}, expected {EXPECTED_DIM} (check your MariaDB VECTOR({EXPECTED_DIM}) column)."
            )

    return embeddings

def generate_embeddings_for_chunks(chunks: list[tuple]) -> list[tuple[str, str, str]]:
    """Generate (chunk_id, model, json_vector_str) rows in batches using Ollama."""
    emb_rows: list[tuple[str, str, str]] = []
    batch_num = 0

    for start in range(0, len(chunks), EMBED_BATCH_SIZE):
        batch = chunks[start : start + EMBED_BATCH_SIZE]
        texts = [row[3] for row in batch]
        vectors = embed_batch_ollama(texts, call_index=batch_num)
        batch_num += 1

        for row, vec in zip(batch, vectors):
            chunk_id = row[0]
            emb_rows.append((chunk_id, OLLAMA_MODEL, json.dumps(vec)))

    return emb_rows


def make_chunk_id(namespace: str, text: str) -> str:
    payload = f"{namespace}:{text}".encode("utf-8")
    return hashlib.sha256(payload).hexdigest()

def build_context_chunks(conn) -> list[tuple[str, int | None, int | None, str, int, int]]:
    """Build chunks from sources, restaurants, and restaurant_context (>= 25 chunks)."""
    chunks = []
    with conn.cursor() as cur:
        cur.execute("SELECT id, filename, collected_on, source_url, notes FROM sources")
        for sid, filename, collected_on, url, notes in cur.fetchall():
            # Split notes by sentence/clause into multiple source overview chunks
            parts = [p.strip() for p in notes.split(". ") if p.strip()]
            for idx, part in enumerate(parts, start=1):
                text = (
                    f"Source #{sid} ({filename}, collected {collected_on}, {url}) "
                    f"[Note {idx}/{len(parts)}]: {part}."
                )
                chunks.append((make_chunk_id("source_note", text), None, None, text, sid, 1))

        cur.execute(
            """
            SELECT r.id, r.name, r.building, r.address, r.menu_status,
                   r.buffet_admission_usd, r.price_provenance, r.source_id, r.source_page,
                   rc.context_text
            FROM restaurants r
            LEFT JOIN restaurant_context rc ON rc.restaurant_id = r.id
            """
        )
        for (
            rid,
            name,
            building,
            address,
            status,
            buffet_usd,
            prov,
            sid,
            spage,
            ctx_text,
        ) in cur.fetchall():
            header = (
                f"Restaurant: {name} | Building: {building} | Address: {address} | "
                f"Status: {status} | Buffet USD: {buffet_usd} ({prov}) | Source p.{spage}"
            )
            chunks.append((make_chunk_id("restaurant_meta", header), rid, None, header, sid, spage))

            if ctx_text:
                lines = [ln.strip() for ln in ctx_text.splitlines() if ln.strip()]
                # Group into ~2 lines per chunk so we get rich, focused context chunks
                for i in range(0, len(lines), 2):
                    block = " ".join(lines[i : i + 2])
                    text = f"Restaurant Context — {name} ({building}): {block}"
                    chunks.append((make_chunk_id("restaurant_ctx", text), rid, None, text, sid, spage))

        # Also include up to 25 menu_items chunks if context chunks are fewer than 25
        cur.execute(
            """
            SELECT id, restaurant_id, category, name, portion_text, calories_text,
                   dietary_tags, price_text, description, meal_context, source_id, source_page
            FROM menu_items
            ORDER BY id ASC
            LIMIT 25
            """
        )
        for (
            mid,
            rid,
            cat,
            name,
            portion,
            cal,
            tags,
            price_txt,
            desc,
            meal_ctx,
            sid,
            spage,
        ) in cur.fetchall():
            text = (
                f"Menu Item #{mid} | Restaurant ID: {rid} | Category: {cat} | Item: {name} | "
                f"Portion: {portion} | Calories: {cal} | Tags: {tags or 'none'} | "
                f"Price: {price_txt} | Meal Context: {meal_ctx or 'standard'} | "
                f"Description: {desc or 'not supplied'}"
            )
            chunks.append((make_chunk_id("menu_item", text), rid, mid, text, sid, spage))

    return chunks

def run_ingestion(conn) -> dict:
    chunks = build_context_chunks(conn)
    assert len(chunks) >= 25, f"Expected >= 25 chunks, got {len(chunks)}"

    upsert_chunk_sql = """
        INSERT INTO rag_chunks
            (chunk_id, restaurant_id, menu_item_id, content, source_id, source_page)
        VALUES (%s, %s, %s, %s, %s, %s)
        ON DUPLICATE KEY UPDATE
            restaurant_id = VALUES(restaurant_id),
            menu_item_id = VALUES(menu_item_id),
            content = VALUES(content),
            source_id = VALUES(source_id),
            source_page = VALUES(source_page)
    """

    upsert_emb_sql = """
        INSERT INTO rag_embeddings (chunk_id, model, embedding)
        VALUES (%s, %s, VEC_FromText(%s))
        ON DUPLICATE KEY UPDATE
            model = VALUES(model),
            embedding = VEC_FromText(VALUES(embedding))
    """

    with conn.cursor() as cur:
        cur.executemany(upsert_chunk_sql, chunks)

        emb_rows = generate_embeddings_for_chunks(chunks)
        cur.executemany(upsert_emb_sql, emb_rows)

        cur.executemany(upsert_emb_sql, emb_rows)

        cur.execute("SELECT COUNT(*) FROM rag_chunks")
        total_chunks = cur.fetchone()[0]
        cur.execute("SELECT COUNT(*) FROM rag_embeddings")
        total_embeddings = cur.fetchone()[0]
        cur.execute("SELECT COUNT(DISTINCT chunk_id) FROM rag_chunks")
        distinct_chunks = cur.fetchone()[0]
        cur.execute("SELECT COUNT(DISTINCT chunk_id) FROM rag_embeddings")
        distinct_embeddings = cur.fetchone()[0]

    conn.commit()
    return {
        "prepared_chunks": len(chunks),
        "total_chunks": total_chunks,
        "distinct_chunks": distinct_chunks,
        "total_embeddings": total_embeddings,
        "distinct_embeddings": distinct_embeddings,
    }

def _read_secret_or_env(env_var: str, file_env_var: str, default_secret_path: str | None = None) -> str:
    """Read a secret from a file path (*_FILE or default /run/secrets path), falling back to env."""
    file_path = os.getenv(file_env_var) or default_secret_path
    if file_path:
        path = Path(file_path)
        if path.is_file():
            return path.read_text(encoding="utf-8").strip()
    return os.getenv(env_var, "").strip()


def get_db_connection():
    """Connect to MariaDB using the exact service, database, user, and secret settings from Compose."""
    host = os.getenv("DB_HOST") or "mariadb"
    port = int(os.getenv("DB_PORT") or "3306")
    database = os.getenv("MARIADB_DATABASE") or os.getenv("DB_NAME") or "flpoly_dining"
    user = os.getenv("MARIADB_USER") or os.getenv("DB_USER") or "dining_app"
    password = _read_secret_or_env(
        env_var="MARIADB_PASSWORD",
        file_env_var="MARIADB_PASSWORD_FILE",
        default_secret_path="/run/secrets/dining_db_password",
    )

    if not password:
        password = os.getenv("DB_PASSWORD", "").strip()

    if not password:
        raise ValueError(
            "Missing database password: mount /run/secrets/dining_db_password, "
            "set MARIADB_PASSWORD_FILE, or pass MARIADB_PASSWORD."
        )

    return pymysql.connect(
        host=host,
        port=port,
        user=user,
        password=password,
        database=database,
        charset="utf8mb4",
        autocommit=False,
    )


def main():
    conn = get_db_connection()
    try:
        stats = run_ingestion(conn)
        print(json.dumps(stats, indent=2))
    finally:
        conn.close()

if __name__ == "__main__":
    main()