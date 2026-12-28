defmodule Spectre.Server.Runtime.Bootstrap do
  @moduledoc false

  # Builds the initial state, attaches the managed Domain and starts the application.
  # This runs on the owner, including when a reset installs a fresh session.
  alias Spectre.Agent.Compiler

  alias Spectre.Server.{
    ActivityBinding,
    ActivityMounts,
    Contracts,
    Failure,
    GAM,
    InferenceBudget,
    PermissionDiagnostics,
    Runtime,
    Session,
    Submission,
    Tool
  }

  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.Runtime.{Callbacks, Storage, Workers}

  def init_root(state) do
    send(self(), {Runtime, state.control, :recover})
    state = ActivityBinding.connect(state, :existing)

    case start_activity_mounts(state) do
      {:ok, state} ->
        register_activity_mount(state)
        init_application(state)

      {:error, reason} ->
        {:stop, {:activity_mounts_start_failed, reason}}
    end
  end

  @spec start_activity_mounts(map()) :: {:ok, map()} | {:error, term()}
  def start_activity_mounts(state) do
    if Keyword.has_key?(state.opts, :activity_mount) or ActivityMounts.mounts(state.agent) == [] do
      {:ok, state}
    else
      with {:ok, gam} <-
             GAM.pin_domain(state.gam, Workers.service_context(state, nil)),
           state = ActivityBinding.connect(%{state | gam: gam}, :start),
           {:ok, supervisor} <- ActivityMounts.start_link(state) do
        {:ok, %{state | activity_mount_supervisor: supervisor}}
      end
    end
  end

  @spec register_activity_mount(map()) :: :ok
  def register_activity_mount(state) do
    case Keyword.get(state.opts, :activity_mount_parent) do
      {parent, token} ->
        send(
          parent,
          {Runtime, token, :activity_mount_started, state.opts[:activity_mount].id, self()}
        )

      nil ->
        :ok
    end

    :ok
  end

  def initial_state(opts) do
    agent = Keyword.fetch!(opts, :agent)
    Code.ensure_loaded!(agent)

    if function_exported?(agent, :__spectre_definition__, 0) do
      Compiler.validate_server!(agent.__spectre_definition__())
    end

    server = Keyword.get(opts, :server) || server_binding(agent)
    Code.ensure_loaded!(server)
    opts = Keyword.merge(server_options(server), opts)

    opts = history_options(agent, opts)
    Contracts.validate_configuration!(server)
    PermissionDiagnostics.validate_options!(agent, opts)
    {attachment, opts} = Keyword.pop(opts, :managed_attachment)
    {activity, opts} = Keyword.pop(opts, :activity)

    opts =
      if activity || opts[:activity_mount] do
        Keyword.put(
          opts,
          :inference_budget,
          Keyword.get(opts, :activity_inference_budget, opts[:inference_budget] || [])
        )
      else
        opts
      end

    InferenceBudget.limits(inference_budget: Keyword.get(opts, :activity_inference_budget, []))

    state =
      agent
      |> new_state(server, opts, activity)
      |> Map.put(:managed_hosted, not is_nil(attachment))
      |> setup_managed_gam(attachment)

    validate_initial_state!(state)
    Map.put(state, :tool_bindings, Tool.bindings!(state))
  end

  defp initial_navigation(agent, activity, opts) do
    unless activity || opts[:activity_mount] || opts[:runtime_scope] not in [:agent, nil] do
      agent |> Spectre.Server.Runtime.Navigation.catalog() |> Spectre.Flow.Navigation.initial()
    end
  end

  defp history_options(agent, opts) do
    config =
      if function_exported?(agent, :__spectre_config__, 0),
        do: agent.__spectre_config__(),
        else: []

    limit = Keyword.get(opts, :history_limit, Keyword.get(config, :history, 50)) || 0
    unless is_integer(limit) and limit >= 0, do: raise(ArgumentError, "invalid history_limit")
    Keyword.put(opts, :history_limit, limit)
  end

  @spec setup_managed_gam(map(), Managed.attachment() | nil) :: map()
  defp setup_managed_gam(%{gam: config} = state, attachment) when is_list(config) do
    options =
      config
      |> Keyword.put(:agent, state.agent)
      |> Keyword.put(:identity, state.identity)
      |> Keyword.put(:consumer, state.consumer)
      |> Keyword.put(:runtime, self())
      |> Keyword.put(:runtime_control, state.control)
      |> Keyword.put(:runtime_epoch, state.submission_epoch)
      |> Keyword.put(:managed_attachment, attachment)
      |> Keyword.put(:options, Keyword.drop(state.opts, [:gam, :assigns, :identity]))
      |> Keyword.put(:stack_runtime, Keyword.get(state.opts, :stack_runtime))
      |> Keyword.put(:payload_store, Keyword.get(state.opts, :payload_store))

    case attachment do
      {slot, _proof, _host} ->
        case Registry.lookup(Spectre.Server.Registry, {Managed, slot}) do
          [{pid, _}] -> reattach_managed(state, options, pid, attachment)
          [] -> start_managed(state, options)
        end

      nil ->
        start_managed(state, options)
    end
  end

  defp setup_managed_gam(state, _attachment), do: Map.put(state, :managed_owner, nil)

  @spec reattach_managed(map(), keyword(), pid(), Managed.attachment()) :: map()
  defp reattach_managed(state, options, pid, attachment) do
    case Managed.reattach(pid, attachment, state.control) do
      {:ok, session} ->
        state |> Map.put(:gam_reattached, true) |> bind_managed(pid, session)

      {:error, :managed_domain_closing} ->
        Managed.close(pid)
        start_managed(state, options)

      {:error, {:reset_activation_unknown, generation, session}} ->
        if Session.activation_recorded?(session, generation) do
          Managed.close(pid)
          start_managed(state, options)
        else
          throw({:managed_gam_start_failed, :reset_activation_unknown})
        end

      {:error, reason} ->
        throw({:managed_gam_start_failed, reason})
    end
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
      start_managed(state, options)
  end

  @spec start_managed(map(), keyword()) :: map()
  defp start_managed(%{gam: config} = state, options) do
    case Managed.start_link(options) do
      {:ok, pid} ->
        bind_managed(state, pid, Managed.session(pid))

      {:error, reason} ->
        if Keyword.get(config, :storage, :ephemeral) != :ephemeral and
             Storage.decision(state, :startup, reason) == :memory do
          config = Managed.Recovery.memory_options(config)
          opts = state.opts |> Keyword.put(:checkpoint, nil) |> Keyword.put(:gam, config)
          setup_managed_gam(%{state | gam: config, opts: opts}, options[:managed_attachment])
        else
          throw({:managed_gam_start_failed, reason})
        end
    end
  end

  @spec bind_managed(map(), pid(), Session.t()) :: map()
  def bind_managed(state, pid, session) do
    opts = Session.runtime_options(session, state.opts)
    opts = Keyword.put_new_lazy(opts, :checkpoint, fn -> Managed.runtime_checkpoint(pid) end)
    opts = Keyword.put(opts, :checkpoint_domain, {pid, Managed.info(pid).domain})

    Map.merge(state, %{
      gam: {Managed, [server: pid, control: state.control]},
      managed_owner: pid,
      opts: opts,
      submission_epoch:
        session.generation || session.base_options[:runtime_epoch] || state.submission_epoch,
      session_required: not is_nil(session.generation)
    })
  end

  defp server_options(server) do
    if function_exported?(server, :__spectre_server_options__, 0),
      do: server.__spectre_server_options__(),
      else: []
  end

  def new_state(agent, server, opts, activity \\ nil) do
    %{
      agent: agent,
      server: server,
      runtime_pid: self(),
      activity: activity,
      activity_connection: nil,
      identity: Keyword.get(opts, :identity, %{}),
      assigns: Keyword.get(opts, :assigns, %{}),
      private: %{},
      opts: Keyword.delete(opts, :private),
      boot_options: Keyword.delete(opts, :private),
      reset_request: nil,
      session_required: false,
      services: Map.new(Keyword.get(opts, :services, [])),
      consumer: Keyword.get(opts, :consumer),
      gam: Keyword.get(opts, :gam),
      activity_mount_supervisor: nil,
      activity_mount_pids: %{},
      activity_mount_monitors: %{},
      activity_mount_current: %{},
      activity_mount_pid_order: [],
      workers: %{},
      pending: %{},
      pending_timers: %{},
      close_timers: %{},
      foreground: nil,
      current: nil,
      queue: :queue.new(),
      queue_limit: Keyword.get(opts, :queue_limit, 32),
      max_steps: Keyword.get(opts, :max_steps, 32),
      control: make_ref(),
      sequence: 0,
      history: [],
      chat_summary: nil,
      inference_usage: InferenceBudget.empty(),
      inference_limits: InferenceBudget.limits(opts),
      current_flow: nil,
      navigation: initial_navigation(agent, activity, opts),
      entry_policies: Spectre.Agent.EntryPolicy.catalog(agent),
      current_scope: nil,
      outbox: %{},
      inbox: %{},
      seen_events: %{},
      external_submissions: %{},
      submission_epoch: Keyword.get(opts, :session_generation) || Spectre.Identity.uuid7(),
      seen_event_order: [],
      dead_letters: %{},
      operations: %{},
      memory_dirty: %{},
      released_commands: [],
      checkpoint_revision: nil,
      active_command: nil,
      processing_result: nil,
      startup_owner: Process.get({Runtime, :startup_owner})
    }
  end

  defp validate_initial_state!(state) do
    unless is_map(state.identity) and is_map(state.assigns) and
             Submission.valid_limit?(state.opts) and
             is_integer(state.queue_limit) and state.queue_limit >= 0 and
             is_integer(state.max_steps) and state.max_steps > 0 do
      raise ArgumentError, "invalid Server identity, assigns or limits"
    end

    validate_activity_limits!(state.opts)
  end

  defp validate_activity_limits!(opts) do
    limit = Keyword.get(opts, :max_activities, :infinity)

    unless limit == :infinity or (is_integer(limit) and limit >= 0),
      do: raise(ArgumentError, "max_activities must be a non-negative integer or :infinity")

    unless Keyword.get(opts, :activity_idle, :notify) in [:notify, :fail, :keep],
      do: raise(ArgumentError, "activity_idle must be :notify, :fail or :keep")
  end

  def init_application(state) do
    {ctx, dispatch} = Callbacks.context(state, nil)

    result = Failure.capture(fn -> prepare_init(state, ctx, dispatch) end)

    case result do
      {:ok, {:ok, prepared}} ->
        {:ok, prepared |> Callbacks.commit_acquisition() |> confirm_managed()}

      {:ok, {:ok, prepared, action}} ->
        {:ok, prepared |> Callbacks.commit_acquisition() |> confirm_managed(), action}

      {:ok, other} ->
        other

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @spec confirm_managed(map()) :: map()
  defp confirm_managed(%{managed_hosted: true, managed_owner: owner} = state) do
    :ok = Managed.confirm_attachment(owner)
    state
  end

  defp confirm_managed(state), do: state

  defp prepare_init(state, ctx, dispatch) do
    case state.server.init(Keyword.get(state.opts, :init_arg), ctx) do
      {:ok, returned} ->
        {:ok, Callbacks.prepare_acquisition(state, returned, dispatch)}

      {:ok, returned, action} ->
        {:ok, Callbacks.prepare_acquisition(state, returned, dispatch),
         Callbacks.otp_action(action)}

      :ignore ->
        :ignore

      {:stop, reason} ->
        {:stop, reason}

      other ->
        {:stop, {:invalid_init_return, other}}
    end
  end

  defp server_binding(agent) do
    cond do
      function_exported?(agent, :__spectre_server__, 0) ->
        agent.__spectre_server__()

      function_exported?(agent, :__spectre_config__, 0) ->
        Keyword.fetch!(agent.__spectre_config__(), :server)

      true ->
        raise ArgumentError, "Agent has no Server binding; configure server:"
    end
  end
end
