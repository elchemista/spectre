defmodule Spectre.Server.Runtime.Workers do
  @moduledoc false

  # Builds service contexts and starts monitored work for the Runtime owner.
  # Timers and worker replies share the original Runtime envelope.
  alias Spectre.Server.{ActivityBinding, ActivityMounts, InferenceBudget, Metrics, Runtime}
  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.Runtime.Turn

  @spec managed_call(map(), atom(), list()) :: term()
  def managed_call(%{gam: {Managed, config}}, function, args),
    do: apply(Managed, function, [Keyword.fetch!(config, :server) | args])

  def managed_call(_state, _function, _args), do: {:error, :managed_gam_not_configured}

  def bridge(%{gam: nil}, _action, _args), do: {:error, :gam_not_configured}

  def bridge(%{gam: {module, bridge_opts}}, action, args) when is_list(bridge_opts) do
    args = List.update_at(args, -1, &Keyword.put(&1, :bridge_config, bridge_opts))
    apply(module, action, args)
  end

  def bridge(%{gam: module}, action, args) when is_atom(module), do: apply(module, action, args)

  def invoke({module, function}, _default, args), do: apply(module, function, args)
  def invoke(module, function, args) when is_atom(module), do: apply(module, function, args)

  def service_context(state, event) do
    %{
      agent: state.agent,
      server: state.server,
      runtime: state.runtime_pid,
      session: state.submission_epoch,
      identity: state.identity,
      activity_mount: Keyword.get(state.opts, :activity_mount),
      activity: ActivityBinding.public(state),
      activity_output: ActivityBinding.output_sink(state),
      assigns: state.assigns,
      input: if(event, do: event.input),
      interaction: Turn.event_id(event),
      received_at: if(event, do: Map.get(event, :received_at)),
      event_sequence: if(event, do: Map.get(event, :sequence)),
      routing: ActivityMounts.routing(state, event),
      history: state.history,
      chat_summary: Map.get(state, :chat_summary),
      memory: if(event, do: Map.get(event, :memory)),
      current_flow: state.current_flow,
      current_scope: state.current_scope,
      command_id: state.active_command,
      options:
        Keyword.drop(state.opts, [
          :agent,
          :server,
          :activity_mount_parent,
          :activity_mount_options,
          :identity,
          :assigns,
          :gam,
          :checkpoint,
          :activity,
          :consumer,
          :submitters,
          :services,
          :name,
          :debug,
          :init_arg,
          :queue_limit,
          :max_steps,
          :worker_timeout,
          :hibernate_after,
          :spawn_opt
        ]),
      consumer: state.consumer
    }
  end

  def start(state, kind, tag, event, opts, function, extra \\ []) do
    owner = self()
    started_at = Metrics.now()

    Metrics.emit(
      state,
      [:worker, :start],
      %{active: map_size(state.workers) + 1},
      %{kind: kind}
    )

    budget_token = if map_size(Map.get(state, :inference_limits, %{})) > 0, do: make_ref()
    ref = make_ref()

    # Closures receive only execution inputs. Capturing the owner would copy
    # its deduplication index, queues, pending work and private state per task.
    snapshot =
      Map.take(state, [
        :agent,
        :server,
        :runtime_pid,
        :submission_epoch,
        :identity,
        :opts,
        :activity,
        :activity_connection,
        :activity_mount_supervisor,
        :managed_owner,
        :assigns,
        :history,
        :chat_summary,
        :current_flow,
        :current_scope,
        :navigation,
        :active_command,
        :consumer,
        :services,
        :gam,
        :tool_bindings,
        :control
      ])

    {pid, monitor} =
      start_monitored(owner, ref, fn ->
        if budget_token, do: InferenceBudget.bind(owner, budget_token)
        send(owner, {Runtime, ref, :result, function.(snapshot)})
      end)

    timeout = Keyword.get(opts, :timeout, Keyword.get(state.opts, :worker_timeout, 30_000))

    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(owner, {Runtime, ref, :timeout}, timeout)

    worker =
      Map.merge(
        %{
          kind: kind,
          started_at: started_at,
          tag: tag,
          event: event,
          pid: pid,
          monitor: monitor,
          timer: timer,
          opts: opts
        },
        Map.new(extra)
      )

    worker = Map.put(worker, :command_id, state.active_command)
    worker = if budget_token, do: Map.put(worker, :budget_token, budget_token), else: worker

    worker =
      if state.activity,
        do: Map.put(worker, :activity_revision, state.activity.revision),
        else: worker

    entry = Map.get(state.outbox, state.active_command, %{})

    worker =
      Map.put(
        worker,
        :explicit_on_result,
        Map.get(entry, :explicit_on_result, Keyword.has_key?(opts, :on_result))
      )

    %{state | workers: Map.put(state.workers, ref, worker)}
  end

  # An immediate exit before Process.monitor/1 would lose the service's
  # reason and report :noproc. Watch the owner only while waiting to start.
  defp start_monitored(owner, ref, run) do
    {:ok, pid} =
      Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
        owner_monitor = Process.monitor(owner)

        receive do
          {^ref, :start} ->
            Process.demonitor(owner_monitor, [:flush])
            run.()

          {:DOWN, ^owner_monitor, :process, ^owner, _reason} ->
            :ok
        end
      end)

    monitor = Process.monitor(pid)
    send(pid, {ref, :start})
    {pid, monitor}
  end

  def cancel_timer(nil), do: :ok
  def cancel_timer(timer), do: Process.cancel_timer(timer)
end
