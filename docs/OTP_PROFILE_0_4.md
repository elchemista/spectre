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

From the Core checkout, run the Activity profile in an isolated VM. Set the
temporary directory to a physical disk when measuring writes.

```sh
ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 1024 12
PROFILE_GC=auto ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 4096 16
mkdir -p tmp
TMPDIR="$PWD/tmp" ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs disk 16
```

The profile starts a real AgentServer, opens a foreground wait, holds two
provider workers while serving unrelated Root turns, and repeats start/cancel
in batches. The arguments select the backend, cycles per batch and batch
count (default 3). Each sample follows 24 timed Root turns and a 100 ms
settling period. By default the probe collects the observer and additional
processes before reading memory. `PROFILE_GC=auto` leaves collection to the
BEAM. The script drains its own lifecycle notifications between cycles.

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
