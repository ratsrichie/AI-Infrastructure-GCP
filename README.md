# AI-Infrastructure-GCP

A highly available, containerized RAG (retrieval-augmented generation) application on Google Cloud Platform, built for COP3604.

Students ask questions about the Florida Polytechnic University dining menus. The answer is written by a **self-hosted language model running on CPU**, using passages retrieved from a **vector database**. No external AI service is called. The whole environment (network, firewall, secrets, VM, disks, containers, data) is built by **one command** and rebuilds safely on every boot.

## Contents

1. [Architecture](#architecture)
2. [How the requirements are met](#how-the-requirements-are-met)
3. [Repository layout](#repository-layout)
4. [Deploy it](#deploy-it)
5. [Use it](#use-it)
6. [Operate it](#operate-it)
7. [Tests](#tests)
8. [Observability](#observability)
9. [Security and secrets](#security-and-secrets)
10. [Performance and sizing](#performance-and-sizing)
11. [Known limitations](#known-limitations)
12. [Team](#team)

## Architecture

```
                         Internet
                            |  port 80 (443 allowed by the firewall)
                            v
   +-------------------------------------------------------------------+
   |  GCE VM: rag-vm   (Docker Compose, project florida-poly-dining)    |
   |                                                                   |
   |   Nginx  (only published port: 80)                                |
   |     |  /            -> web pool        (3 to 6 containers)        |
   |     |  /api/chat    -> web pool        (rate limited: HTTP 429)   |
   |     |  internal alias "ollama" -> inference pool                  |
   |     v                                                             |
   |   web-1..web-6  (Flask + gunicorn, /healthz, /metrics)            |
   |     |  1. embed question          2. vector search                |
   |     |         3. generate answer from retrieved passages          |
   |     v                                                             |
   |   ollama-1, ollama-2   (qwen2.5:1.5b-instruct + nomic-embed-text) |
   |   MariaDB 11.8 with native VECTOR(768) (internal network only)    |
   |                                                                   |
   |   Prometheus + Grafana + node-exporter (own compose project)      |
   |   rag-autoscale (systemd): keeps 3 to 6 web containers            |
   |                                                                   |
   |   LVM volume group rag_vg on a separate data disk                 |
   |     db     -> /data/db   (database files)                         |
   |     models -> /models    (model weights)                          |
   +-------------------------------------------------------------------+
   Secrets: GCP Secret Manager -> fetched by the VM at boot (never in Git)
   SSH:     only through Identity-Aware Proxy (IAP)
```

### How a question is answered

1. The browser posts the question to `/api/chat`.
2. A web container embeds it with `nomic-embed-text:v1.5` (prefix `search_query: `) through the internal `ollama` alias.
3. MariaDB finds the nearest chunks with `VEC_DISTANCE_COSINE` over the stored embeddings (chunks were embedded with the `search_document: ` prefix).
4. The chat model `qwen2.5:1.5b-instruct` writes a short answer using only those chunks and cites them as [1], [2].
5. The response returns the answer, the sources (document, page, URL, match score), the container that served it, and timing information.

If no inference replica is available, the app returns a friendly "AI assistant temporarily unavailable" message and the rest of the site keeps working.

## How the requirements are met

| Requirement | How it is done | Where |
| --- | --- | --- |
| Containers on GCP | Docker Compose on a Compute Engine VM | `florida-poly-dining/compose*.yml` |
| Vector database in a container | MariaDB 11.8 with native `VECTOR(768)` and cosine index; 527 source-linked chunks | `init/01_dining.sql`, `scripts/embed.py`, `scripts/ingest_dining.py` |
| Self-hosted AI on CPU | Ollama, 2 replicas, local chat and embedding models, no external API | `compose.ai.yml`, `docs/ai-model-selection.md` |
| Web HA (3+ replicas) | 3 web containers, autoscaled up to 6 on CPU load | `compose.ai.yml`, `scripts/autoscale.sh`, `scripts/rag-autoscale.service` |
| AI HA (2+ replicas) | `ollama-1` and `ollama-2` behind Nginx; failed replica is skipped and retried on the other | `nginx/nginx.conf` |
| Readiness health checks | Inference checks that both models are present; web checks the database through `/healthz`; MariaDB checks InnoDB initialization | `compose.ai.yml`, `compose.yml` |
| Automatic restart, graceful degradation | Restart policies; friendly 502/503 message when inference is down | `compose*.yml`, `web/app.py` |
| Load balancing | Nginx for the web tier and the inference tier, long read timeouts (300 s for the AI endpoint, 600 s for inference), unbuffered | `nginx/nginx.conf` |
| Rate limiting | `limit_req` 2 requests/second per client with a burst of 5; returns HTTP 429 with `Retry-After` | `nginx/nginx.conf` |
| LVM persistent storage | Two logical volumes (`db`, `models`) in `rag_vg`, mounted through `/etc/fstab`, plus an LVM snapshot script | `scripts/startup.sh`, `scripts/lvm-snapshot.sh` |
| Automation | `deploy.py` builds all GCP resources; the startup script is idempotent and runs on every boot | `scripts/deploy.py`, `scripts/startup.sh` |
| Pinned images | No `latest` tags; the web image is built locally and tagged with a version | `compose*.yml`, `deploy.env` |
| Secrets | Generated into Secret Manager, written to `secrets/` on the VM at boot, excluded from Git | `scripts/deploy.py`, `.gitignore` |
| Resource limits and sizing | CPU and memory limits on every container; memory sizing and an OOM demonstration | `compose*.yml`, `docs/memory-sizing.md`, `scripts/oom_demo.sh` |
| Network security | Only the load balancer is published; database and inference ports are internal and blocked by the firewall; SSH only through IAP | `scripts/deploy.py`, `tests/check_ports.sh` |
| Observability | Prometheus, Grafana and node-exporter; web, AI and VM metrics; an alert on LVM usage | `compose.observability.yml`, `observability/` |

## Repository layout

| Path | What it is |
| --- | --- |
| `scripts/deploy.py` | One-command GCP build: network, firewall, secrets, VM. Also `stop`, `start`, `resize`, `destroy`, `status` |
| `scripts/startup.sh` | Runs on the VM at every boot: Docker, LVM, secrets, model staging, web image build, containers, observability, autoscaler. Safe to re-run |
| `scripts/autoscale.sh`, `scripts/rag-autoscale.service` | Keeps 3 to 6 web containers based on average CPU |
| `scripts/lvm-snapshot.sh` | Takes (or removes) an LVM snapshot of the database volume |
| `scripts/oom_demo.sh` | Out-of-memory demonstration for the inference container |
| `tests/run_tests.sh` | Smoke, front-end load (Apache Bench) and rate-limit tests |
| `tests/ai_load.py` | AI load test at 1, 5 and 10 concurrent users |
| `tests/check_ports.sh` | Proves from outside the VPC that database and inference ports are blocked |
| `tests/results/` | Saved test logs, CSV files and charts |
| `docs/ai-model-selection.md`, `docs/memory-sizing.md` | Model choice and memory sizing |
| `florida-poly-dining/compose.yml` | Database (MariaDB) |
| `florida-poly-dining/compose.ai.yml` | Web tier, inference replicas, Nginx |
| `florida-poly-dining/compose.observability.yml` | Prometheus, Grafana, node-exporter |
| `florida-poly-dining/web/` | Flask RAG application and chat page |
| `florida-poly-dining/nginx/nginx.conf` | Load balancer, rate limit, timeouts |
| `florida-poly-dining/init/01_dining.sql` | Database schema and menu data |
| `florida-poly-dining/scripts/` | Embedding, ingestion and database helper scripts |
| `florida-poly-dining/deploy.env` | Non-secret settings (web image tag, port, chat model, database path) |

## Deploy it

You need a GCP project with billing linked. Run everything in **Cloud Shell**, which already has `gcloud`, `git` and Python.

```bash
# 1. Point gcloud at your project (use the project ID, not the name)
gcloud config set project YOUR_PROJECT_ID

# 2. Get the code
git clone https://github.com/ratsrichie/AI-Infrastructure-GCP.git
cd AI-Infrastructure-GCP

# 3. Preview what will be created (changes nothing)
python3 scripts/deploy.py all https://github.com/ratsrichie/AI-Infrastructure-GCP.git --dry-run

# 4. Build everything (use a larger machine for AI work and tests)
python3 scripts/deploy.py all https://github.com/ratsrichie/AI-Infrastructure-GCP.git --machine e2-standard-8
```

The VM needs about 5 more minutes after the script finishes. Watch its progress:

```bash
gcloud compute ssh rag-vm --zone us-central1-a --tunnel-through-iap
sudo tail -f /var/log/rag-startup.log      # ends with "=== startup finished ..."
```

Then check it:

```bash
sudo lvs                       # db and models volumes in rag_vg
df -h /data/db /models         # both mounted
sudo docker ps                 # all containers running; mariadb healthy
```

Re-running `deploy.py` is safe: it skips anything that already exists.

### Other deploy commands

| Command | What it does |
| --- | --- |
| `python3 scripts/deploy.py status` | Show the VM and its IP |
| `python3 scripts/deploy.py stop` | Stop the VM to save credits (disks keep a small charge) |
| `python3 scripts/deploy.py start` | Start it again; the startup script re-checks everything |
| `python3 scripts/deploy.py resize --machine e2-standard-8` | Change the VM size (the VM restarts briefly) |
| `python3 scripts/deploy.py destroy` | Delete everything the script created (asks you to type the project ID) |
| `--dry-run` | Print the `gcloud` commands without running them |

## Use it

Find the VM address with `python3 scripts/deploy.py status` and open `http://<STATIC_IP>`.

Questions the data can answer:

- What is the price of the all-you-can-eat buffet?
- How many calories are in the Apple Spice Muffin?
- Which items are gluten free?

The data contains menus, not opening hours. A question about hours gets "I do not have that information", which is the intended grounded behavior.

API (also used by the chat page):

```bash
curl -s http://<STATIC_IP>/api/chat -H 'Content-Type: application/json' \
  -d '{"question":"What is the price of the all-you-can-eat buffet?"}'
```

The response contains `answer`, `sources` (document, page, URL, score), `served_by` (the web container ID), `ttft_seconds` and `tokens_per_second`. Other endpoints: `/healthz` (readiness, includes a database check) and `/metrics` (Prometheus format; blocked from the internet by Nginx).

## Operate it

### Manual compose commands on the VM

The startup script loads `deploy.env` and sets the database path. When you run compose by hand, do the same first, or it fails with a missing `WEB_IMAGE` error or tries to use the wrong database folder:

```bash
cd /opt/rag/florida-poly-dining
set -a; . ./deploy.env; set +a
export DINING_DB_PATH=/data/db/mariadb
C='docker compose -f compose.yml -f compose.ai.yml'
$C ps
```

### Updating the code on the VM

- **Application code:** push to GitHub, then on the VM run `cd /opt/rag && sudo git pull`, then `$C up -d --build --wait`. After a rebuild the first question takes 25 to 40 seconds while models reload.
- **`startup.sh` itself:** the VM keeps its own copy, uploaded when the VM was created. After changing it, run from Cloud Shell:
  ```bash
  gcloud compute instances add-metadata rag-vm --zone us-central1-a \
    --metadata-from-file startup-script=scripts/startup.sh
  ```
  then reboot the VM.

### Keeping the models warm

Inference replicas keep both models loaded indefinitely (`OLLAMA_KEEP_ALIVE` and `keep_alive: -1`). After restarting them, send one embedding and one chat request to each replica before timing anything.

## Tests

Every test states its pass criteria and writes a log to `tests/results/`. The AI tool and prompt used to build each test are recorded in the `--note` of the log. [TODO: list the AI tool and prompts used for each test.]

| Test | Command (on the VM unless stated) | Pass criteria |
| --- | --- | --- |
| Ports blocked from outside | In Cloud Shell: `bash tests/check_ports.sh <STATIC_IP>` | Ports 3306, 5432, 11434 and 22 closed; port 80 open |
| Smoke | `sudo ASK_PATH=/api/chat ASK_BODY='{"question":"What is the price of the all-you-can-eat buffet?"}' EXPECT_FACT='18' bash tests/run_tests.sh smoke` | Front end reachable, AI healthy, answer contains the known fact and cites a source |
| Front-end load (Apache Bench) | same variables, `... run_tests.sh load` (runs `ab -n 5000 -c 50`) | No failed requests, every web container served traffic, scaling reaches 6 containers |
| AI load | `python3 tests/ai_load.py --note '...'` | At 1, 5 and 10 users: error rate at most 5 percent and p95 latency at most 60 s |
| Rate limit | same variables, `... run_tests.sh ratelimit` | HTTP 429 returned during a burst and the service stays healthy |
| AI failover | Stop one inference container during a stream of requests (procedure below) | Requests keep succeeding, the replica is removed from rotation, it recovers by itself |
| Out-of-memory demo | `sudo bash scripts/oom_demo.sh --yes` | Too-small limit gets OOM-killed; the real limit works |

`run_tests.sh` defaults to the endpoint `/api/ask`; this project's endpoint is `/api/chat`, so set `ASK_PATH=/api/chat` as shown.

### AI failover procedure

Disruptive: run only on purpose.

```bash
# terminal 1: one request per second, prints the status code and time
while true; do curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' http://localhost/api/chat -H 'Content-Type: application/json' -d '{"question":"Which items are gluten free?"}'; sleep 1; done

# terminal 2: stop one replica, watch terminal 1, then bring it back
docker stop florida-poly-dining-ollama-1-1
docker start florida-poly-dining-ollama-1-1
```

### AI load test results

Final configuration: e2-standard-8, `TOP_K=2`, `NUM_PREDICT=120`. [TODO: replace with your final run and attach `tests/results/ai_load-*.svg`.]

| Users | Requests | Error rate | Latency p50 | Latency p95 | Time to first token (p50) | Tokens/s | Result |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 4 | 0 % | 6.7 s | 8.0 s | 6.3 s | 24.7 | PASS |
| 5 | 20 | 0 % | 21.5 s | 33.0 s | 11.9 s | 16.6 | PASS |
| 10 | 40 | 0 % | 54.9 s | 70.5 s | 13.1 s | 17.8 | FAIL (p95 above 60 s) |

For comparison, the first run on e2-standard-4 with the default settings (`TOP_K=4`, `NUM_PREDICT=200`) had a 5-user p95 of 166 s, and 87.5 % errors at 10 users because requests waited longer than the 180 s generation timeout.

**Bottleneck:** CPU inference capacity. Each replica generates one answer at a time (`OLLAMA_NUM_PARALLEL=1`), so extra users queue. Throughput levels off at about 0.17 to 0.19 answers per second.

## Observability

Prometheus (v3.5.0), Grafana (11.5.2) and node-exporter (v1.10.2) run as a separate compose project. Grafana listens only on the VM's localhost; reach it through an IAP tunnel:

```bash
gcloud compute ssh rag-vm --zone us-central1-a --tunnel-through-iap -- -L 3000:localhost:3000
```

Then open `http://localhost:3000` and the dashboard **AI Infrastructure Observability**. Panels: healthy web replicas, request rate by status, 5xx error rate, response latency (p50 and p95), approximate time to first token, tokens per second, AI errors by stage, VM CPU, VM memory and LVM volume usage. An alert fires on high LVM volume usage.

Time to first token is approximate: the answer is not streamed, so it is measured as retrieval time plus model load and prompt evaluation time reported by Ollama.

## Security and secrets

- **No secrets in Git.** Passwords are generated by `deploy.py`, stored in Secret Manager, and written to `florida-poly-dining/secrets/` on the VM at boot. That folder, `.env` files and Terraform state are in `.gitignore`. Any secret committed by mistake must be rotated, not just deleted.
- **Only Nginx is published.** The database (3306) and inference (11434) ports exist only on an internal Docker network and are also denied by the VPC firewall. `tests/check_ports.sh` proves this from outside.
- **SSH only through IAP.** There is no public SSH rule.
- **Least privilege.** The VM uses a dedicated service account with only the access it needs.
- **Limits.** Every container has CPU and memory limits.

## Performance and sizing

- **Models:** `qwen2.5:1.5b-instruct` (answers) and `nomic-embed-text:v1.5` (embeddings, 768 dimensions). See `docs/ai-model-selection.md`.
- **Memory:** see `docs/memory-sizing.md` for the calculation. [TODO: update the VM size and CPU limits in that document to match the final configuration.]
- **Tuning that mattered (measured):**
  - Sending 2 retrieved passages instead of 4 and limiting answers to 120 tokens cut the 5-user p95 from 77 s to 33 s on the same VM.
  - Doubling the VM from 4 to 8 vCPUs roughly doubled throughput.
  - Nginx used round-robin for the inference pool, which sent every embedding to one replica and every chat request to the other, so only one replica generated answers. The pool now uses `random two least_conn`.
  - Models are kept loaded with `keep_alive: -1`, because a cold load costs 25 to 40 seconds.
  - Forcing the inference thread count to match the CPU limit made no difference and was removed.

## Known limitations

- **CPU inference is slow.** Under 10 concurrent users some requests exceed the 60 s target. A larger VM is the main fix.
- **Small model.** A 1.5 B parameter model can miss details or answer too briefly. Answers are limited to the retrieved passages, and it says so when the answer is not there.
- **Static data.** The menu is a snapshot from the supplied PDF (November 2026), not a live feed, and it does not contain opening hours.
- **No streamed answers.** Answers are returned in one piece, so the page waits for the full response.
- **Default VM size.** `deploy.py` defaults to e2-small to save credits. That is too small for two inference replicas; use `--machine e2-standard-8` for AI work and stop the VM afterwards.
- **Database folder.** MariaDB uses the subfolder `/data/db/mariadb` of its LVM volume, because a fresh ext4 volume contains `lost+found`, which would stop MariaDB from initializing.
- **Local setup script.** `florida-poly-dining/scripts/setup.sh` creates passwords for local testing only. On GCP the startup script uses Secret Manager.

## Team

| Member | Main areas | Effort |
| --- | --- | --- |
| [TODO: name] | [TODO: for example infrastructure and deployment] | [TODO]% |
| [TODO: name] | [TODO: for example database and ingestion] | [TODO]% |
| [TODO: name] | [TODO: for example web, load balancing, tests] | [TODO]% |
| [TODO: name] | [TODO: for example AI inference and observability] | [TODO]% |

The contribution table must match the Git log.

Network, firewall and VM logic in `deploy.py` is adapted from the observability project's `deploy/gcp_setup.sh`.
