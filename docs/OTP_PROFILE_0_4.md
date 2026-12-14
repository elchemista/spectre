# Profiling memory and OTP processes

Measure representative workloads in an isolated VM. Record process memory,
referenced binaries, reductions, mailbox lengths, ETS ownership and row counts.
Compare warmed steady-state samples and cleanup after owners stop. Full GC and
tracing affect timing; use them for diagnosis rather than production polling.

## Domain working set

Without a projection adapter, the Domain keeps its complete projection in RAM.
With Ledger's PostgreSQL projection, commands load their required records,
commit changed rows and release historical records. Active authority, Duties
and the relevant proof closure remain in scope. Full-history views can
materialize history temporarily. [Domain storage](DOMAIN_STORAGE.md) describes
the contract and recovery behavior.

A local finite probe on Elixir 1.20.4 / OTP 29, with four schedulers, measured:

| Workload | Completed records/effects | Domain memory after full GC |
| --- | --- | --- |
| Observations with 2 KiB input | 16 / 256 / 1,024 | 21,752 / 21,752 / 21,752 B |
| Completed governed effects | 8 / 64 / 128 | 21,752 / 21,752 / 21,752 B |

The effect sample used `history_limit: 2` and `max_seen_events: 16` for its warmed
Server coordination cache. The default cache fills differently. These figures
measure process memory, not total database or VM allocation. Sampled peaks were
higher; cold recovery still reads canonical history and rebuilds derived rows.

A separate two-Domain approval probe returned from 237 live processes after
load to its 218-process baseline after teardown. Gates and Store query workers
had no pending tasks. This is evidence for those workloads, not a proof of
unbounded uptime or absence of every leak.

## Compression and hibernation

The ExGAM ETS history adapter already supports `compressed: true`. A 1,000-event synthetic
probe reduced reported ETS allocation from 2,437,208 to 1,058,112 bytes. This
excludes some off-heap binary storage and trades CPU work for space; benchmark
your payloads before choosing it.

Server `hibernate_after: 100` reduced one idle Runtime sample from 143,048 to
4,472 bytes; it woke and handled another input. Hibernation compacts an idle
process. It does not passivate a Domain or discard application state, and
frequent polling prevents a long idle period.

## Reproduce workload profiles

### AgentServer Activities

Run each command in its own VM from the Core checkout. For disk measurements
set `TMPDIR` to a directory on the target filesystem. On some hosts `/tmp`
is a RAM filesystem.

```sh
mkdir -p tmp
ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs turns 100 5
PROFILE_WINDOW=mixed ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs turns 100 5
TMPDIR="$PWD/tmp" ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs turns_disk 100 3
ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 64 12
PROFILE_WINDOW=small ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 1024 12
TMPDIR="$PWD/tmp" ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs disk 16
```

`ram` and `disk` open a foreground wait, hold two provider workers while
serving unrelated Root turns, then repeat start/cancel cycles in batches.
Each sample follows 24 timed Root turns and 100 ms of settling time.
`turns` and `turns_disk` fill the real deduplication and history windows
before measuring batches of Root replies. The numeric arguments give the
cycles or turns per batch, then the batch count (default 3).

`PROFILE_WINDOW` accepts `default` (history 50, seen IDs 4,096), `mixed`
(the same limits plus one short external delivery before each timed batch),
`seen_default` (8 and 4,096) and `small` (8 and 16). The mixed profile
checks that the external event remains in the window. Keep batches short
enough for this check. `PROFILE_GC=forced` collects the observer and
additional processes before memory readings. Automatic GC is the default.

#### Server deduplication window in 0.5.2

Before 0.5.2 each checkpoint encoded the entire membership map and ordered
list. The Server now caches their v1 encodings. Binary keys sort by encoded
length first, so a rolling update can search just the relevant length groups.
The full encoder remains the reference for irregular windows and limit errors.

The original comparison used Elixir 1.20.4 / OTP 29, two schedulers, an
ephemeral store and automatic GC. Each number is the median of five
100-turn batches. These runs preceded the mixed-length optimization.

| Window | Root reply p50, 0.5.1 → 0.5.2 | Root reductions per turn, 0.5.1 → 0.5.2 | Root checkpoint |
| --- | ---: | ---: | ---: |
| `default` (50 / 4,096) | 60.7 ms → 4.0 ms | 2,647,340 → 153,633 | 337.4 KiB |
| `seen_default` (8 / 4,096) | 61.9 ms → 3.0 ms | 2,588,093 → 93,653 | 333.5 KiB |
| `small` (8 / 16) | 1.38 ms → 1.40 ms | 61,286 → 58,902 | 2.8 KiB |

Store updates per Root turn fell from 13 to 12 because a detached memory
flush no longer writes another revision. At cycle 768 of `ram 64 12`, the
last batch averaged 36.4 ms and 1,713,332 VM reductions per start/cancel
cycle on 0.5.1, against 4.1 ms and 166,258 on the initial 0.5.2 build.

The follow-up measurements used the same OTP and scheduler settings on a
shared host. Values are medians of batch statistics. Disk writes retain the
existing sync and rename barriers. Timings depend on the host filesystem.

| Full window | Batches × turns | Root p50 | Root p95 | Root reductions/turn |
| --- | ---: | ---: | ---: | ---: |
| RAM, UUIDs | 5 × 100 | 4.58 ms | 5.70 ms | 153,256 |
| RAM, mixed lengths | 5 × 100 | 4.90 ms | 6.60 ms | 158,846 |
| NVMe, UUIDs | 3 × 100 | 173.68 ms | 188.35 ms | 155,131 |

#### Stream state and slow consumers

```sh
for state in constant growing legacy; do
  PROFILE_STREAM_STATE="$state" ERL_FLAGS='+S 2:2' mix run bench/profile_stream.exs 8192 5
done
```

A local consumer waits until generation finishes or is cancelled. Each
successful run verifies the final response and queued public text. Cancellation
must use the last credit. Each chunk contains 16 bytes. The table shows
medians over five local runs without network delays.

| Adapter state | Completion | Through cancellation |
| --- | ---: | ---: |
| Constant | 72.6 ms | 74.9 ms |
| Growing, compact `cleanup_state/1` | 84.6 ms | 81.6 ms |
| Growing, full state sent to the guard | 838.0 ms | 1,039.7 ms |

The cancellation column includes all pulls before the worker is killed.
The separate `cancel_us` field measures time from interruption to cleanup.
With 8,192 chunks the stalled consumer queued 257 previews on completion
and 256 on cancellation. Local queue sampling guides coalescing. It does
not impose a global mailbox bound.

#### Soak with streaming and Activities

`bench/soak_agent.exs` uses `bench/support/mock_model_api.exs`, an HTTP/1.1
server on loopback. It streams UTF-8 documents of 3.5, 14.2 and 42.6 KiB
as Server-Sent Events. The adapter uses `:httpc` with `stream: {:self, :once}`.

```sh
mkdir -p tmp
ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs 30 > tmp/soak.jsonl
TMPDIR="$PWD/tmp" ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs 30 disk > tmp/soak-disk.jsonl
SOAK_GC_EVERY=0 ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs 10 > tmp/soak-auto.jsonl
for roots in 10 50 100; do
  ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs concurrent "$roots" 3
done
```

Each round measures five Root turns. Three ordinary pings and one ping
during an Activity contribute to `totals.ping`. The concurrent ping is
also a subset reported as `ping_during_stream`. A streamed generation
completes the five. Two Activities stream per round, including one that
waits for input. Every fifth round cancels another Activity mid-stream and
checks that the client closed its HTTP request. The probe verifies replies,
terminal preview status and Activity digests.

The probe samples mailboxes during work every 25 ms (`SOAK_MAILBOX_MS`).
Shorter peaks can escape sampling. It records a JSON row at a round
boundary every 30 seconds (`SOAK_SAMPLE_SECONDS`) and collects every process
after every tenth sample (`SOAK_GC_EVERY`). Set this last option to zero
to disable all forced collections, including teardown. A round crossing
the deadline is recorded once. The summary skips the first quarter of the
run by default. Errors or leftover processes, ports, ETS tables, HTTP
handlers, sessions or unmatched connections fail the run.

**Original 30-minute RAM run.** On OTP 29 with two schedulers, the run
completed 613 rounds with zero errors. Recounting the original data gives
3,065 Root turns (2,452 pings and 613 streamed replies), 1,226 streamed
Activities and 122 cancellations. The server closed 1,962 requests,
including the warm-up. The table excludes the extra empty row immediately
after the last forced collection. This leaves 46 samples after 7.5 minutes
and five live-set measurements. With five points the outer thirds each
contain one measurement.

| Steady state | First third (median) | Last third (median) | Fitted slope |
| --- | ---: | ---: | ---: |
| Live VM memory after full GC | 72.81 MB | 72.40 MB | −1.5 MB/h |
| Live binary memory after full GC | 2.29 MB | 1.76 MB | −1.9 MB/h |
| Live Root process memory after full GC | 602,000 B | 602,000 B | +893 B/h |
| VM memory before periodic collection | 79.43 MB | 78.78 MB | −4.2 MB/h |
| Linux resident set | 161.7 MB | 160.6 MB | −6.2 MB/h |
| VM ETS memory | 2.409 MB | 2.409 MB | ≈0 |
| Live processes | 163 | 163 | 0 |

VM memory before periodic collection ranged from 77.25 to 83.72 MB.
The three intermediate post-GC Root readings were 973,384 B each. Both
windows filled, and shutdown left zero extra processes, ports, tables or
HTTP handlers. The original probe observed at most one queued message
at round boundaries. That measurement excludes in-flight peaks. This
single run included forced collections and cannot isolate automatic GC.

**30-minute RAM run with automatic GC only.** With `SOAK_GC_EVERY=0` the
probe never forced a collection. On OTP 29 with two schedulers it completed
603 rounds with zero errors: 3,015 Root turns, 1,206 streamed Activities and
120 mid-stream cancellations. The mock closed all 1,930 requests. After the
first 7.5 minutes (46 samples), VM memory stayed between 69.9 and 74.0 MB.
Means over consecutive 4.5-minute blocks were 71.7, 72.2, 72.3, 73.3 and
72.1 MB, so there was no monotonic growth. Resident memory fell from 156.4 to
154.0 MB (first and last third medians). ETS memory stayed at 2.40 MB and
the process count stayed at 164. The Root process varied between 0.99 and
1.80 MB as the BEAM collected it. The highest sampled mailbox held eight
messages. Stopping the Root left zero extra processes, ports, ETS tables, HTTP
handlers or sessions, and VM memory fell to 65.1 MB. The Root's
`hibernate_after` and `spawn_opt` start options remain the tuning knobs.
Spectre does not force collections itself.

**Follow-up checks.** Two one-minute RAM runs, one with forced collection
and one without, each finished 20 rounds, 100 Root turns and four
cancellations with no errors or leftovers. Both sampled up to six queued
messages during work. The concurrent profile gives each Root an independent
consumer and store. After a warm-up ping and a start barrier, each Root
performs three ping and memo-stream pairs. All 960 measured turns passed.

| Concurrent Roots | Ping p50 | Memo stream p50 | Memo stream p95 |
| ---: | ---: | ---: | ---: |
| 10 | 6.6 ms | 155.7 ms | 174.4 ms |
| 50 | 31.7 ms | 202.9 ms | 226.7 ms |
| 100 | 66.4 ms | 277.2 ms | 341.2 ms |

The HTTP regression test withholds the final chunk after logical completion.
It checks both client handler termination and server-observed socket closure.
The mock supplies a compact request handle and releases it through `close/2`
or `cancel/2`. A server-side connection count alone can miss a blocked client.
See [streaming cleanup](STREAMING_INFERENCE.md#releasing-a-completed-transport).

#### Sustained Activity churn on the 0.4.2 development branch

The same local Linux host ran Elixir 1.19.5 / OTP 28.5 with two schedulers,
an ephemeral GAM store and a test provider. One Root served the whole run.
The before/after comparison used the same notification handling, sampling
and workload on Core revisions `0c51112` and `c78cf43`.

| Matched RAM runs, 12,288 start/cancel cycles each | Before | After |
| --- | ---: | ---: |
| Mean VM reductions per cycle | 122,804 | 82,030 |
| Mean elapsed time per cycle | 3.788 ms | 2.979 ms |
| Additional process memory at cycle 12,288, after collection | 1.007 MiB | 0.860 MiB |
| Whole VM memory at that sample | 64.14 MiB | 63.50 MiB |
| Whole VM ETS memory at that sample | 2.071 MiB | 2.000 MiB |
| Linux resident set at that sample | 123.29 MiB | 119.43 MiB |
| Root reply p95 with two held workers | 3.689 ms | 2.395 ms |
| Root reply p95 at cycle 12,288 | 1.440 ms | 1.998 ms |

The optimized run used 33.2% fewer VM reductions per cycle. The checkpoint
codec orders encoded map keys directly. Common lowercase identifiers take a
shorter path through the sensitive-field check. Updating an existing store key
reuses the ordering index. Finished Activities release worker-only state,
while failed retryable executions retain the arguments needed for a restart.
Root reply timings vary with host load and the 24-turn sample. The final
reply p95 increased in this comparison.

A separate run used **65,536 cycles with automatic GC**, in 16 batches of
4,096. The cycles occupied about 195 seconds. The last six observations
cover cycles 45,056–65,536.

| Late samples with automatic GC | Minimum | Maximum |
| --- | ---: | ---: |
| Additional process memory | 2.45 MiB | 3.09 MiB |
| Whole VM memory (`:erlang.memory(:total)`) | 65.19 MiB | 66.16 MiB |
| Whole VM ETS memory | 2.000 MiB | 2.001 MiB |
| Whole VM binary memory | 0.32 MiB | 0.66 MiB |
| Linux resident set (`VmRSS`) | 123.75 MiB | 126.50 MiB |
| Root reply p95 per batch | 2.066 ms | 6.217 ms |
| Store entries | 257 | 257 |

Every late sample had nine additional live processes and an empty sampled
mailbox in each. Stopping the Root left zero additional processes. The VM
still held 62.34 MiB and Linux reported 123.75 MiB resident. RSS includes
memory retained by the allocator. These are periodic observations on one
machine. An hours-long deployment, persistent storage and live model calls
need their own measurements.
[Per-batch measurements in bytes and microseconds](assets/activity-0.4.2.csv).

#### Local disk comparison

A separate `disk 32 4` run used a directory on the local disk and sampled
128 cycles. With two held workers the Root reply p95 was **282.619 ms**.
Start/cancel averaged **176.789 ms** across the four batches. At cycle 128
the coordination file occupied 41,120 bytes and Linux had accounted for
83,931,136 bytes written by the VM since startup. Teardown left zero additional
processes. This backend atomically persists the coordination snapshot on
updates. Synchronous storage latency and cumulative writes matter for a
long-running disk-backed agent. This short run did not reach the 256-entry
retention limit. Time the intended Store on its deployment filesystem.

#### Earlier RAM sample on the 0.4.2 development branch

A local run on Elixir 1.19.5 / OTP 28.5 used two schedulers and 256
start/cancel cycles per batch. The probe timed 24 Root requests per phase.
Memory is the sum of BEAM process memory for processes created since the
baseline, sampled after garbage collection. It excludes ETS and total VM memory.

| Phase | Additional live processes | Process memory | Root reply p95 |
| --- | ---: | ---: | ---: |
| Idle Root | 7 | 74,920 B | 2.294 ms |
| One Activity waiting | 10 | 78,976 B | 2.127 ms |
| Two held workers | 13 | 137,640 B | 2.144 ms |
| After 768 start/cancel cycles | 9 | 1,419,512 B | 1.979 ms |
| After teardown | 0 | 0 B | — |

The Root answered all 24 timed turns while both workers were held. Teardown
returned the count of additional live processes to zero. Use the same script,
workload and toolchain to compare changes. For recovery correctness, exercise
the failure and reattachment tests in [Testing](TESTING.md). This probe measures
live chat latency and process use. Recovery latency requires a separate timed workload.

#### Historical 0.4.1 samples

| Backend | Idle | One wait | Two workers | After start/cancel batches |
| --- | ---: | ---: | ---: | ---: |
| RAM, additional processes | 7 | 10 | 13 | 9 |
| RAM, memory | 74,864 B | 78,832 B | 137,520 B | 1,047,976 B |
| Disk, additional processes | 8 | 11 | 14 | 10 |
| Disk, memory | 89,520 B | 81,976 B | 119,968 B | 228,584 B |

On Elixir 1.20.4 / OTP 29 with two schedulers, the RAM run retained 256
terminal entries plus the Root entry from cycle 256 through 768. Total
process memory after GC leveled off around 1.05 MB from cycle 512 to 768 in
two runs. The 95th-percentile Root turn was 1.88 ms with two held workers.
The disk run exercised 48 starts and cancellations. Its coordination
file grew from 3,128 to 17,920 B while the BEAM reported about 29.5 MB of
physical writes on ext4. The Root checkpoint stayed near 2.9 KB in both
runs. Both returned to the initial live process count after stopping the Root.
Sampled mailbox depth was at most three and the Root served all 24 timed
inputs per sample while the two workers were held. The disk samples ran
alongside other checks. Use a quiet VM for latency or throughput comparisons.

### Durable Domain and Stack workloads

From Ledger, with PostgreSQL installed and local core selected:

```sh
SPECTRE_PATH=../spectre MIX_ENV=test ERL_FLAGS='+S 4:4' \
  PROFILE_OUTPUT=/tmp/spectre-profile PROFILE_BATCHES=20 \
  PROFILE_BATCH_SIZE=500 PROFILE_IDLE_MS=30000 mix run bench/otp_profile.exs
```

Add `PROFILE_EPROF=true` for a smaller CPU tracing run. `PROFILE_GAM_STORAGE=disk`
selects the alternative history backend. From `spectre_ecosystem/integration/stack_tools`:

```sh
ERL_FLAGS='+S 4:4' mix run bench/profile_stack.exs
```

Keep RAM, database, native providers
and toolchain versions explicit when comparing results. A slower database can
still delay serialized Domain commits and checkpoint durability barriers.
