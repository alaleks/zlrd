<p align="center">
  <img src=".github/logo.svg" alt="zlrd" width="160"/>
</p>

# zlrd — fast terminal log viewer and crash monitor

<p align="center">
  <strong>Read large logs quickly and catch service crashes with one small binary.</strong><br/>
  A fast terminal log viewer, JSON/logfmt filter, and lightweight crash monitor written in Zig.<br/>
  No database, third-party runtime, or observability stack required.
</p>

<p align="center">
  <a href="https://github.com/alaleks/zlrd/releases"><img src="https://img.shields.io/github/v/release/alaleks/zlrd?color=blue&label=release&cacheSeconds=3600" alt="Release"></a>
  <a href="https://github.com/alaleks/zlrd/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/alaleks/zlrd/ci.yml?branch=master&label=ci" alt="CI"></a>
  <a href="https://github.com/alaleks/zlrd/actions/workflows/release.yml"><img src="https://img.shields.io/github/actions/workflow/status/alaleks/zlrd/release.yml?label=release" alt="Release build"></a>
  <a href="https://ziglang.org"><img src="https://img.shields.io/badge/zig-0.17.0-orange?logo=zig" alt="Zig 0.17.0"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey" alt="License"></a>
</p>

`zlrd` is a command-line log analyzer for developers and operators. It reads JSON,
bracketed, logfmt, and compressed `.gz` logs, follows files like `tail -F`,
highlights errors, expands embedded JSON or protobuf payloads, and can run as a
small service crash watcher with Telegram, Slack, Discord, webhook, JSONL, or
Prometheus integrations.

## Contents

- [Quick start](#quick-start)
- [Why zlrd](#why-zlrd-one-tool-instead-of-five)
- [Reading and filtering logs](#reading-and-filtering-logs)
- [Watching services](#watching-services---agent--zlrd-status)
- [Performance and resource usage](#performance--minimal-resource-footprint)
- [CLI reference](#cli-reference)
- [When to use something else](#when-to-use-something-else)
- [Contributing and license](#contributing--license)

## Choose a mode

| Need | Command | What you get |
| --- | --- | --- |
| Inspect or follow logs in a terminal | `zlrd app.log` | Filtering, colors, JSON expansion, timestamps, and live tailing |
| Use `zlrd` in a small image or script | `zlrd-lite app.log` | Reader features without the watcher and monitoring modules |
| Watch services and send crash alerts | `zlrd --agent ...` | Crash detection, stack traces, durable state, and alert sinks |

The full binary and `zlrd-lite` share the same reader behavior. Install either
one from Homebrew, apt, a release archive, or build both from source.

<p align="center">
  <img src=".github/demo.gif" alt="zlrd filtering and highlighting mixed JSON, bracketed, and logfmt logs" width="900"/><br/>
  <sub><a href=".github/demo.mp4">Watch HD MP4</a> · Recorded with <a href="demo/demo.tape">demo/demo.tape</a></sub>
</p>

| Throughput | Memory (32.6 h soak) | Binary | Reliability |
| :---: | :---: | :---: | :---: |
| **1.0 GB/s**<br/>`12.8×` faster than `jq` | **2.7 MB RAM**<br/>flat RSS · 3 threads · 6 fds | **~1.6 MB static**<br/>0 third-party deps | **704M lines · 0 lost**<br/>across 195 log rotations |

---

## Quick start

```bash
# macOS (Homebrew)
brew install alaleks/tap/zlrd          # full (reader + crash watcher + sidecar)
brew install alaleks/tap/zlrd-lite     # reader-only (~60% smaller)
```

```bash
# Try it right away
zlrd app.log                           # auto-detects JSON, [LEVEL], logfmt + expands nested JSON/protobuf
zlrd -l error --since 5m app.log       # last 5 minutes of errors, immune to time zones
zlrd -s "charge" app.log               # highlights matches inline AND inside expanded JSON blocks
zlrd -a -m normalized app.log          # collapses 10 000 noisy lines into unique root causes
```

<details>
<summary><strong>More install options (Linux apt, pre-built binaries, build from source)</strong></summary>

Two flavours ship in every release:

| Binary | Size | Includes | Best for |
| --- | --- | --- | --- |
| **`zlrd`** | full | reader **+ agent + sidecar + journal + kernel probes** | Crash alerts, `zlrd status`, `/metrics`, systemd journal |
| **`zlrd-lite`** | ~60% smaller | reader only (filter, tail, colour, expand, aggregate) | Fast `tail`/`grep`/`jq` replacement in the terminal |

### Linux — apt (Debian, Ubuntu)

```bash
sudo apt update && sudo apt install -y curl gpg
curl -fsSL "https://packages.buildkite.com/aleksandr-aleksandrov/zlrd/gpgkey" \
  | sudo gpg --dearmor -o /etc/apt/keyrings/aleksandr-aleksandrov_zlrd-archive-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/aleksandr-aleksandrov_zlrd-archive-keyring.gpg] https://packages.buildkite.com/aleksandr-aleksandrov/zlrd/any/ any main" \
  | sudo tee /etc/apt/sources.list.d/buildkite-aleksandr-aleksandrov-zlrd.list > /dev/null
sudo apt update && sudo apt install zlrd        # or: sudo apt install zlrd-lite
```

### Pre-built binaries

Download from [Releases](https://github.com/alaleks/zlrd/releases/latest) (SHA-256 hashes in `checksums.txt`):

| Platform | Full (`zlrd`) | Lite (`zlrd-lite`) |
| --- | --- | --- |
| macOS Apple Silicon | `zlrd-aarch64-macos.tar.gz` | `zlrd-lite-aarch64-macos.tar.gz` |
| macOS Intel | `zlrd-x86_64-macos.tar.gz` | `zlrd-lite-x86_64-macos.tar.gz` |
| Linux x86_64 | `zlrd-x86_64-linux.tar.gz` | `zlrd-lite-x86_64-linux.tar.gz` |
| Windows x86_64 | `zlrd-x86_64-windows.zip` | `zlrd-lite-x86_64-windows.zip` |

```bash
# Example: Linux x86_64 one-liner
curl -fsSL https://github.com/alaleks/zlrd/releases/latest/download/zlrd-x86_64-linux.tar.gz \
  | tar xz && sudo mv zlrd /usr/local/bin/
```

### Build from source

Requires **Zig 0.17.0** or later:

```bash
git clone https://github.com/alaleks/zlrd.git
cd zlrd
zig build -Doptimize=ReleaseFast
sudo install zig-out/bin/zlrd zig-out/bin/zlrd-lite /usr/local/bin/
```

</details>

---

## Why zlrd: one tool instead of five

| When you need to… | You used to run | With `zlrd` |
| --- | --- | --- |
| Follow live errors | `tail -F app.log \| grep -i error` | `zlrd -tl error app.log` |
| Filter errors across JSON, `[ERROR]`, `logfmt`, and `.gz` | `zcat app.log.gz \| jq 'select(.level=="error")'` *(breaks on non-JSON)* | `zlrd -l error app.log app.log.1.gz` |
| Drill into the last 5 minutes of an incident | `awk` + timezone math | `zlrd -l error --since 5m app.log` |
| Deduplicate 100k noisy errors into root causes | `sed … \| sort \| uniq -c \| sort -rn` | `zlrd -a -m normalized app.log` |
| Inspect escaped JSON or protobuf buried in a log string | copy-paste into `jq` / `protoc --decode_raw` | automatic — expanded & highlighted in place |
| Get notified when a service panics at 3 AM | cron + `grep panic:` + `curl` / Alertmanager proxy | `zlrd --agent --service api=app.log --alert-telegram="$T:$C"` |
| Check in the morning what crashed overnight | SSH, `less`, scroll | `zlrd status` |

---

## Performance & minimal resource footprint

Measured with [`bench/vs-tools.sh`](bench/vs-tools.sh) on Darwin arm64 (40.4 MB / 400k lines of mixed JSON + bracketed + logfmt; output written to a real file, never `/dev/null`). This run used the post-optimization build and the best of five warm-cache runs.

```text
Filter errors on JSONL (22 298 matches — identical JSON output)
  zlrd -l error --output json  ██                        18 ms  (1 178 MB/s · 14.4×)
  grep '"level":"error"'       ██                        23 ms  (  922 MB/s · substring only)
  jq 'select(.level=="error")' ██████████████████████  259 ms  (   82 MB/s · 1.0×)

Group repeated lines (17.2 MB → 160 distinct groups)
  zlrd -a                      ██                        75 ms  ( 3.8×)
  awk hash table               ███████████████████     284 ms  ( 1.1×)
  sort | uniq -c | sort -rn    ████████████████████████ 317 ms  ( 1.0×)

Plain substring search (40.4 MB)
  zlrd -s                      ████████████             25 ms  ( 1.6×)
  GNU grep                     ████████████████████████ 40 ms  ( 1.0×)
```

| Workload | `zlrd` | Baseline | Result |
| --- | ---: | ---: | --- |
| Mixed-format level filter (`JSON` + `[ERROR]` + `logfmt`) | **21 ms** | `grep` 28 ms · `jq` fails | **3× more errors found** (66 787 vs 22 298) |
| Pure JSONL level filter (`--output json`) | **18 ms** | `jq` 259 ms | **14.4× faster** (**1 178 MB/s**) |
| Grouping repeated lines (`-a`) | **75 ms** | `awk` 284 ms · `sort\|uniq` 317 ms | **3.8–4.2× faster** |
| Substring search (`-s`) | **25 ms** | GNU `grep` 40 ms | **1.6× faster** |

### Built to run on tiny boxes: 2.7 MB RAM over 704 million lines

A typical log stack (Promtail/Vector + Loki/Prometheus + Alertmanager) takes **300 MB–1.5 GB RAM** before the first line arrives. `zlrd --agent` was soak-tested on a **1-vCPU Linux 6.8 x86_64 VM** (ReleaseFast, musl) for **32.6 hours** at ~6 000 lines/s with log rotation every 10 minutes:

| Metric | Measured |
| --- | --- |
| Lines written / counted | **704 457 011 / 704 457 011** — zero lost, zero doubled |
| Rotations followed | **195** (`mv`+create, `copytruncate`, delete+recreate, `mv`+gzip) |
| Resident memory (RSS) | **1.9 MB** at start → **2.72 MB** flat for the last 21 h (~455M lines) |
| Open fds / threads | **6–7 fds** / **3 threads** for the entire run |
| Hostile input peak RSS (1 MiB lines, 32 MiB random bytes, broken JSON, NULs) | **2.5 MB** (reader) / **2.1 MB** (agent) |

<details>
<summary><strong>How it stays fast & honest caveats (parallel scan, SIMD, .gz trade-off)</strong></summary>

- **Parallel line-aligned scan:** `grep`, `awk`, and `jq` are single-threaded. For seekable files ≥ 4 MB, `zlrd` splits input at line boundaries across cores, filters/formats in parallel, and writes chunks back in exact original order (byte-for-byte identical to the serial path). Peak memory stays bounded by one chunk per worker, not the file size.
- **SIMD parsing & zero hidden allocations:** vectorised scanning for JSON strings, levels, timestamps, and literal ANSI stripping; fixed scratch buffers for nested JSON/protobuf decoding and stack-trace capture.
- **Honest benchmark rules:** output goes to a real file (never `/dev/null`, where GNU `grep` short-circuits like `-q`), and every row verifies exact output line counts.
- **Where `zlrd` is slower:** reading `.gz` files takes about 190 ms vs `gzcat | grep` at 42 ms. A shell pipe splits decompression and search across two processes on two cores, while `.gz` cannot be split for parallel scanning without decompressing first. Full-file formatting of 400k records takes 30 ms vs `cat` at 19 ms (`wc -l` takes 39 ms).

</details>

---

## Reading and filtering logs

Run `zlrd` with no file arguments to read every `*.log` and `*.log.gz` in the current directory. Formats (`JSON`, `[LEVEL]`, `logfmt`) are auto-detected per line and styled with a clear visual hierarchy:

- **Bold level badges** and **warm amber `-s` highlights** (inline *and* inside expanded JSON blocks, with terminal BCE cleanup so wrapped matches never bleed colour across empty lines).
- **Semantic field focus** in JSON & logfmt: `msg`/`message` in bright default foreground, `error`/`err` in soft coral, `time`/`timestamp`/`date`/`ts` muted, structural punctuation dimmed, numbers in warm amber.
- **Per-background palettes** (`--theme auto|dark|light`) tuned to clear WCAG 4.5:1 contrast, plus automatic `NO_COLOR` / non-TTY detection.
- **Embedded payloads**: escaped JSON *and* raw protobuf wire bytes inside log strings are automatically decoded and pretty-printed underneath the line (disable with `--no-expand-json`).
- **Timezone-immune `--since`**: `--since 5m` anchors on the **newest timestamp in the log**, not the wall clock — so it works on rotated logs from last week and across time zones. Add `--assume-sorted-timestamps` to binary-search huge sorted files.

```bash
zlrd -l error,warn app.log                             # filter levels across all formats
zlrd -s "connection|timeout" app.log                   # OR search (use & for AND, regex supported)
zlrd -d 2026-08-26 --from 09:00 --to 09:30 app.log     # exact incident window
zlrd --since 5m app.log                                # last 5 minutes of the log
zlrd -tl error app.log                                 # real-time follow (tail -F + filter)
zlrd -a -m normalized app.log                          # group recurring patterns (digits → #, dates → <date>)
zlrd --output json app.log.gz | jq .                   # clean JSONL pipeline from compressed logs
```

<details>
<summary><strong>Supported formats & aggregation modes</strong></summary>

### Formats auto-detected per line
- **JSON**: `{"time":"2026-08-26T10:00:00Z","level":"error","msg":"connection refused"}`
- **Bracketed plain text**: `2026-08-26 10:00:00 [ERROR] connection refused`
- **logfmt**: `time=2026-08-26T10:00:00Z level=error msg="connection refused" bytes=2931`

Recognized level keys: `level`, `severity`, `lvl` (plus bare tokens like `INF`/`WRN`/`ERR` and non-OK gRPC status lines). Recognized timestamp keys: `time`, `timestamp`, `date`, `ts`.

### Aggregation modes (`-a -m <mode>`)

| Mode | Groups by | Use case |
| --- | --- | --- |
| `exact` | full line | Count identical lines |
| `level-message` | level + extracted message | Same message, any timestamp |
| `json-message` | JSON `message`/`msg` field only | Compare message text across runs |
| `normalized` | lowercased, digits → `#`, dates → `<date>` | Collapse noisy IDs into root causes |

</details>

---

## Watching services (`--agent` & `zlrd status`)

Point `zlrd --agent` at your log files (or Linux `systemd` units). It catches panics and aborts from **Go, Rust, Python, Java/Kotlin, C/C++/glibc**, or custom `--crash-marker` regexes, captures the full stack trace in a fixed 4 KiB buffer (zero per-line heap allocations), tells a crash apart from a restart, and sends alerts straight to **Telegram, Slack, Discord, webhooks, or JSONL** — with durable state on disk.

```bash
zlrd --agent \
     --service api=/var/log/api.log \
     --alert-telegram="$BOT_TOKEN:$CHAT_ID" \
     /var/log/api.log
```

No port is opened, no scrape target, no Alertmanager, no templating proxy. When `api` panics, this lands in your chat:

```text
🔴 api crashed
go_panic · /var/log/api.log · pid 4192
panic: runtime error: invalid memory address or nil pointer dereference

    goroutine 1 [running]:
    main.(*Server).handle(0x0, {0x14000112000, 0x1f})
            /src/api/server.go:142 +0x24
    main.main()
            /src/api/main.go:31 +0x88

crashes: 3 · restarts: 1
```

And in the morning — even if the agent is no longer running:

```console
$ zlrd status

SERVICE  CRASHES  RESTARTS  LAST CRASH
api            3         1  4h ago   go_panic
worker         0         2  -

last crash api · 4h ago (2026-09-06 03:12:44 UTC)
  panic: runtime error: invalid memory address or nil pointer dereference
  goroutine 1 [running]:
  main.(*Server).handle(0x0, {0x14000112000, 0x1f})
      /src/api/server.go:142 +0x24
```

```text
                 ┌──────────────────────────────────────────────┐
                 │                 zlrd --agent                 │
                 │                                              │      ──▶ Telegram / Slack / Discord
  log file  ──▶  │  watcher  ──▶  crash detector  ──▶           │      ──▶ stderr / JSONL file
  journal   ──▶  │ (per-line)     + rule engine       alert     │  ──▶ ──▶ webhook (retry + spool + HMAC)
  kernel    ──▶  │                                  dispatcher  │      ──▶ OTLP/HTTP sidecar
                 │                     │                        │
                 │                     ▼                        │
                 │              state file  ──▶  zlrd status    │
                 │  ‥‥‥‥‥‥‥‥‥‥ optional ‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥‥  │
                 │  atomic counters ──▶ HTTP server (/metrics)  │  ──▶ Prometheus
                 └──────────────────────────────────────────────┘
```

### Detailed watcher guides

<details>
<summary><strong>TOML config file (<code>--config</code>)</strong></summary>

Store any long command line in TOML. Keys are long flag names without `--`; repeatable flags take arrays; CLI flags override the file:

```toml
# /etc/zlrd/agent.toml
agent            = true
host-id          = "web-01"
file             = ["/var/log/api.log", "/var/log/gateway.log"]
service          = ["api=/var/log/api.log", "gw=/var/log/gateway.log"]
alert-error-rate = "10/60s"
alert-regex      = ["connection refused:5/60s"]
alert-first-seen = true
alert-telegram   = ["123456:AAH-token:-1001234567890"]
webhook-secret   = "change-me"
```

```bash
zlrd --config /etc/zlrd/agent.toml
zlrd --config /etc/zlrd/agent.toml --alert-error-rate=50/60s   # CLI flag wins
```

</details>

<details>
<summary><strong>Service crash tracking, stack-trace capture & stop vs. restart</strong></summary>

### Built-in crash markers (extendable with `--crash-marker '<regex>'`)

| Language / shape | Marker pattern |
| --- | --- |
| Go — panic | `panic: ` |
| Go — runtime throw | `fatal error: `, `runtime: out of memory`, `[signal SIG…]` |
| Rust | `thread '…' panicked at ` |
| Python | `Traceback (most recent call last):` |
| Java / Kotlin | `Exception in thread ` |
| C / C++ / glibc | `terminate called `, `*** stack smashing detected ***`, `double free or corruption`, `free(): invalid pointer`, `malloc(): corrupted top size` |
| Shell reap | `Segmentation fault (core dumped)`, `Aborted (core dumped)` |
| JSON / logfmt | detected `level=fatal` or `level=panic` |

Markers only fire at line start or message start (after `:`, `]`, or `|`), and never on log lines with level below `error` (so `"msg":"recovered from panic: …"` at `info` won't false-alarm). Custom `--crash-marker` patterns always apply.

### Stack-trace capture
Captures continuation lines into a fixed 4 KiB / 32-line buffer per service (zero per-line heap activity), including indented Python/Java frames, `goroutine ` / `[signal ` / `Caused by:` / `0x` / `stack backtrace:`, plus Go's flush-left frame grammar across blank goroutine separators.

### Stop vs. restart (file-level signals, no PID guessing)
- **`service_restart`**: inode changed under the path (rotation or respawn writing a fresh file).
- **`service_stop`**: log goes silent for 30 s after a crash event.
- **`service_crash`**: crash marker matched, with captured stack trace and parsed `pid`.

### Service event JSON payload

```json
{
  "host": "web-01",
  "ts_ms": 1781552666549,
  "kind": "service_crash",
  "service": "api",
  "file": "/var/log/api.log",
  "marker": "go_panic",
  "pid": 1234,
  "crash_count": 1,
  "restart_count": 0,
  "detail": "panic: nil pointer dereference",
  "stack_trace": "goroutine 1 [running]:\n\tmain.crash(0x0)\n\t\t/app/main.go:42\n"
}
```

</details>

<details>
<summary><strong>Alert rules, chat sinks (Telegram / Slack / Discord) & durable state</strong></summary>

### Alert rules (windowed, latched per epoch)
- `--alert-error-rate <N/Ws>` — more than N `error|fatal|panic` lines in window W (`ms`, `s`, `m`, `h`), e.g. `10/60s`.
- `--alert-regex <pattern>:<N/Ws>` — regex hit-rate (repeatable; splits on last `:`), e.g. `'5\d\d HTTP:50/60s'`.
- `--alert-first-seen` — fires once per novel normalized error signature (persisted in state across restarts).
- `--alert-silence <Ws>` — heartbeat alert if no line arrives in window W.

### Alert sinks (combinable; defaults to stderr if none set)

| Flag | Sink |
| --- | --- |
| `--alert-telegram <token:chat>` | Native Telegram bot message (splits on last `:`; supports negative group IDs & `@channel`) |
| `--alert-slack <url>` | Native Slack mrkdwn block |
| `--alert-discord <url>` | Native Discord coloured embed (matches reader level colours) |
| `--alert-webhook <url>` | Generic HTTP POST JSON |
| `--alert-file <path>` | Append-only JSONL |
| `--alert-stderr` | One JSON document per line to stderr |
| `--alert-exit` | Exit non-zero on first alert (CI / one-shot) |

Long traces are trimmed cleanly to each chat API's limit (Telegram 4096, Slack 3000, Discord 2000), and log text is escaped per channel so hostile log lines cannot break formatting.

### Alert payload schema (rule events)

```json
{
  "host": "web-01",
  "ts_ms": 1781458814344,
  "kind": "error_rate",
  "rule_id": "error_rate",
  "file": "/var/log/app.log",
  "threshold": { "count": 10, "window_ms": 60000 },
  "observed_count": 12,
  "line": "{\"level\":\"error\",\"msg\":\"boom\"}"
}
```

### Durable state (`zlrd status`)
Path resolution order: `--state <path>` → `$ZLRD_STATE` → `$XDG_STATE_HOME/zlrd/state.json` → `~/.local/state/zlrd/state.json` (Windows: `%LOCALAPPDATA%\zlrd\state.json`). Disable with `--no-state`.
- Crashes flush immediately; other events coalesce; writes are atomic rename-over-target.
- Bounded on disk (64 recent events, 64 services, 4096 signatures, 4 KiB trace) and plain JSON (`jq .` works directly).

</details>

<details>
<summary><strong>Linux: native systemd journal (<code>--journal-unit</code>) & kernel probes (<code>--kernel-probes</code>)</strong></summary>

### systemd journal sources (Linux)

```bash
zlrd --agent \
     --journal-unit=api='myapp.service' \
     --journal-unit=workers='myapp@*.service'
```

Reads `system.journal` natively via `inotify` (no `journalctl` subprocess unless the journal directory is inaccessible). Deduplicates systemd's double death notices (`Main process exited…` + `Failed with result…`) into one alert, drops routine lifecycle noise (`Started`/`Stopped`), and works with no positional log files.

### Kernel-level probes (Linux)

| Backend | Catches | Requirements |
| --- | --- | --- |
| `pstore` | Prior-boot kernel panic (`/sys/fs/pstore/`, `TAINT_DIE`) | Linux, pstore enabled |
| `kmsg` | Global & cgroup OOM kills, x86_64 segfaults | `/dev/kmsg` (`CAP_SYSLOG` or `adm` group) |
| `ebpf` | OOM via `oom:mark_victim` tracepoint | Linux ≥ 5.8, `zig build -Dwith-ebpf=true`, `CAP_BPF` + `CAP_PERFMON` + `CAP_DAC_READ_SEARCH` |

OOM events seen by both `kmsg` and `ebpf` are reported once.

</details>

<details>
<summary><strong>Webhooks (retries, disk spool, HMAC), OTLP sidecar & optional Prometheus <code>/metrics</code></strong></summary>

### Webhook delivery & signing
- Retries transport errors, `408`, `429`, `5xx` with exponential backoff (`1s → 2s → 4s → 8s → 16s`) on a background thread (never blocks log watching).
- After 6 failures (or on shutdown), undelivered alerts park on disk in `webhooks.spool` (mode `0600`, capped at 1 MiB) and retry every minute across restarts.
- `--webhook-secret <key>` signs every raw body with `X-Zlrd-Signature: sha256=<hmac-sha256>`. `--webhook-header 'K: V'` attaches custom headers.

### OTLP/HTTP sidecar (`--sidecar`)

```bash
zlrd --agent --alert-first-seen \
  --sidecar https://otel.internal:4318 \
  --sidecar-header 'Authorization: Bearer <token>' \
  /var/log/app.log
```

Exports alerts as OTLP logs (`/v1/logs`) and counters as OTLP metrics (`/v1/metrics`) over HTTPS protobuf+gzip. Configurable with `--sidecar-flush-interval` (default `5s`), `--sidecar-batch-size` (default `1024`), and `--sidecar-ca <pem>`. Failed batches re-queue for the next flush (at-least-once delivery; verified 340/340 records delivered across collector outages).

### Optional Prometheus `/metrics` endpoint
Off by default (no port opened). Enable with `--metrics-token <secret>` (binds `127.0.0.1:9100`, override with `--listen`). Uses constant-time Bearer token comparison.
- Routes: `GET /metrics` (Prometheus text), `GET /metrics.json` (JSON snapshot), `GET /healthz` (`ok`, no auth).
- Exposes `zlrd_up`, `zlrd_uptime_seconds`, `zlrd_files_watched`, `zlrd_lines_total{level}`, `zlrd_bytes_total`, `zlrd_alerts_fired_total{rule}`, `zlrd_http_requests_total{route,code}`, `zlrd_file_rotation_total`, `zlrd_service_crashes_total{service}`, `zlrd_service_restarts_total{service}`, `zlrd_kernel_events_total{kind}`, `zlrd_build_info{version}`.
- Ready-to-run Prometheus + Alertmanager + Grafana stack included in [`deploy/`](deploy/README.md).

</details>

<details>
<summary><strong>Production <code>systemd</code> unit</strong></summary>

```ini
# /etc/systemd/system/zlrd-agent.service
[Unit]
Description=zlrd log watcher
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/zlrd/env
StateDirectory=zlrd
LogsDirectory=zlrd
Environment=ZLRD_STATE=/var/lib/zlrd/state.json
ExecStart=/usr/local/bin/zlrd --agent \
  --service=api=/var/log/app.log \
  --alert-error-rate=20/60s \
  --alert-regex=panic:1/30s \
  --alert-first-seen \
  --alert-silence=300s \
  --alert-file=/var/log/zlrd/alerts.jsonl \
  --alert-telegram=${ZLRD_TELEGRAM} \
  /var/log/app.log /var/log/gateway.log
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
ProtectSystem=strict
DynamicUser=true
SupplementaryGroups=adm
# Only with --kernel-probes:
# AmbientCapabilities=CAP_SYSLOG
# CapabilityBoundingSet=CAP_SYSLOG

[Install]
WantedBy=multi-user.target
```

- Follows log rotations by path (`mv`+create, delete+recreate, `.gz`, `copytruncate`) and waits for files that do not exist yet at boot.
- `SIGTERM`/`SIGINT` cleanly parks queued webhooks in the spool and flushes state.

</details>

---

## CLI reference

<details>
<summary><strong>All flags (reader, agent, status, service/kernel, sidecar, build)</strong></summary>

### Reader options

| Flag | Value | Description |
| --- | --- | --- |
| `-f, --file` | `<path>` | Log file (repeatable) |
| `-s, --search` | `<text>` | Search expression (`\|` = OR, `&` = AND, regex supported) |
| `-l, --level` | `<list>` | Comma-separated levels (`trace,debug,info,warn,error,fatal,panic`); repeatable |
| `-d, --date` | `<date>` | `YYYY-MM-DD` or `YYYY-MM-DD..YYYY-MM-DD` |
| `--from` / `--to` | `<time>` | Time range (`HH:MM` or `HH:MM:SS`) |
| `--since` | `<window>` | Last `5m` / `90s` / `2h` / `7d` relative to newest record |
| `--assume-sorted-timestamps` | | Binary-search `--since` on strictly sorted, fully timestamped logs |
| `--output` | `json` | Output JSONL for piping into `jq` |
| `--color` | `auto\|always\|never` | Colour mode (`auto` honours `NO_COLOR` & TTY) |
| `--theme` | `auto\|dark\|light` | Palette tuned for background (`ZLRD_THEME`, `COLORFGBG`, default `dark`) |
| `--no-expand-json` | | Do not expand JSON/protobuf payloads found inside messages |
| `-t, --tail` | | Follow file in real time |
| `-n, --num-lines` | `<num>` | Paginate N lines per page |
| `-a, --aggregate` | | Group matched lines |
| `-m, --aggregate-mode` | `<mode>` | `exact` · `level-message` · `json-message` · `normalized` |
| `-v, --version` / `-h, --help` | | Print version / help |

### Agent, status, service/kernel & sidecar options

| Flag | Value | Description |
| --- | --- | --- |
| `--agent` | | Run as background watcher |
| `zlrd status` / `--status` | | Print crash/restart summary from state file and exit |
| `--config` | `<path>` | TOML config file (CLI flags override) |
| `--service` | `<NAME=PATH>` | Bind service name to log file (repeatable) |
| `--crash-marker` | `<regex>` | Extra crash regex extending built-in markers (repeatable) |
| `--journal-unit` | `<NAME=PAT>` | Watch Linux systemd journal unit / glob natively (repeatable) |
| `--kernel-probes` | | Detect Linux OOM / segfault / prior-boot panic |
| `--alert-error-rate` | `<N/Ws>` | Error spike threshold (e.g. `10/60s`) |
| `--alert-regex` | `<pat:N/Ws>` | Regex hit-rate threshold (repeatable) |
| `--alert-first-seen` | | Alert on novel normalized error signatures |
| `--alert-silence` | `<Ws>` | Heartbeat alert when no lines arrive in window |
| `--alert-telegram` | `<token:chat>` | Native Telegram bot alert (repeatable) |
| `--alert-slack` / `--alert-discord` | `<url>` | Native Slack / Discord webhook (repeatable) |
| `--alert-webhook` | `<url>` | Generic JSON HTTP POST webhook (repeatable) |
| `--webhook-header` / `--webhook-secret` | `<K:V>` / `<key>` | Custom webhook headers / HMAC-SHA256 signing |
| `--alert-stderr` / `--alert-file` / `--alert-exit` | | Stderr JSON / append JSONL / exit non-zero on first alert |
| `--host-id` | `<name>` | `host` field on alerts (default: hostname) |
| `--state` / `--no-state` | `<path>` | State file path / disable on-disk state |
| `--metrics-token` / `--listen` | `<tok>` / `<addr>` | Enable optional Prometheus `/metrics` (default `127.0.0.1:9100`) |
| `--sidecar` | `<url>` | OTLP/HTTP collector base URL (`https://` only) |
| `--sidecar-header` / `--sidecar-ca` | `<K:V>` / `<pem>` | Extra OTLP headers / extra trusted PEM CA |
| `--sidecar-flush-interval` / `--sidecar-batch-size` | `<dur>` / `<N>` | OTLP flush cadence (`5s`) / queue cap (`1024`) |
| `-Dwith-ebpf=true` *(build flag)* | `false` | Compile in Linux eBPF OOM probe backend |

</details>

---

## When to use something else

- **Full observability stack (Loki, Datadog, Grafana Cloud):** if you already run one across a fleet, keep using it — `zlrd` is built for the single-box / small-fleet case where running a 1 GB stack is overkill (or as a tiny local viewer + OTLP sidecar).
- **`ripgrep`:** still the right tool for pure raw-byte search with no log structure.
- **`lnav` / `angle-grinder`:** great when you want interactive SQL or complex aggregation pipelines over logs; `zlrd` stays a single ~1.6 MB binary that also watches services in the background.

## What's next

- [ ] Windows Event Log (`.evtx`) BinXml & template-table decoding (container reader already in-tree)
- [ ] Structured field filters (`--where status=500`)
- [ ] Optional schema hint for decoded protobuf payloads so field numbers get names

## Contributing & License

Pull requests and bug reports are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) and [CLA.md](CLA.md). Run `zig fmt src/` and `zig build test` before opening a PR.

Licensed under [MIT](LICENSE).
