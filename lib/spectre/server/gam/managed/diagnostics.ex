defmodule Spectre.Server.GAM.Managed.Diagnostics do
  @moduledoc false

  alias ExGAM.Domain.Notifications
  alias Spectre.Server.GAM.Managed.{Balance, CommandStatus, Reconciliation}

  @max_reads 4
  @read_timeout 4_000

  @spec normalize_page(term()) :: term()
  def normalize_page({:ok, %{records: records} = page}),
    do: {:ok, %{page | records: Enum.map(records, &activity_record/1)}}

  def normalize_page(result), do: result

  defp activity_record(%{event: :spectre_skill_invocation} = record),
    do:
      record
      |> Map.delete(:skill)
      |> Map.merge(%{activity_mount: record[:skill], event: :spectre_activity_mount_invocation})

  defp activity_record(record), do: Map.delete(record, :skill)

  # All reads share the same bounded set of monitored workers. Reconciliation
  # also reserves the Attempt until its observer finishes.
  @spec read(map(), GenServer.from(), tuple()) :: {:reply, term(), map()}
  def read(state, from, request) do
    if busy?(state) do
      {:reply, {:error, :busy}, state}
    else
      work = diagnostic_read(request, state.scope, state.mandate.ref)
      {:reply, :started, start_read(state, from, work, @read_timeout, %{})}
    end
  end

  @spec reconcile(map(), GenServer.from(), binary()) :: {:reply, term(), map()}
  def reconcile(state, from, ref) do
    reads = Map.get(state, :diagnostic_reads, %{})

    if busy?(state) or Enum.any?(reads, fn {_, read} -> Map.get(read, :attempt) == ref end) do
      {:reply, {:error, :busy}, state}
    else
      opts = [
        managed: self(),
        domain_ref: state.refs.domain,
        payload_store: state.options[:payload_store]
      ]

      scope = state.scope
      work = fn -> Reconciliation.run(scope, ref, opts) end
      {:reply, :started, start_read(state, from, work, 15_000, %{attempt: ref})}
    end
  end

  defp busy?(state),
    do: state.closing or map_size(Map.get(state, :diagnostic_reads, %{})) >= @max_reads

  @spec query(map(), GenServer.from() | :refresh, term()) :: tuple()
  def query(state, from, request) do
    if busy?(state) do
      if from == :refresh do
        {:noreply, state}
      else
        {:reply, {:error, :diagnostic_source_unavailable}, state}
      end
    else
      domain = state.scope.domain.server
      query = if request == :head, do: :head, else: {:query, state.scope, request}
      work = fn -> GenServer.call(domain, query, 3_500) end
      {:noreply, start_read(state, from, work, @read_timeout, %{})}
    end
  end

  defp diagnostic_read({:balance, name}, scope, mandate),
    do: fn -> Balance.read(scope, mandate, name) end

  defp diagnostic_read({:status, id, pending}, scope, _),
    do: fn -> CommandStatus.read(scope, id, pending) end

  defp start_read(state, from, work, timeout, metadata) do
    owner = self()
    token = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          try do
            work.()
          catch
            :exit, _ -> {:error, :diagnostic_source_unavailable}
          end

        send(owner, {:diagnostic_read, token, result})
      end)

    timer = Process.send_after(self(), {:diagnostic_read_timeout, token}, timeout)
    read = Map.merge(metadata, %{pid: pid, monitor: monitor, timer: timer, from: from})
    reads = Map.get(state, :diagnostic_reads, %{})
    Map.put(state, :diagnostic_reads, Map.put(reads, token, read))
  end

  @spec finish(map(), reference(), term()) :: map()
  def finish(state, token, result) do
    case Map.pop(Map.get(state, :diagnostic_reads, %{}), token) do
      {nil, _} ->
        state

      {read, remaining} ->
        Process.cancel_timer(read.timer)
        Process.demonitor(read.monitor, [:flush])
        if Process.alive?(read.pid), do: Process.exit(read.pid, :kill)

        case {read.from, result} do
          {:refresh, {:ok, %{revision: revision}}} ->
            send(self(), {:diagnostics_revision, revision})

          {:refresh, _} ->
            :ok

          {from, {:error, :diagnostic_source_unavailable}} when is_map_key(read, :attempt) ->
            GenServer.reply(from, {:error, :observation_unavailable})

          {from, result} ->
            GenServer.reply(from, result)
        end

        Map.put(state, :diagnostic_reads, remaining)
    end
  end

  @spec read_token(map(), reference()) :: reference() | nil
  def read_token(state, monitor) do
    Enum.find_value(Map.get(state, :diagnostic_reads, %{}), fn {token, read} ->
      if read.monitor == monitor, do: token
    end)
  end

  @spec stop_reads(map()) :: :ok
  def stop_reads(state) do
    Enum.each(Map.get(state, :diagnostic_reads, %{}), fn {_token, read} ->
      Process.cancel_timer(read.timer)
      Process.exit(read.pid, :kill)

      if read.from != :refresh,
        do: GenServer.reply(read.from, {:error, :diagnostic_source_unavailable})
    end)
  end

  @spec subscribe(map()) :: {:ok | {:error, atom()}, map()}
  def subscribe(state) do
    notifier = Map.get(state, :diagnostics_notifier)

    if is_pid(notifier) and Process.alive?(notifier) do
      {:ok, state}
    else
      resubscribe_diagnostics(state)
    end
  end

  defp resubscribe_diagnostics(state) do
    if monitor = Map.get(state, :diagnostics_monitor), do: Process.demonitor(monitor, [:flush])

    case Notifications.subscribe(state.refs.domain) do
      {:ok, notifier} ->
        if timer = Map.get(state, :diagnostics_retry), do: Process.cancel_timer(timer)

        state =
          Map.merge(state, %{
            diagnostics_notifier: notifier,
            diagnostics_monitor: Process.monitor(notifier),
            diagnostics_retry: nil,
            diagnostics_registered: true
          })

        {:noreply, state} = query(state, :refresh, :head)
        {:ok, state}

      {:error, _} ->
        # Subscription is an accepted intent, even while its disposable
        # notification process is being replaced. Checkpoint delivery stays on.
        {:ok, retry_diagnostics_subscription(state)}
    end
  end

  @spec changed(map(), non_neg_integer()) :: map()
  def changed(state, revision) do
    unless Map.get(state, :diagnostics_timer),
      do: Process.send_after(self(), :diagnostics_flush, 50)

    state
    |> Map.put(:diagnostics_timer, true)
    |> Map.put(:diagnostics_revision, max(revision, Map.get(state, :diagnostics_revision, 0)))
  end

  @spec flush(map()) :: map()
  def flush(state) do
    if is_pid(state.options[:consumer]) do
      send(
        state.options[:consumer],
        {Spectre.Server, state.options[:runtime],
         {:diagnostics_changed,
          %{source: :gam, revision: Map.get(state, :diagnostics_revision, 0)}}}
      )
    end

    Map.put(state, :diagnostics_timer, false)
  end

  @spec resubscribe(map()) :: map()
  def resubscribe(state) do
    state = Map.put(state, :diagnostics_retry, nil)
    if state.closing, do: state, else: elem(subscribe(state), 1)
  end

  @spec disconnected(map()) :: map()
  def disconnected(state) do
    state = Map.merge(state, %{diagnostics_notifier: nil, diagnostics_monitor: nil})
    retry_diagnostics_subscription(state)
  end

  @spec retry_diagnostics_subscription(map()) :: map()
  defp retry_diagnostics_subscription(state) do
    if Map.get(state, :diagnostics_retry) || state.closing do
      state
    else
      Map.put(
        state,
        :diagnostics_retry,
        Process.send_after(self(), :diagnostics_resubscribe, 100)
      )
    end
  end
end
