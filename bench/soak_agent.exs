# Long-running soak profile: one Root agent served for a fixed wall-clock time.
#
#   ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs 30 > tmp/soak.jsonl
#   TMPDIR="$PWD/tmp" ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs 30 disk > tmp/soak-disk.jsonl
#   ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs concurrent 50 3
#   SOAK_GC_EVERY=0 ERL_FLAGS='+S 2:2' mix run bench/soak_agent.exs 10 > tmp/soak-auto.jsonl
#
# Every round talks to the Root (ping turns), streams a document from the
# local MockModelAPI through a Root generation, answers an Activity that waits
# for input and then streams, streams in a second Activity while timing a
# concurrent Root turn and, every fifth round, cancels an Activity mid-stream.
# All results are verified against the served documents.
#
# Every SOAK_SAMPLE_SECONDS (default 30) one JSON line records VM, process,
# binary, ETS, port, GC and checkpoint figures without forcing collection.
# Every SOAK_GC_EVERY samples (default 10) the probe then collects every
# process and records the live set. The last line summarizes trends after
# SOAK_WARMUP_PCT (default 25) percent of the run. Also tunable:
# MOCK_CHUNK_INTERVAL_MS (1), MOCK_CHUNK_BYTES (64), MOCK_TTFT_MS (15),
# SOAK_MAX_ERRORS (10), SOAK_MAILBOX_MS (25). SOAK_GC_EVERY=0 disables full GC.
Code.require_file("support/soak_metrics.exs", __DIR__)
Code.require_file("support/mock_model_api.exs", __DIR__)

defmodule Soak.Model do
  def complete(_request, _opts), do: raise("generation must use the streaming transport")
end

defmodule Soak.Job do
  use Spectre.Activity, prompt_root: "bench/prompts"

  def handle_start(%{mode: :ask}, ctx),
    do:
      await_input(ctx, :document,
        accept: ~r/^doc:(memo|contract|handbook)$/,
        prompt: "Which document?",
        timeout: 120_000
      )

  def handle_start(%{mode: mode, document: document}, ctx), do: write(ctx, document, mode)

  def handle_result(:document, {:ok, %Spectre.Input{text: "doc:" <> document}}, ctx),
    do: write(ctx, document, :write)

  def handle_result(:document, {:error, reason}, ctx), do: fail(ctx, reason)
  def handle_result(:generate, {:generated, %{text: text}}, ctx), do: complete(ctx, digest(text))
  def handle_result(:generate, {:error, reason}, ctx), do: fail(ctx, reason)

  def digest(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  defp write(ctx, document, mode) do
    generate(ctx, :soak,
      input: "activity " <> document,
      stream: true,
      stream_adapter:
        {MockModelAPI.Adapter,
         document: document, mode: if(mode == :stall, do: "stall", else: "complete")}
    )
  end
end

defmodule Soak.Stack do
  use Spectre.Stack
  activity(:job, Soak.Job)
end

defmodule Soak.Root do
  use Spectre.Server, prompt_root: "bench/prompts"

  def handle_flow(:unmatched, %Spectre.Input{text: "ping"}, ctx), do: respond(ctx, "pong")

  def handle_flow(:unmatched, %Spectre.Input{text: "write " <> document}, ctx) do
    generate(ctx, :soak,
      stream: true,
      preview: :auto,
      on_result: :written,
      stream_adapter: {MockModelAPI.Adapter, document: document}
    )
  end

  def handle_result(:written, {:generated, response}, ctx), do: respond(ctx, response.text)
  def handle_result(tag, result, ctx), do: super(tag, result, ctx)

  def handle_call({:job, args}, _from, ctx), do: {:reply, :ok, start_activity(ctx, :job, args)}
end

defmodule Soak.Agent do
  use Spectre.Agent, stack: Soak.Stack, server: Soak.Root
  model(Soak.Model)
end

defmodule Soak do
  alias Spectre.Server
  alias Soak.{Mailboxes, Metrics}

  @documents ~w(memo contract handbook)
  @timeout 60_000

  defp start_model do
    {:ok, _} = Application.ensure_all_started(:inets)

    {:ok, api} =
      MockModelAPI.start(
        observer: self(),
        interval_ms: env("MOCK_CHUNK_INTERVAL_MS", 1),
        chunk_bytes: env("MOCK_CHUNK_BYTES", 64),
        ttft_ms: env("MOCK_TTFT_MS", 15)
      )

    # Start OTP's lazy resolver and httpc helpers before the process baseline.
    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(api.url), [], ~c"application/json", ~s({"document":"memo"})},
        [],
        body_format: :binary
      )

    expected =
      Map.new(MockModelAPI.documents(), fn {name, text} ->
        {name, %{text: text, digest: Soak.Job.digest(text)}}
      end)

    {api, expected}
  end

  defp baseline do
    %{
      baseline: MapSet.new(Process.list()),
      ports: MapSet.new(Port.list()),
      ets: MapSet.new(:ets.all())
    }
  end

  defp start_root(subject, storage) do
    {:ok, root} =
      Server.start_link(
        agent: Soak.Agent,
        identity: %{subject: subject},
        consumer: self(),
        gam: [storage: storage],
        worker_timeout: 120_000
      )

    root
  end

  # Each Root has its own consumer, subject and ephemeral store. A barrier
  # excludes startup and the warm-up ping from the measurements.
  def concurrent_roots(count, iterations) when count > 0 and iterations > 0 do
    {api, expected} = start_model()
    probe = Map.put(baseline(), :gc_every, 0)
    owner = self()
    token = make_ref()

    try do
      workers =
        for id <- 1..count do
          Task.async(fn ->
            root = start_root("soak-#{id}", :ephemeral)

            try do
              ping(root)
              send(owner, {token, :ready})

              receive do
                ^token -> :ok
              after
                @timeout -> raise "concurrent start timed out"
              end

              samples =
                for _ <- 1..iterations do
                  [ping(root) | root_stream(%{root: root, expected: expected}, "memo")]
                end

              {now(), List.flatten(samples)}
            after
              GenServer.stop(root, :normal, 30_000)
            end
          end)
        end

      for _ <- workers do
        receive do
          {^token, :ready} -> :ok
        after
          @timeout -> raise "Root failed to reach barrier"
        end
      end

      started = now()
      Enum.each(workers, &send(&1.pid, token))
      {times, results} = workers |> Task.await_many(:infinity) |> Enum.unzip()

      latency =
        results
        |> List.flatten()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {metric, values} -> {metric, stats(values)} end)

      Process.sleep(1_000)
      resources = teardown(probe)
      clean = Metrics.clean?(resources)

      print(%{
        kind: :concurrent,
        roots: count,
        iterations: iterations,
        elapsed_us: Enum.max(times) - started,
        root_turns: 2 * count * iterations,
        latency: latency,
        teardown: resources,
        clean_teardown: clean,
        schedulers: System.schedulers_online(),
        spectre: Spectre.version(),
        otp: System.otp_release()
      })

      unless clean, do: raise("concurrent teardown failed")
    after
      MockModelAPI.stop(api)
    end
  end

  def run(minutes, mode) when minutes > 0 and mode in ["ram", "disk"] do
    {api, expected} = start_model()
    directory = Path.join(System.tmp_dir!(), "spectre-soak-#{Spectre.Identity.uuid7()}")
    storage = if mode == "disk", do: {:disk, directory}, else: :ephemeral
    started = now()

    probe =
      Map.merge(baseline(), %{
        started: started,
        deadline: started + minutes * 60_000_000,
        interval: positive_env("SOAK_SAMPLE_SECONDS", 30) * 1_000_000,
        mailbox_ms: positive_env("SOAK_MAILBOX_MS", 25),
        gc_every: env("SOAK_GC_EVERY", 10),
        max_errors: positive_env("SOAK_MAX_ERRORS", 10)
      })

    if probe.gc_every < 0, do: raise("SOAK_GC_EVERY must be non-negative")
    {:ok, sampler} = Mailboxes.start_link(probe.baseline, probe.mailbox_ms)
    probe = Map.put(probe, :sampler, sampler)

    print(%{
      kind: :config,
      mode: mode,
      minutes: minutes,
      spectre: Spectre.version(),
      elixir: System.version(),
      otp: System.otp_release(),
      schedulers: System.schedulers_online(),
      documents: Map.new(expected, fn {name, %{text: text}} -> {name, byte_size(text)} end),
      sample_seconds: div(probe.interval, 1_000_000),
      mailbox_ms: probe.mailbox_ms,
      gc_every: probe.gc_every
    })

    try do
      root = start_root("soak", storage)

      state = %{
        root: root,
        expected: expected,
        round: 0,
        sample: 0,
        next_sample: started + probe.interval,
        window: %{},
        totals: %{},
        errors: 0,
        gc: gc_stats(),
        history: []
      }

      state =
        try do
          loop(state, probe)
        after
          if Process.alive?(root), do: GenServer.stop(root, :normal, 30_000)
        end

      GenServer.stop(sampler)
      Process.sleep(1_000)
      drain_all()
      teardown = teardown(probe)
      print(Map.put(teardown, :kind, :teardown))
      result = summary(Enum.reverse(state.history), state, teardown, probe)
      print(result)
      unless result.clean_teardown and result.errors == 0, do: raise("soak checks failed")
    after
      if Process.alive?(sampler), do: GenServer.stop(sampler)
      MockModelAPI.stop(api)
      File.rm_rf!(directory)
    end
  end

  defp loop(state, probe) do
    state = round(%{state | round: state.round + 1}, probe)

    case Metrics.next_action(now(), state.next_sample, probe.deadline, probe.interval) do
      :finish ->
        sample(state, probe)

      :continue ->
        loop(state, probe)

      {:sample, next} ->
        state = sample(state, probe)
        if now() >= probe.deadline, do: state, else: loop(%{state | next_sample: next}, probe)
    end
  end

  defp round(state, probe) do
    document = Enum.at(@documents, rem(state.round, length(@documents)))

    steps = [
      {:ping, fn -> ping(state.root) end},
      {:ping, fn -> ping(state.root) end},
      {:root_stream, fn -> root_stream(state, document) end},
      {:activity_ask, fn -> ask(state, document) end},
      {:activity_stream, fn -> concurrent(state, "handbook") end},
      {:ping, fn -> ping(state.root) end}
    ]

    steps =
      if rem(state.round, 5) == 0,
        do: steps ++ [{:activity_cancel, fn -> cancel_mid_stream(state, document) end}],
        else: steps

    state =
      Enum.reduce(steps, state, fn {name, step}, state ->
        try do
          Enum.reduce(List.wrap(step.()), state, fn {metric, value}, state ->
            record(state, metric, value)
          end)
          |> count(name)
        rescue
          error -> fail(state, probe, name, error)
        end
      end)

    record(state, :stray_messages, drain_all())
  end

  defp fail(state, probe, step, error) do
    print(%{kind: :error, round: state.round, step: step, error: Exception.message(error)})
    drain_all()
    state = %{state | errors: state.errors + 1}
    if state.errors >= probe.max_errors, do: raise("too many soak errors: #{state.errors}")
    state
  end

  defp ping(root) do
    started = now()
    {:ok, turn} = Server.input(root, "ping")

    receive do
      {Server, ^root, {:response, ^turn, "pong", _}} -> {:ping_us, now() - started}
    after
      @timeout -> raise "Root stopped answering"
    end
  end

  defp root_stream(%{root: root, expected: expected}, document) do
    started = now()
    {:ok, turn} = Server.input(root, "write " <> document)
    text = expected[document].text
    {first, previews} = await_response(root, turn, text, started, nil, 0)
    elapsed = now() - started

    receive do
      {Server, ^root, {:preview_end, ^turn, _, :completed}} ->
        :ok

      {Server, ^root, {:preview_end, ^turn, _, reason}} ->
        raise "stream failed: #{inspect(reason)}"
    after
      @timeout -> raise "missing preview_end"
    end

    if previews == 0, do: raise("no previews received")

    [
      {:root_stream_us, elapsed},
      {:root_first_preview_us, first},
      {:root_previews, previews}
    ]
  end

  defp await_response(root, turn, text, started, first, previews) do
    receive do
      {Server, ^root, {:preview, ^turn, _, _}} ->
        await_response(root, turn, text, started, first || now() - started, previews + 1)

      {Server, ^root, {:response, ^turn, ^text, _}} ->
        {first, previews}

      {Server, ^root, {:response, ^turn, other, _}} ->
        raise "streamed reply differs: #{byte_size(other)} of #{byte_size(text)} bytes"
    after
      @timeout -> raise "streamed reply missing"
    end
  end

  defp ask(%{root: root, expected: expected}, document) do
    started = now()
    ref = start_activity(root, %{mode: :ask})

    {id, revision} =
      activity_event(root, ref, fn
        {:waiting_input, %{id: id, revision: revision}} -> {id, revision}
        _ -> nil
      end)

    {:ok, _} = Server.input(root, "doc:" <> document, activity: ref, pending: {id, revision})
    completed(root, ref, expected[document].digest)
    {:activity_ask_us, now() - started}
  end

  # A Root turn while an Activity is streaming from the model API.
  defp concurrent(%{root: root, expected: expected}, document) do
    started = now()
    ref = start_activity(root, %{mode: :write, document: document})
    activity_event(root, ref, &match?({:output, {:preview, _, _, _}}, &1))
    {:ping_us, ping_us} = ping(root)
    completed(root, ref, expected[document].digest)
    [{:ping_during_stream_us, ping_us}, {:activity_stream_us, now() - started}]
  end

  defp cancel_mid_stream(%{root: root}, document) do
    started = now()
    ref = start_activity(root, %{mode: :stall, document: document})

    server =
      receive do
        {:mock_stalled, pid, _sent} -> pid
      after
        @timeout -> raise "model API did not stall"
      end

    {:ok, _} = Server.cancel_activity(root, ref)
    activity_event(root, ref, &(&1 == :cancelled))

    receive do
      {:mock_closed, ^server, _sent} -> {:activity_cancel_us, now() - started}
    after
      @timeout -> raise "cancelled stream left the HTTP request open"
    end
  end

  defp start_activity(root, args) do
    :ok = GenServer.call(root, {:job, args})

    receive do
      {Server, ^root, {:activity, %{ref: ref}, :started}} -> ref
    after
      @timeout -> raise "Activity did not start"
    end
  end

  defp completed(root, ref, digest) do
    activity_event(root, ref, fn
      {:completed, ^digest} -> true
      {:completed, other} -> raise "Activity result differs: #{inspect(other)}"
      {:failed, reason} -> raise "Activity failed: #{inspect(reason)}"
      _ -> nil
    end)
  end

  # Returns the first truthy matcher result for this Activity's events.
  defp activity_event(root, ref, matcher) do
    receive do
      {Server, ^root, {:activity, %{ref: ^ref}, event}} ->
        case matcher.(event) do
          result when result in [nil, false] -> activity_event(root, ref, matcher)
          result -> result
        end
    after
      @timeout -> raise "Activity event missing for #{inspect(ref)}"
    end
  end

  defp drain_all(count \\ 0) do
    receive do
      _ -> drain_all(count + 1)
    after
      0 -> count
    end
  end

  defp record(state, _metric, nil), do: state

  defp record(state, metric, value),
    do: %{state | window: Map.update(state.window, metric, [value], &[value | &1])}

  defp count(state, name), do: %{state | totals: Metrics.count(state.totals, name)}

  defp sample(state, probe) do
    sample = state.sample + 1
    gc = gc_stats()
    natural = memory(state.root, probe)

    live =
      if probe.gc_every > 0 and rem(sample, probe.gc_every) == 0 do
        Enum.each(Process.list(), &:erlang.garbage_collect/1)
        memory(state.root, probe)
      end

    row = %{
      kind: :sample,
      sample: sample,
      elapsed_s: div(now() - probe.started, 1_000_000),
      rounds: state.round,
      totals: state.totals,
      errors: state.errors,
      latency: Map.new(state.window, fn {metric, values} -> {metric, stats(values)} end),
      gc_runs: gc.count - state.gc.count,
      gc_reclaimed_bytes: (gc.words - state.gc.words) * :erlang.system_info(:wordsize),
      sampled_peak_mailbox: Mailboxes.take(probe.sampler),
      memory: natural,
      live_after_full_gc: live,
      checkpoint: checkpoint(state.root),
      model_api: MockModelAPI.stats(),
      httpc_sessions: httpc_sessions()
    }

    print(row)

    # Keep only trend inputs. Retaining full latency windows biases long runs.
    point = %{
      elapsed_s: row.elapsed_s,
      gc_runs: row.gc_runs,
      gc_reclaimed_bytes: row.gc_reclaimed_bytes,
      sampled_peak_mailbox:
        Enum.max([row.sampled_peak_mailbox, natural.max_mailbox, natural.probe_mailbox]),
      memory: Map.take(natural, trend_metrics()),
      live_after_full_gc: live && Map.take(live, trend_metrics())
    }

    %{
      state
      | sample: sample,
        window: %{},
        gc: gc_stats(),
        history: [point | state.history]
    }
  end

  defp memory(root, probe) do
    memory = :erlang.memory()

    pids =
      Process.list()
      |> MapSet.new()
      |> MapSet.difference(probe.baseline)
      |> MapSet.delete(probe.sampler)

    infos =
      for pid <- pids,
          info = Process.info(pid, [:memory, :message_queue_len, :dictionary]),
          info != nil,
          do: {pid, info}

    {:binary, binaries} = Process.info(root, :binary)

    %{
      vm_total: memory[:total],
      vm_processes_used: memory[:processes_used],
      vm_binary: memory[:binary],
      vm_ets: memory[:ets],
      vm_atom: memory[:atom],
      rss: rss(),
      process_count: :erlang.system_info(:process_count),
      new_processes: length(infos),
      new_process_memory: Enum.sum_by(infos, fn {_, info} -> info[:memory] end),
      max_mailbox: Enum.max([0 | Enum.map(infos, fn {_, info} -> info[:message_queue_len] end)]),
      probe_mailbox: elem(Process.info(self(), :message_queue_len), 1),
      ports: additional(Port.list(), probe.ports),
      ets_tables: additional(:ets.all(), probe.ets),
      httpc_handlers: Enum.count(infos, fn {_, info} -> httpc_handler?(info) end),
      root_memory: elem(Process.info(root, :memory), 1),
      root_binary_refs: binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.sum_by(&elem(&1, 1)),
      largest: largest(infos)
    }
  end

  defp httpc_handler?(info),
    do: Keyword.get(info[:dictionary], :"$initial_call") == {:httpc_handler, :init, 1}

  defp largest(infos) do
    infos
    |> Enum.sort_by(fn {_, info} -> info[:memory] end, :desc)
    |> Enum.take(3)
    |> Enum.map(fn {pid, info} -> %{name: label(pid, info), bytes: info[:memory]} end)
  end

  defp label(pid, info) do
    case Keyword.get(info[:dictionary], :"$initial_call") do
      {module, function, arity} -> "#{inspect(module)}.#{function}/#{arity}"
      _ -> inspect(pid)
    end
  end

  defp checkpoint(root) do
    Task.async(fn ->
      %{opts: opts, seen_events: seen, history: history} = :sys.get_state(root)
      {module, store, key} = Keyword.fetch!(opts, :checkpoint)
      {:ok, %{value: value}} = module.fetch(store, key)
      store_state = :sys.get_state(store)
      entries = store_state[:entries] || store_state.values

      %{
        root_bytes: byte_size(value),
        store_entries: map_size(entries),
        seen: map_size(seen),
        history: length(history)
      }
    end)
    |> Task.await(30_000)
  end

  defp httpc_sessions do
    {sessions, _, _} = :httpc.which_sessions()
    length(sessions)
  end

  defp additional(items, baseline), do: Enum.count(items, &(not MapSet.member?(baseline, &1)))

  defp teardown(probe) do
    if probe.gc_every > 0, do: Enum.each(Process.list(), &:erlang.garbage_collect/1)
    leftovers = Process.list() |> MapSet.new() |> MapSet.difference(probe.baseline)

    infos = for pid <- leftovers, info = Process.info(pid, [:dictionary]), do: {pid, info}

    %{
      leftover_processes: for({pid, info} <- infos, do: label(pid, info)),
      httpc_handlers: Enum.count(infos, fn {_, info} -> httpc_handler?(info) end),
      leftover_ports: additional(Port.list(), probe.ports),
      leftover_ets_tables: additional(:ets.all(), probe.ets),
      vm_total: :erlang.memory(:total),
      vm_binary: :erlang.memory(:binary),
      rss: rss(),
      model_api: MockModelAPI.stats(),
      httpc_sessions: httpc_sessions()
    }
  end

  defp trend_metrics,
    do: [
      :vm_total,
      :vm_processes_used,
      :vm_binary,
      :vm_ets,
      :rss,
      :new_process_memory,
      :root_memory,
      :process_count,
      :httpc_handlers
    ]

  # Least-squares slope per hour and first/last-third medians after warmup.
  defp summary(rows, state, teardown, probe) do
    warmup = div((probe.deadline - probe.started) * env("SOAK_WARMUP_PCT", 25), 100)
    steady = Enum.filter(rows, &(&1.elapsed_s * 1_000_000 >= warmup))
    live = Enum.filter(steady, & &1.live_after_full_gc)

    trend = fn rows, key ->
      Map.new(trend_metrics(), fn metric ->
        points =
          for row <- rows,
              value = Map.fetch!(Map.fetch!(row, key), metric),
              is_number(value),
              do: {row.elapsed_s, value}

        {metric, trend(points)}
      end)
    end

    %{
      kind: :summary,
      rounds: state.round,
      totals: state.totals,
      errors: state.errors,
      steady_samples: length(steady),
      natural: trend.(steady, :memory),
      live_samples: length(live),
      live_after_full_gc: if(length(live) >= 3, do: trend.(live, :live_after_full_gc)),
      gc_runs: Enum.sum_by(rows, & &1.gc_runs),
      gc_reclaimed_bytes: Enum.sum_by(rows, & &1.gc_reclaimed_bytes),
      max_mailbox: Enum.max([0 | Enum.map(rows, & &1.sampled_peak_mailbox)]),
      clean_teardown: Metrics.clean?(teardown)
    }
  end

  defp trend(points) when length(points) < 3, do: nil

  defp trend(points) do
    n = length(points)
    {xs, ys} = Enum.unzip(points)
    mx = Enum.sum(xs) / n
    my = Enum.sum(ys) / n
    sxx = Enum.sum_by(xs, &((&1 - mx) * (&1 - mx)))
    sxy = Enum.zip_with(xs, ys, fn x, y -> (x - mx) * (y - my) end) |> Enum.sum()
    third = max(1, div(n, 3))
    first = median(Enum.take(ys, third))
    last = median(Enum.take(ys, -third))

    %{
      min: Enum.min(ys),
      max: Enum.max(ys),
      first_third_median: first,
      last_third_median: last,
      growth_pct: if(first > 0, do: Float.round((last - first) * 100 / first, 2)),
      slope_per_hour: if(sxx > 0, do: round(sxy / sxx * 3600))
    }
  end

  defp median(values) do
    sorted = Enum.sort(values)
    mid = div(length(sorted), 2)

    if rem(length(sorted), 2) == 0,
      do: (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2,
      else: Enum.at(sorted, mid)
  end

  defp stats(values) do
    sorted = Enum.sort(values)

    %{
      count: length(sorted),
      p50: percentile(sorted, 50),
      p95: percentile(sorted, 95),
      p99: percentile(sorted, 99),
      max: List.last(sorted)
    }
  end

  defp percentile(sorted, n), do: Enum.at(sorted, max(0, div(length(sorted) * n + 99, 100) - 1))

  defp gc_stats do
    {count, words, _} = :erlang.statistics(:garbage_collection)
    %{count: count, words: words}
  end

  defp rss do
    with {:ok, status} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/^VmRSS:\s+(\d+) kB$/m, status) do
      String.to_integer(kb) * 1024
    else
      _ -> nil
    end
  end

  defp positive_env(name, default) do
    value = env(name, default)
    if value > 0, do: value, else: raise("#{name} must be positive")
  end

  defp env(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end

  defp now, do: System.monotonic_time(:microsecond)
  defp print(value), do: IO.puts(JSON.encode!(value))
end

case System.argv() do
  ["concurrent", roots, iterations] ->
    Soak.concurrent_roots(String.to_integer(roots), String.to_integer(iterations))

  [minutes] ->
    Soak.run(String.to_integer(minutes), "ram")

  [minutes, mode] ->
    Soak.run(String.to_integer(minutes), mode)
end
