# Memory sizing for CPU inference

How the memory limits in `compose.ai.yml` and the VM size were chosen, how to measure them, and how
to reproduce the out-of-memory (OOM) demonstration. Numbers marked **estimate** are calculated from
the model architecture; numbers marked **measured** come from the commands in
[How to measure](#how-to-measure) and must be pasted in from `tests/results/` before submission.

## Decision

| Item | Value | Basis |
| --- | --- | --- |
| Answer model | `qwen2.5:1.5b-instruct`, Q4_K_M, 1.54 B parameters | `docs/ai-model-selection.md` |
| Embedding model | `nomic-embed-text:v1.5`, F16, 137 M parameters | `docs/ai-model-selection.md` |
| Inference container limit | 4 GiB memory, 2 CPUs per replica, 2 replicas | estimate below, about 2x the expected need |
| VM | `e2-standard-4` (4 vCPU, 16 GiB) | sum of all container limits below fits with headroom |
| Context window used | `num_ctx = 2048` (`OLLAMA_CONTEXT_LENGTH`), `num_predict = 200` | keeps the KV cache small; prompt = instructions + question + 4 retrieved chunks + answer |

## Memory calculation for one inference replica (estimate)

A replica serves both models: the chat model for answers and the embedding model for questions
(`OLLAMA_NUM_PARALLEL=1`, so one request is processed at a time).

```
total = model weights + KV cache + compute buffers + runtime overhead
```

| Part | Chat model (Qwen2.5 1.5B) | Embedding model (nomic v1.5) | How it was obtained |
| --- | --- | --- | --- |
| Weights | 986 MB = 940 MiB | 274 MB = 261 MiB | file sizes reported by `ollama list` (measured) |
| KV cache at 2048 tokens | 56 MiB | up to about 72 MiB | formula below |
| Compute buffers (scratch for one batch) | about 150-300 MiB | about 50 MiB | estimate; replace with measurement |
| Ollama server + runner process | about 150-300 MiB (shared by both models) | | estimate; replace with measurement |

KV cache per token = 2 (keys and values) x layers x KV heads x head size x bytes per value.

* Qwen2.5-1.5B: 28 layers, 2 KV heads, head size 128, 16-bit values:
  2 x 28 x 2 x 128 x 2 B = 28,672 B (28 KiB) per token; x 2048 tokens = **56 MiB**.
* nomic-embed-text v1.5 (BERT-style, 12 layers, 12 heads, head size 64):
  2 x 12 x 12 x 64 x 2 B = 36,864 B per token; x 2048 tokens = **about 72 MiB** upper bound.

**Expected resident memory with both models loaded: about 1.7-2.1 GiB (estimate).**
The 4 GiB limit leaves roughly 2x headroom for longer prompts, a second model being loaded while
the first is still resident, and page cache of the memory-mapped weights, which counts against the
container limit. A limit below the weights plus working memory (see the OOM demonstration) gets the
process killed by the kernel.

## Budget for the whole VM (limits from the Compose files)

| Container | Count | Memory limit each | Total |
| --- | --- | --- | --- |
| Ollama replica | 2 | 4 GiB | 8 GiB |
| Web | 3 to 6 | 512 MiB | 1.5 to 3 GiB |
| MariaDB | 1 | 1 GiB | 1 GiB |
| Nginx | 1 | 256 MiB | 0.25 GiB |
| Prometheus, Grafana, node-exporter | 3 | 512, 512, 128 MiB | 1.1 GiB |
| **Worst case, all at limit, 6 web** | | | **13.4 GiB** |
| Operating system and Docker daemon | | about 1 GiB | |
| **Total** | | | **about 14.4 GiB of 16 GiB** |

So `e2-standard-4` fits even if every container used its full limit at the same moment. An
`e2-standard-2` (8 GiB) does not fit the limits and is not used. The shared `e2-small` (2 GiB) cannot
even run one replica: during setup the VM reported 1.9 GiB total and 1.3 GiB available (measured),
which is why the team arranged a 4 vCPU / 16 GiB window for testing.

CPU limits add up to more than the VM has (1 + 2 x 2 + up to 6 x 0.5 + 0.5 + 0.5 + 0.25 + 0.5 =
about 9.75 vCPU against 4). CPU limits are caps, not reservations, so this is allowed, and the web
and database tiers are mostly idle while the two replicas generate. Under load the replicas share the
4 vCPUs, which is the CPU bottleneck the AI load test reports.

## How to measure

Run these on the VM and paste the results into the table below and the report.

1. **Idle and loaded memory per container.** In a second window, sample while the AI load test runs:
   ```bash
   watch -n 2 'sudo docker stats --no-stream --format "table {{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.CPUPerc}}"'
   ```
   Also `free -h` for the whole VM, and `sudo docker stats --no-stream` after the test for the peak.
2. **AI load test (1, 5 and 10 users):**
   ```bash
   python3 tests/ai_load.py --note "built with <AI tool and prompt>"
   ```
   Produces `tests/results/ai_load-<time>.log/.csv/.json/.svg` with latency p50 and p95, tokens per
   second, time to first token, error rate and throughput.
3. **Peak memory of one container under the real limit and the OOM demonstration:**
   ```bash
   sudo bash scripts/oom_demo.sh --yes
   ```
   Produces `tests/results/oom-<time>.log`.

### Measured values (fill in from the logs)

| Quantity | Estimate | Measured | Source |
| --- | --- | --- | --- |
| Chat model weights on disk | 986 MB | 986 MB | `ollama list` |
| Peak memory of one replica, chat prompt only | about 1.5 GiB | _fill in_ | `oom_demo.sh` log, "peak memory" |
| Memory of one replica during the 10-user test | about 2 GiB | _fill in_ | `docker stats` |
| Time to first token, 1 user (p50) | n/a | _fill in_ s | `ai_load` log |
| Tokens per second, 1 user | n/a | _fill in_ | `ai_load` log |
| Tokens per second, 10 users | n/a | _fill in_ | `ai_load` log |
| Answer latency p95, 10 users | n/a | _fill in_ s | `ai_load` log |

If a measured peak is above about 70% of the limit, raise the limit; if it is far below, the limit
can be lowered.

## Out-of-memory demonstration

`scripts/oom_demo.sh` starts a temporary container, `ollama-oomtest`, from the same image and model
folder as the production replicas (production is not touched) and asks it one question.

1. **Too small.** It tries limits of 384 MiB, 256 MiB and then 128 MiB, with swap disabled, until the
   kernel kills the process. Evidence it prints and saves:
   * `docker inspect` shows `OOMKilled=true` (and often `ExitCode=137`);
   * `dmesg -T` and `journalctl -k` show lines such as `Memory cgroup out of memory: Killed process ...`;
   * the question returns an error instead of an answer.
2. **The fix.** The same question with the real limit (4 GiB) succeeds, `OOMKilled=false`, and the
   script prints the container's peak memory, which is the number used to justify the limit above.

In production the same event shows up as a replica restarting (restart policy `unless-stopped`) while
Nginx sends requests to the other replica; see the AI failover test.

## AI load test thresholds

The AI load test passes a level when the error rate is at most **5%** and p95 latency is at most
**60 s** (`tests/ai_load.py`, adjustable with `--max-error-rate` and `--max-p95`).

* An error is any answer that is not HTTP 200 with a non-empty answer. HTTP 429 from the rate limiter
  is retried and counted separately, because the rate limit has its own test.
* 60 s is about the longest a person waits for a chat answer, and it is well inside the 300 s Nginx
  read timeout. CPU inference of a 1.5 B model is expected to take seconds, so 60 s still leaves room
  for queuing when more users than replicas ask at once.
* 5% allows for a rare timeout without hiding a systematic fault.

## Known limitations

* **Hallucination and small-model quality.** A 1.5 B model can state wrong facts. The prompt tells it
  to answer only from the numbered passages and to cite them; sources are shown with every answer.
* **Context length.** The window is 2048 tokens, and only the top 4 chunks (`TOP_K`) are retrieved.
  Questions that need many rows, such as "how many items contain X", can be answered wrongly.
* **CPU throughput.** Two replicas with one parallel slot each serve two answers at a time, so
  concurrency beyond two queues. This is the bottleneck the AI load test measures.

## Sources

* Qwen2.5-1.5B-Instruct model card: https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct (Apache-2.0)
* Ollama library page: https://ollama.com/library/qwen2.5:1.5b-instruct
* nomic-embed-text v1.5 model card: https://huggingface.co/nomic-ai/nomic-embed-text-v1.5 (Apache-2.0)
* Docker resource constraints (memory limits, OOM): https://docs.docker.com/engine/containers/resource_constraints/