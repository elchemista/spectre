# ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs turns 100 5
# PROFILE_WINDOW=mixed ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs turns 100 5
# TMPDIR="$PWD/tmp" ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs turns_disk 100 3
# ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 128 8
# PROFILE_WINDOW=small ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 1024 12
# ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs disk 16
# Set TMPDIR to a directory on the target filesystem to measure persisted writes.
defmodule ActivityProfile.Job do
  use Spectre.Activity

  def handle_start(:waiting, ctx) do
    await_input(ctx, :answer, accept: ~r/^answer$/, prompt: "Ready?", timeout: 120_000)
  end

  def handle_start(:working, ctx), do: generate(ctx, :profile)
  def handle_start(:idle, ctx), do: ctx

  def handle_result(:generate, {:generated, %{text: text}}, ctx), do: complete(ctx, text)
end

defmodule ActivityProfile.Stack do
  use Spectre.Stack
  activity(:job, ActivityProfile.Job)
end

defmodule ActivityProfile.Root do
  use Spectre.Server

  def handle_flow(:unmatched, %Spectre.Input{text: "ping"}, ctx), do: respond(ctx, "pong")

  def handle_call({:job, mode}, _from, ctx),
    do: {:reply, :ok, start_activity(ctx, :job, mode)}
end

defmodule ActivityProfile.Agent do
  use Spectre.Agent, stack: ActivityProfile.Stack, server: ActivityProfile.Root
end

defmodule ActivityProfile do
  alias Spectre.Server

  def generate(_request, _context, _opts) do
    send(__MODULE__, {:worker_started, self(), now()})

    receive do
      :release -> {:generated, %{text: "done"}}
    after
      120_000 -> {:error, :profile_worker_timeout}
    end
  end

  def run(mode, cycles, batches)
      when mode in ["ram", "disk", "turns", "turns_disk"] and cycles > 0 and batches > 0 do
    Process.register(self(), __MODULE__)
    directory = Path.join(System.tmp_dir!(), "spectre-activity-#{Spectre.Identity.uuid7()}")
    storage = if mode in ["disk", "turns_disk"], do: {:disk, directory}, else: :ephemeral
    window = System.get_env("PROFILE_WINDOW", "default")
    limits = limits(window)

    collect? =
      case System.get_env("PROFILE_GC", "auto") do
        "forced" -> true
        "auto" -> false
      end

    print(%{
      mode: mode,
      window: window,
      spectre: Spectre.version(),
      elixir: System.version(),
      otp: System.otp_release(),
      cycles_per_batch: cycles,
      batches: batches,
      forced_gc: collect?,
      schedulers: System.schedulers_online()
    })

    probe = %{
      baseline: MapSet.new(Process.list()),
      directory: directory,
      io_baseline: write_bytes(),
      collect?: collect?
    }

    try do
      {:ok, root} =
        Server.start_link(
          [
            agent: ActivityProfile.Agent,
            identity: %{subject: "profile"},
            consumer: self(),
            services: [generate: __MODULE__],
            gam: [storage: storage],
            worker_timeout: 120_000
          ] ++ limits
        )

      try do
        if mode in ["turns", "turns_disk"],
          do: steady(root, cycles, batches, window, probe),
          else: activities(root, cycles, batches, probe)
      after
        if Process.alive?(root), do: GenServer.stop(root, :normal, 30_000)
      end

      sample(:teardown, nil, probe, nil)
    after
      File.rm_rf!(directory)
    end
  end

  defp limits(window) when window in ["default", "mixed"], do: []
  defp limits("seen_default"), do: [history_limit: 8]
  defp limits("small"), do: [history_limit: 8, max_seen_events: 16]

  defp steady(root, count, batches, window, probe) do
    limits = limits(window)
    # Fill the real window with ordinary turns, without patching Runtime state.
    expected = Keyword.get(limits, :max_seen_events, 4_096)
    history = Keyword.get(limits, :history_limit, 50)
    turns(root, max(64, div(expected, 4) + 8))
    settle(root)
    %{seen: ^expected, history: ^history} = checkpoint(root)

    for batch <- 1..batches do
      if window == "mixed" do
        # A real external delivery puts a short key beside the UUIDs.
        :ok =
          Server.deliver(root, "evt-#{batch}", :profile, :ok,
            session: :sys.get_state(root).submission_epoch
          )

        settle(root)
      end

      first = checkpoint(root)
      {:reductions, before} = Process.info(root, :reductions)
      started = now()
      latency = turns(root, count)
      settle(root)
      elapsed = now() - started
      {:reductions, finished} = Process.info(root, :reductions)
      %{seen: ^expected, history: ^history} = last = checkpoint(root)

      if window == "mixed" and last.id_lengths < 2,
        do: raise("external event left the window, use fewer turns per batch")

      stats = %{
        batch: batch,
        turns_per_second: count * 1_000_000 / elapsed,
        root_reductions_per_turn: div(finished - before, count),
        store_updates_per_turn: (last.sequence - first.sequence) / count
      }

      sample(:steady, root, probe, latency, stats)
    end
  end

  defp settle(root, attempts \\ 1_000)
  defp settle(_, 0), do: raise("Root did not drain")

  defp settle(root, attempts) do
    case Server.status(root) do
      %{busy: false, queued: 0, workers: 0, outbox_size: 0} ->
        :ok

      _ ->
        Process.sleep(5)
        settle(root, attempts - 1)
    end
  end

  defp activities(root, cycles, batches, probe) do
    turns(root, 5)
    sample(:idle, root, probe, turns(root, 24))
    waiting = start(root, :waiting)
    activity(root, waiting, fn event -> match?({:waiting_input, _}, event) end)
    sample(:one_wait, root, probe, turns(root, 24))
    cancel(root, waiting)

    workers = for _ <- 1..2, do: start_worker(root)
    sample(:two_workers, root, probe, turns(root, 24))
    print(%{worker_lifetime_us: Enum.map(workers, &release(root, &1))})
    settle(root)
    drain_notifications(root)

    Enum.each(1..batches, fn batch ->
      {before, _} = :erlang.statistics(:reductions)
      started = now()

      Enum.each(1..cycles, fn _ ->
        cancel(root, start(root, :idle))
        drain_notifications(root)
      end)

      elapsed = now() - started
      {finished, _} = :erlang.statistics(:reductions)

      stats = %{
        batch: batch,
        cycles: batch * cycles,
        us_per_cycle: div(elapsed, cycles),
        reductions_per_cycle: div(finished - before, cycles)
      }

      sample(:churn, root, probe, turns(root, 24), stats)
    end)
  end

  defp start(root, mode) do
    :ok = GenServer.call(root, {:job, mode})

    receive do
      {Server, ^root, {:activity, %{ref: ref}, :started}} -> ref
    after
      30_000 -> raise "Activity did not start"
    end
  end

  defp cancel(root, ref) do
    {:ok, _} = Server.cancel_activity(root, ref)
    activity(root, ref, &(&1 == :cancelled))
  end

  defp drain_notifications(root) do
    receive do
      {Server, ^root, _event} -> drain_notifications(root)
    after
      0 -> :ok
    end
  end

  defp start_worker(root) do
    ref = start(root, :working)

    receive do
      {:worker_started, pid, started} -> {ref, pid, started}
    after
      30_000 -> raise "Worker did not start"
    end
  end

  defp release(root, {ref, pid, started}) do
    send(pid, :release)
    activity(root, ref, &(&1 == {:completed, "done"}))
    now() - started
  end

  defp activity(root, ref, expected?) do
    receive do
      {Server, ^root, {:activity, %{ref: ^ref}, event}} ->
        if not expected?.(event), do: activity(root, ref, expected?)
    after
      30_000 -> raise "Activity event missing for #{ref}"
    end
  end

  defp turns(root, count) do
    durations =
      Enum.map(1..count, fn _ ->
        started = now()
        {:ok, turn} = Server.input(root, "ping")

        receive do
          {Server, ^root, {:response, ^turn, "pong", _}} -> now() - started
        after
          30_000 -> raise "Root stopped answering"
        end
      end)
      |> Enum.sort()

    %{
      count: count,
      p50_us: percentile(durations, 50),
      p95_us: percentile(durations, 95),
      p99_us: if(count >= 100, do: percentile(durations, 99)),
      max_us: List.last(durations)
    }
  end

  defp percentile(sorted, n), do: Enum.at(sorted, div(length(sorted) * n + 99, 100) - 1)

  defp sample(label, root, probe, latency, stats \\ %{}) do
    %{baseline: baseline, directory: directory, io_baseline: io_baseline, collect?: collect?} =
      probe

    # Allow lifecycle delivery and asynchronous checkpoint retirement to settle.
    Process.sleep(100)
    pids = Process.list() |> MapSet.new() |> MapSet.difference(baseline)

    if root, do: drain_notifications(root)

    if collect? do
      for pid <- pids, do: :erlang.garbage_collect(pid)
      :erlang.garbage_collect()
    end

    memory = :erlang.memory()

    fields = [:memory, :reductions, :message_queue_len]

    processes =
      for pid <- pids, info = Process.info(pid, fields) do
        {module, _function, _arity} = :proc_lib.translate_initial_call(pid)
        info |> Map.new() |> Map.put(:module, module)
      end

    sample = %{
      phase: label,
      new_owner_ets_rows: ets_rows(pids),
      root_binary_ref_bytes: if(root, do: binary_refs(root)),
      vm_bytes: memory[:total],
      vm_processes_used_bytes: memory[:processes_used],
      vm_ets_bytes: memory[:ets],
      vm_binary_bytes: memory[:binary],
      rss_bytes: rss_bytes(),
      new_processes: length(processes),
      new_process_memory_bytes: processes |> Enum.map(& &1.memory) |> Enum.sum(),
      largest_processes: largest_processes(processes),
      live_process_reductions: processes |> Enum.map(& &1.reductions) |> Enum.sum(),
      vm_reductions: elem(:erlang.statistics(:reductions), 0),
      max_mailbox: processes |> Enum.map(& &1.message_queue_len) |> Enum.max(fn -> 0 end),
      root: if(root, do: Map.new(Process.info(root, fields))),
      latency: latency,
      checkpoint: checkpoint(root),
      disk_commands_bytes: file_size(Path.join(directory, "commands.store")),
      io_write_bytes_since_start: delta(write_bytes(), io_baseline)
    }

    print(Map.merge(sample, stats))
  end

  defp ets_rows(pids) do
    for table <- :ets.all(),
        MapSet.member?(pids, :ets.info(table, :owner)),
        rows = :ets.info(table, :size),
        is_integer(rows),
        reduce: 0 do
      acc -> acc + rows
    end
  end

  defp binary_refs(root) do
    {:binary, refs} = Process.info(root, :binary)
    refs |> Enum.uniq_by(&elem(&1, 0)) |> Enum.sum_by(&elem(&1, 1))
  end

  defp largest_processes(processes) do
    processes
    |> Enum.sort_by(& &1.memory, :desc)
    |> Enum.take(3)
    |> Enum.map(&%{module: inspect(&1.module), bytes: &1.memory})
  end

  # Internal snapshot inspection is confined to this maintainer benchmark.
  defp checkpoint(nil), do: nil

  defp checkpoint(root) do
    # The observer must not retain copied Server/Store state between samples.
    Task.async(fn -> inspect_checkpoint(root) end) |> Task.await(30_000)
  end

  defp inspect_checkpoint(root) do
    %{opts: opts, seen_events: seen, history: history} = :sys.get_state(root)
    {module, store, key} = Keyword.fetch!(opts, :checkpoint)
    {:ok, %{value: value}} = module.fetch(store, key)
    %{sequence: sequence} = state = :sys.get_state(store)
    entries = state[:entries] || state.values

    %{
      root_bytes: byte_size(value),
      store_entries: map_size(entries),
      sequence: sequence,
      seen: map_size(seen),
      id_lengths: seen |> Map.keys() |> Enum.uniq_by(&byte_size/1) |> length(),
      history: length(history)
    }
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, stat} -> stat.size
      _ -> nil
    end
  end

  defp rss_bytes do
    with {:ok, status} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/^VmRSS:\s+(\d+) kB$/m, status) do
      String.to_integer(kb) * 1024
    else
      _ -> nil
    end
  end

  defp write_bytes do
    with {:ok, data} <- File.read("/proc/self/io"),
         [_, bytes] <- Regex.run(~r/^write_bytes: ([0-9]+)$/m, data) do
      String.to_integer(bytes)
    end
  end

  defp delta(a, b) when is_integer(a) and is_integer(b), do: a - b
  defp delta(_, _), do: nil
  defp now, do: System.monotonic_time(:microsecond)
  defp print(value), do: IO.puts(JSON.encode!(value))
end

[mode, cycles | rest] = System.argv()

batches =
  case rest do
    [] -> 3
    [value] -> String.to_integer(value)
  end

ActivityProfile.run(mode, String.to_integer(cycles), batches)
