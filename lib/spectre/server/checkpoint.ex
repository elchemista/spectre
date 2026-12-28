defmodule Spectre.Server.Checkpoint do
  @moduledoc """
  Explicit durable projection of Server coordination state.

  Configure `checkpoint: {store, key}` with a `Spectre.Server.Store.Disk`
  owner, or `checkpoint: {module, store_ref, key}` for an implementation of
  `Spectre.Server.Store`. The checkpoint, inbox and command outbox share one CAS revision.
  Runtime references and capabilities are never serialized. The default
  codec accepts the listed portable records; custom application structs must
  be projected into plain data by the application before acquisition.

  A cold recovery restores consent waits suspended and requires a fresh
  presentation. When a supervised Server reattaches to its live Managed GAM,
  its foreground wait resumes if Managed still holds that presentation.
  Pending governed commands keep their referenced wait uncertain until recovery
  finishes, so a concurrent resume cannot start another resolution.
  Unacknowledged governed commands require host reconciliation; they are never
  retried automatically merely because a worker result was lost.

  `checkpoint_migrator: {module, function}` receives the saved projection and
  fingerprint metadata. It returns `{:ok, projection}` or
  `{:ok, projection, %{old_dispatch_key => new_dispatch_key}}`. Reconciliation
  facts must remain unchanged; the runtime applies explicit mappings only to
  routing hints after validating each target against the current Definition.

  After an explicit migration, changed tool contracts are marked without
  rewriting their original commands or provenance. Cognitive requests complete
  with a contract-change error (or uncertainty for nonrepeatable requests).
  Known unstarted governed requests are rejected; already-started governed
  requests reconcile their original journal through GAM.

  Scoped tool adapters and exposed Flow Ports participate in the fingerprint
  through one cached digest of their code identities.

  With `payload_store: {module, options}`, the application stores the encoded
  snapshot and the coordination Store receives only an opaque reference. The
  callback runs in a supervised task; this existing ordered durability barrier
  still waits for completion before releasing effects or acknowledgements.
  `payload_timeout` defaults to 30 seconds. Failed storage never falls back to
  writing the snapshot inline. Retention and protection of external snapshots
  belong to the configured application adapter.
  """
  alias Spectre.Canonical.Value
  alias Spectre.{Definition, Route}
  alias Spectre.Payload.Store, as: PayloadStore

  alias Spectre.Server.{
    Contracts,
    Diagnostics,
    InferenceBudget,
    InputWait,
    Metrics,
    Runtime,
    SubmissionIndex,
    Tool
  }

  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.Router
  alias Spectre.Server.Store.Disk
  alias Spectre.Server.TaskGuard

  @max_bytes 16 * 1_024 * 1_024 - 16_384

  @records [
    Spectre.Input,
    Spectre.Input.Source,
    Spectre.Route,
    Spectre.Rule,
    Spectre.Flow.Constraint,
    Spectre.Server.Command,
    ExGAM.Candidate,
    ExGAM.Row,
    ExGAM.Presentation,
    ExGAM.Act,
    ExGAM.Attempt,
    ExGAM.Outcome,
    ExGAM.Decision,
    ExGAM.Evidence,
    ExGAM.Label,
    ExGAM.Condition,
    ExGAM.Disclosure,
    ExGAM.Duty,
    ExGAM.Proposal.Result,
    ExGAM.Attempt.Runner.Result
  ]

  # Keep the wire tags used by checkpoints and detached payloads before ExGAM.
  @gam_struct_tags for module <- @records,
                       "Elixir.ExGAM." <> name <- [Atom.to_string(module)],
                       into: %{},
                       do: {module, "Elixir.Spectre.GAM." <> name}
  @indexed_fields {:seen_events, :seen_event_order}
  @codec_options [allowed_structs: @records, struct_tags: @gam_struct_tags]

  def load(%{opts: opts} = state) do
    state = cache_fingerprint(state)

    case Keyword.get(opts, :checkpoint) do
      nil ->
        state

      configuration ->
        {module, store, key} = storage(configuration)
        load_entry(fetch_checkpoint(module, store, key), state)
    end
  end

  defp fetch_checkpoint(module, store, {:spectre_activity_mount, root, id} = key) do
    case module.fetch(store, key) do
      :not_found ->
        case module.fetch(store, {:spectre_skill, root, id}) do
          {:ok, _} -> {:error, :incompatible_0_4_1_mount_checkpoint}
          other -> other
        end

      current ->
        current
    end
  end

  defp fetch_checkpoint(module, store, key), do: module.fetch(store, key)

  @doc false
  @spec retire(nil | tuple()) :: term()
  def retire(nil), do: :ok

  def retire(configuration) do
    {module, store, key} = storage(configuration)

    case module.fetch(store, key) do
      {:ok, %{revision: revision}} -> module.delete(store, key, revision)
      :not_found -> :ok
      error -> error
    end
  rescue
    _ -> {:error, :checkpoint_store_unavailable}
  catch
    :exit, _ -> {:error, :checkpoint_store_unavailable}
  end

  defp load_entry(:not_found, state), do: state

  defp load_entry({:error, reason}, _state),
    do: raise(ArgumentError, "cannot load Server checkpoint: #{inspect(reason)}")

  defp load_entry({:ok, %{revision: revision, value: binary}}, state) do
    with {:ok, binary} <- restore_payload(binary, state.opts, revision),
         {:ok, saved} <- decode_snapshot(binary),
         {:ok, projection} <- migrate_if_needed(saved, state),
         :ok <- validate(projection, state),
         :ok <- validate_summary(projection[:chat_summary]),
         :ok <- validate_navigation(projection, state),
         :ok <- Contracts.validate_assigns(state.server, projection.assigns),
         projection = restore_projection(state.agent, projection),
         :ok <- Contracts.validate_retained(state.server, projection) do
      migrated? =
        Map.get(saved, :definition_fingerprint) != Map.get(projection, :definition_fingerprint)

      state |> restore_state(projection, revision) |> Map.put(:checkpoint_migrated, migrated?)
    else
      {:error, reason} -> raise ArgumentError, "invalid Server checkpoint: #{inspect(reason)}"
    end
  end

  defp restore_state(state, projection, revision) do
    recovering = recovering_pending_ids(projection.outbox, projection.pending)
    foreground = restore_foreground(state, projection.pending, recovering)
    foreground = foreground || restore_input_focus(projection.pending)

    pending =
      Map.new(projection.pending, fn {id, pending} ->
        status =
          cond do
            MapSet.member?(recovering, id) -> :uncertain
            id == foreground and not is_nil(foreground) -> :foreground
            true -> :suspended
          end

        {id, Map.put(pending, :status, status)}
      end)

    %{
      state
      | assigns: projection.assigns,
        pending: pending,
        outbox: projection.outbox,
        inbox: projection.inbox,
        seen_events: projection.seen_events,
        checkpoint_revision: revision,
        sequence: projection.sequence,
        history: projection.history,
        current_flow: projection.current_flow,
        current_scope: projection.current_scope,
        foreground: foreground,
        current: projection.current,
        queue: :queue.from_list(projection.queue)
    }
    |> optional(:interrupted_route, projection[:interrupted_route], nil)
    |> Map.merge(%{
      inference_usage:
        InferenceBudget.validate!(Map.get(projection, :inference_usage, InferenceBudget.empty())),
      chat_summary: Map.get(projection, :chat_summary),
      navigation: Spectre.Server.Runtime.Navigation.restored(projection, state[:navigation]),
      dead_letters: Map.get(projection, :dead_letters, %{}),
      operations: Map.get(projection, :operations, %{}),
      external_submissions: Map.get(projection, :external_submissions, %{}),
      seen_event_order: event_order(projection)
    })
  end

  defp restore_foreground(%{gam_reattached: true, managed_owner: owner}, pending, recovering)
       when is_pid(owner) do
    with [{id, %{kind: :consent, presentation: %{ref: ref}}}] <-
           Enum.filter(pending, fn {_id, wait} -> wait.status == :foreground end),
         false <- MapSet.member?(recovering, id),
         true <- Managed.presentation_ready?(owner, ref) do
      id
    else
      _ -> nil
    end
  end

  defp restore_foreground(_state, _pending, _recovering), do: nil

  defp restore_input_focus(pending) do
    Enum.find_value(pending, fn
      {id, %{status: :foreground, input_wait: wait}} ->
        if InputWait.live?(wait), do: id

      _ ->
        nil
    end)
  end

  defp recovering_pending_ids(outbox, pending) do
    Enum.reduce(outbox, MapSet.new(), fn {_command_id, entry}, ids ->
      case recovering_pending_id(entry, pending) do
        nil -> ids
        id -> MapSet.put(ids, id)
      end
    end)
  end

  defp recovering_pending_id(%{lifecycle: _}, _pending), do: nil
  defp recovering_pending_id(%{blocked_by: _}, _pending), do: nil
  defp recovering_pending_id(%{execution_started: false}, _pending), do: nil

  defp recovering_pending_id(%{command: %{kind: kind, args: [id]}}, pending)
       when kind in [:confirm_pending, :reject_pending, :explain_pending, :resume_pending] do
    case Map.get(pending, id) do
      %{kind: :consent} -> id
      _ -> nil
    end
  end

  defp recovering_pending_id(_entry, _pending), do: nil

  def save(%{opts: opts} = state) do
    state = cache_fingerprint(state)

    case Keyword.get(opts, :checkpoint) do
      nil ->
        state

      configuration ->
        {module, store, key} = storage(configuration)
        started = Metrics.now()
        projection = projection(state)

        with {:ok, bytes, cache} <-
               Value.encode_indexed_map(
                 projection,
                 @codec_options,
                 @indexed_fields,
                 Map.get(state, :seen_index_cache)
               ),
             size = byte_size(bytes),
             {:ok, bytes} <- protect_payload(bytes, opts, key, state.checkpoint_revision),
             {:ok, revision} <- commit(module, store, key, state.checkpoint_revision, bytes) do
          Metrics.emit(
            state,
            [:checkpoint, :stop],
            %{
              duration_us: Metrics.elapsed(started),
              bytes: size,
              stored_bytes: byte_size(bytes)
            },
            %{outcome: :ok}
          )

          Diagnostics.changed(state, revision)
          Map.put(%{state | checkpoint_revision: revision}, :seen_index_cache, cache)
        else
          {:error, reason} ->
            Metrics.emit(
              state,
              [:checkpoint, :stop],
              %{duration_us: Metrics.elapsed(started)},
              %{outcome: :error}
            )

            checkpoint_failure(state, reason)
        end
    end
  end

  defp checkpoint_failure(state, reason) do
    case Runtime.checkpoint_failed(state, reason) do
      {:ok, continued} ->
        continued

      {:error, reason} ->
        raise ArgumentError, "Server checkpoint not acquired: #{inspect(reason)}"
    end
  end

  @doc "Encodes a portable Server coordination value with the checkpoint record allowlist."
  def encode_value(value), do: Value.encode_budgeted(value, @codec_options)

  @doc """
  Decodes a portable value without loading or executing an Agent.

  This checks the codec and record allowlist only. Snapshot identity, definition
  compatibility and checkpoint structure are validated separately during load.
  """
  def decode_snapshot(binary), do: Value.decode_checked(binary, @codec_options)

  @doc "Decodes a snapshot, resolving an external payload through the configured application store."
  def decode_snapshot(binary, opts) do
    with {:ok, bytes} <- restore_payload(binary, opts, nil), do: decode_snapshot(bytes)
  end

  defp protect_payload(bytes, opts, key, revision) do
    case Keyword.get(opts, :payload_store) do
      nil ->
        {:ok, bytes}

      config ->
        context = %{kind: :server_checkpoint, key: key, expected_revision: revision}
        store_payload(config, bytes, context, opts)
    end
  end

  defp store_payload(config, bytes, context, opts) do
    with {:ok, reference} <-
           payload_work(opts, fn -> PayloadStore.put(config, bytes, context) end) do
      encode_value(%{format: "spectre/payload-checkpoint", version: 1, reference: reference})
    end
  end

  defp restore_payload(bytes, opts, revision) do
    case decode_snapshot(bytes) do
      {:ok, %{format: "spectre/payload-checkpoint", version: 1, reference: reference}} ->
        fetch_payload(Keyword.get(opts, :payload_store), reference, opts, revision)

      {:ok, _projection} ->
        {:ok, bytes}

      {:error, _} = error ->
        error
    end
  end

  defp fetch_payload(nil, _, _, _), do: {:error, :checkpoint_payload_store_required}

  defp fetch_payload(config, reference, opts, revision) do
    key =
      case Keyword.get(opts, :checkpoint) do
        nil -> nil
        configuration -> elem(storage(configuration), 2)
      end

    context = %{kind: :server_checkpoint, key: key, revision: revision}
    payload_work(opts, fn -> PayloadStore.fetch(config, reference, context) end)
  end

  # Checkpoint acquisition is an existing ordered durability barrier. The
  # callback runs outside the Runtime, but the caller still waits before effects
  # or acknowledgements can escape. Never queue unbounded pending snapshots.
  defp payload_work(opts, callback) do
    timeout = Keyword.get(opts, :payload_timeout, 30_000)

    if timeout == :infinity or (is_integer(timeout) and timeout > 0),
      do: run_payload_work(callback, timeout),
      else: {:error, :invalid_checkpoint_payload_timeout}
  end

  defp run_payload_work(callback, timeout) do
    owner = self()

    task =
      Task.Supervisor.async_nolink(Spectre.Server.TaskSupervisor, fn ->
        supervised_payload_callback(owner, callback)
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :checkpoint_payload_unavailable}
    end
  end

  defp supervised_payload_callback(owner, callback) do
    worker = self()

    case TaskGuard.start(owner, worker) do
      {:ok, _watcher} -> callback.()
      _ -> {:error, :checkpoint_payload_unavailable}
    end
  end

  @doc "Validates portable callback data using the checkpoint codec and record allowlist."
  def validate_value(value, opts \\ []) do
    Value.validate_budgeted(value, Keyword.merge(opts, @codec_options))
  end

  @doc "Maximum coordination payload size, reserving space for Store envelopes."
  def max_bytes, do: @max_bytes

  @doc false
  def coordination_reference(%{opts: opts}) do
    case Keyword.get(opts, :checkpoint) do
      nil ->
        nil

      configuration ->
        {adapter, store, key} = storage(configuration)
        %{adapter: adapter, store: store, key: key}
    end
  end

  @doc false
  def tool_reference(%{opts: opts} = state) do
    case coordination_reference(state) do
      nil ->
        nil

      %{adapter: adapter, store: store, key: key} = reference ->
        if Keyword.get(opts, :payload_store) do
          reader = %{
            adapter: adapter,
            store: store,
            opts: Keyword.take(opts, [:checkpoint, :payload_store, :payload_timeout])
          }

          %{adapter: __MODULE__, store: reader, key: key}
        else
          reference
        end
    end
  end

  @doc false
  def fetch(%{adapter: adapter, store: store, opts: opts}, key) do
    with {:ok, %{value: bytes, revision: revision} = entry} <- adapter.fetch(store, key),
         {:ok, resolved} <- restore_payload(bytes, opts, revision),
         do: {:ok, %{entry | value: resolved}}
  end

  @doc false
  def entries(%{adapter: adapter, store: store}, key, limit) do
    if function_exported?(adapter, :entries, 3),
      do: adapter.entries(store, key, limit),
      else: {:error, :checkpoint_history_unavailable}
  end

  @doc false
  def validate_state(%{opts: opts} = state, codec_opts \\ []) do
    if Keyword.get(opts, :checkpoint) do
      options =
        codec_opts |> Keyword.put_new(:max_bytes, @max_bytes) |> Keyword.merge(@codec_options)

      Value.validate_indexed_map(
        projection(state),
        options,
        @indexed_fields,
        Map.get(state, :seen_index_cache)
      )
    else
      :ok
    end
  end

  defp event_order(state),
    do: Map.get_lazy(state, :seen_event_order, fn -> Map.keys(state.seen_events) end)

  defp projection(state) do
    %{
      version: 1,
      agent: state.agent,
      server: state.server,
      identity: state.identity,
      definition_fingerprint: cached_fingerprint(state),
      assigns: state.assigns,
      pending: project_entries(state.pending, :origin),
      outbox: project_entries(state.outbox),
      inbox: project_inbox(state.inbox),
      seen_events: state.seen_events,
      external_submissions: Map.get(state, :external_submissions, %{}),
      dead_letters: Map.get(state, :dead_letters, %{}),
      operations: project_entries(Map.get(state, :operations, %{})),
      seen_event_order: event_order(state),
      sequence: state.sequence,
      history: state.history,
      current_flow: state.current_flow,
      current_scope: state.current_scope,
      current: project_event(state.current),
      queue: Enum.map(:queue.to_list(state.queue), &project_event/1)
    }
    |> optional(:navigation, state[:navigation], nil)
    |> optional(:interrupted_route, state[:interrupted_route], nil)
    |> optional(:chat_summary, Map.get(state, :chat_summary), nil)
    |> optional(
      :inference_usage,
      Map.get(state, :inference_usage, InferenceBudget.empty()),
      InferenceBudget.empty()
    )
  end

  defp optional(map, _, default, default), do: map
  defp optional(map, key, value, _), do: Map.put(map, key, value)

  defp validate_navigation(%{navigation: navigation}, state) do
    catalog =
      if state[:navigation], do: Spectre.Server.Runtime.Navigation.catalog(state.agent), else: []

    Spectre.Flow.Navigation.validate_snapshot(navigation, catalog)
  end

  defp validate_navigation(_, _), do: :ok

  defp validate_summary(nil), do: :ok
  defp validate_summary(value) when is_binary(value), do: :ok
  defp validate_summary(_), do: {:error, :invalid_chat_summary}

  defp storage({store, key}), do: {Disk, store, key}
  defp storage({module, store, key}) when is_atom(module), do: {module, store, key}

  defp commit(module, store, key, revision, bytes) do
    if is_nil(revision),
      do: module.put_new(store, key, bytes),
      else: module.compare_and_swap(store, key, revision, bytes)
  catch
    :exit, _ -> {:error, :checkpoint_store_unavailable}
  end

  # Raw transport data and executable legacy route definitions are deliberately
  # excluded. Durable callbacks retain the canonical input and dispatch key.
  def project_event(nil), do: nil

  def project_event(event) do
    input = %{event.input | raw: nil}
    routing = project_routing(event.routing)
    # Transport receipts are one-use runtime credentials and stay in memory.
    event |> Map.delete(:consent_proof) |> Map.merge(%{input: input, routing: routing})
  end

  defp project_entries(entries, field \\ :event),
    do:
      Map.new(entries, fn {id, value} ->
        {id, Map.update(value, field, nil, &project_event/1)}
      end)

  defp project_inbox(inbox) do
    Map.new(inbox, fn {id, %{worker: worker, result: result} = entry} ->
      {id,
       %{
         entry
         | worker: Map.update(worker, :event, nil, &project_event/1),
           result: project_result(worker.kind, result)
       }}
    end)
  end

  defp project_result(kind, {tag, key, routing})
       when {kind, tag} in [{:route, :ok}, {:interrupt, :interrupt}],
       do: {tag, key, project_routing(Map.put(routing, :route_key, key))}

  defp project_result(:route, {:unmatched, routing}),
    do: {:unmatched, project_routing(routing)}

  defp project_result(:prepare_input, {:ok, input, memory}),
    do: {:ok, %{input | raw: nil}, memory}

  # Model selection objects may contain live bindings. Keep only the portable
  # consolidated result; inference telemetry has its own lifecycle.
  defp project_result(:generate, {:generated, generated}),
    do: {:generated, Map.drop(generated, [:inference])}

  defp project_result(_kind, result), do: result

  defp project_routing(routing) do
    snapshot = route_snapshot(Map.get(routing, :route), Map.get(routing, :route_key))

    routing =
      Map.take(routing, [
        :route_key,
        :protected,
        :reason,
        :scope,
        :input,
        :previous_route_keys,
        :params
      ])

    routing = if snapshot, do: Map.put(routing, :checkpoint_route, snapshot), else: routing

    case Map.fetch(routing, :input) do
      {:ok, %Spectre.Input{} = input} -> Map.put(routing, :input, %{input | raw: nil})
      {:ok, nil} -> Map.delete(routing, :input)
      :error -> routing
    end
  end

  # The selected rule is resolved by its immutable dispatch identity, never by
  # classifying the input again. Full mount ownership, prompt injections and
  # inference constraints come from the fenced compiled Definition.
  @doc "Restores an exact selected route without invoking any routing strategy."
  def restore_routing(agent, routing) when is_map(routing) do
    restore_route_snapshot(agent, routing, Map.get(routing, :checkpoint_route))
  rescue
    error -> {:error, {:checkpoint_route_restore_failed, error.__struct__}}
  end

  defp restore_route_snapshot(agent, routing, %{
         kind: :definition_rule,
         key: key,
         attributes: attributes
       }) do
    case matching_rules(agent, key) do
      [rule] ->
        route = rule |> Route.from_rule(:checkpoint, nil) |> struct(attributes)
        {:ok, routing |> Map.delete(:checkpoint_route) |> Map.put(:route, route)}

      [] ->
        {:error, {:checkpoint_route_not_found, key}}

      _ ->
        {:error, {:checkpoint_route_ambiguous, key}}
    end
  end

  defp restore_route_snapshot(_agent, routing, %{kind: :portable, value: %Route{} = route}),
    do: {:ok, routing |> Map.delete(:checkpoint_route) |> Map.put(:route, route)}

  defp restore_route_snapshot(_agent, routing, nil) do
    if Map.get(routing, :route_key),
      do: {:error, :checkpoint_route_metadata_missing},
      else: {:ok, routing}
  end

  defp restore_route_snapshot(_agent, _routing, _snapshot),
    do: {:error, :invalid_checkpoint_route}

  defp matching_rules(agent, key) do
    if definition_module?(agent) do
      agent
      |> Definition.rules()
      |> Enum.map(&Spectre.Rule.new/1)
      |> Enum.filter(fn rule ->
        Router.dispatch_key(Route.from_rule(rule, :checkpoint, nil)) == key
      end)
    else
      []
    end
  end

  defp route_snapshot(%Route{rule: %{}} = route, key) do
    %{
      kind: :definition_rule,
      key: key || Router.dispatch_key(route),
      attributes:
        Map.take(Map.from_struct(route), [
          :strategy,
          :confidence,
          :margin,
          :accepted?,
          :scores,
          :labels,
          :terminal?,
          :escalation_reason
        ])
    }
  end

  defp route_snapshot(%Route{} = route, _key), do: %{kind: :portable, value: %{route | raw: nil}}
  defp route_snapshot(nil, _key), do: nil

  defp restore_projection(agent, projection) do
    operations =
      Map.new(Map.get(projection, :operations, %{}), fn {id, entry} ->
        {id, Map.update(entry, :event, nil, &restore_event(agent, &1))}
      end)

    projection = Map.put(projection, :operations, operations)

    %{
      projection
      | current: restore_event(agent, projection.current),
        queue: Enum.map(projection.queue, &restore_event(agent, &1)),
        pending:
          Map.new(projection.pending, fn {id, pending} ->
            {id, Map.update(pending, :origin, nil, &restore_event(agent, &1))}
          end),
        outbox:
          Map.new(projection.outbox, fn {id, entry} ->
            {id, Map.update(entry, :event, nil, &restore_event(agent, &1))}
          end),
        inbox:
          Map.new(projection.inbox, fn {id, entry} ->
            worker = Map.update(entry.worker, :event, nil, &restore_event(agent, &1))

            result =
              case {worker.kind, entry.result} do
                {:route, {:ok, key, routing}} ->
                  {:ok, key, restore_routing!(agent, routing)}

                {:interrupt, {:interrupt, key, routing}} ->
                  {:interrupt, key, restore_routing!(agent, routing)}

                {:route, {:unmatched, routing}} ->
                  {:unmatched, restore_routing!(agent, routing)}

                _ ->
                  entry.result
              end

            {id, %{entry | worker: worker, result: result}}
          end)
    }
  end

  defp restore_event(_agent, nil), do: nil
  defp restore_event(agent, event), do: %{event | routing: restore_routing!(agent, event.routing)}

  defp restore_routing!(agent, routing) do
    case restore_routing(agent, routing) do
      {:ok, routing} ->
        routing

      {:error, reason} ->
        raise ArgumentError, "cannot restore checkpoint routing: #{inspect(reason)}"
    end
  end

  defp definition_module?(agent) do
    Code.ensure_loaded?(agent) and
      (function_exported?(agent, :__spectre_definition__, 0) or
         function_exported?(agent, :__spectre_rules__, 0))
  end

  defp definition_fingerprint(state) do
    {definition_modules, flow_modules} =
      if definition_module?(state.agent) do
        definition_modules(state.agent, {MapSet.new(), MapSet.new()})
      else
        {MapSet.new([state.agent]), MapSet.new()}
      end

    modules =
      definition_modules
      |> MapSet.put(state.server)
      |> MapSet.union(MapSet.new(Tool.adapter_modules(state.server)))

    binding_modules =
      state
      |> Map.get(:tool_bindings, %{})
      |> Tool.scoped_adapter_modules()
      |> MapSet.union(flow_modules)
      |> MapSet.difference(modules)

    canonical =
      if definition_module?(state.agent) do
        case Definition.canonical(state.agent) do
          {:ok, value} -> value |> Definition.Canonical.ref() |> Definition.Ref.to_string()
          # Compiled modules without portable prompt assets still have a strict
          # code fence, including mounted Activity and extension code identities.
          {:error, _} -> :compiled_code_identity
        end
      else
        :compiled_code_identity
      end

    %{
      version: 1,
      canonical: canonical,
      modules: code_identities(modules),
      checkpoint_version: Keyword.get(state.opts, :checkpoint_version, 1)
    }
    |> put_binding_code_digest(binding_modules)
  end

  defp code_identities(modules) do
    modules
    |> Enum.sort()
    |> Enum.map(fn module ->
      Code.ensure_loaded!(module)
      {module, module.module_info(:md5)}
    end)
  end

  defp put_binding_code_digest(fingerprint, binding_modules) do
    case code_identities(binding_modules) do
      [] ->
        fingerprint

      identities ->
        bytes = :erlang.term_to_binary(identities, [:deterministic])
        Map.put(fingerprint, :binding_code_digest, :crypto.hash(:sha256, bytes))
    end
  end

  @doc false
  def refresh_fingerprint(state),
    do: Map.put(state, :definition_fingerprint_cache, definition_fingerprint(state))

  @doc false
  @spec validate_hot_upgrade(map(), map()) :: :ok | {:error, :checkpoint_binding_changed}
  def validate_hot_upgrade(state, upgraded) do
    from = Map.get(cached_fingerprint(state), :binding_code_digest)
    to = Map.get(cached_fingerprint(upgraded), :binding_code_digest)

    # Restored continuations can be migrated against their saved routing hints.
    # A live worker or wait can still return to the previous callback contract.
    active? =
      not is_nil(state.current) or not :queue.is_empty(state.queue) or
        Enum.any?(
          [state.pending, state.outbox, state.inbox, state.workers, state.operations],
          &(map_size(&1) > 0)
        )

    if from != to and active?, do: {:error, :checkpoint_binding_changed}, else: :ok
  end

  defp cache_fingerprint(state) do
    if Map.has_key?(state, :definition_fingerprint_cache),
      do: state,
      else: refresh_fingerprint(state)
  end

  defp cached_fingerprint(state),
    do:
      Map.get_lazy(state, :definition_fingerprint_cache, fn -> definition_fingerprint(state) end)

  # A code change requires an explicit host migration. Its callback may evolve
  # application assigns, but must preserve exact governed commands, pending
  # proofs and already-acquired inbox facts for subsequent reconciliation.
  defp migrate_if_needed(projection, state) do
    if Map.get(projection, :definition_fingerprint) == cached_fingerprint(state) do
      {:ok, projection}
    else
      migrate_projection(Keyword.get(state.opts, :checkpoint_migrator), projection, state)
    end
  end

  defp migrate_projection(nil, projection, _state), do: {:ok, projection}

  defp migrate_projection({module, function}, projection, state) do
    metadata = %{
      agent: state.agent,
      server: state.server,
      schema_version: 1,
      from: Map.get(projection, :definition_fingerprint),
      to: cached_fingerprint(state)
    }

    with {:ok, migrated, mappings} <-
           migration_result(apply(module, function, [projection, metadata])),
         :ok <- preserve_reconciliation(projection, migrated),
         {:ok, targets} <- migration_targets(state.agent, mappings) do
      migrated = remap_projection(migrated, targets)
      {:ok, Map.put(migrated, :definition_fingerprint, cached_fingerprint(state))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_checkpoint_migration}
    end
  end

  defp migrate_projection(_, _, _), do: {:error, :invalid_checkpoint_migrator}

  defp migration_result({:ok, projection}) when is_map(projection),
    do: {:ok, projection, %{}}

  defp migration_result({:ok, projection, mappings})
       when is_map(projection) and is_map(mappings) and not is_struct(mappings),
       do: {:ok, projection, mappings}

  defp migration_result({:error, _} = error), do: error
  defp migration_result(_), do: {:error, :invalid_checkpoint_migration}

  defp migration_targets(agent, mappings) do
    Enum.reduce_while(mappings, {:ok, %{}}, fn {old_key, new_key}, {:ok, targets} ->
      case matching_rules(agent, new_key) do
        [rule] -> {:cont, {:ok, Map.put(targets, old_key, {new_key, rule})}}
        [] -> {:halt, {:error, {:checkpoint_route_not_found, new_key}}}
        _ -> {:halt, {:error, {:checkpoint_route_ambiguous, new_key}}}
      end
    end)
  end

  defp remap_projection(projection, targets) when map_size(targets) == 0, do: projection

  defp remap_projection(projection, targets) do
    %{
      projection
      | current: remap_event(projection.current, targets),
        queue: Enum.map(projection.queue, &remap_event(&1, targets)),
        pending: remap_entries(projection.pending, :origin, targets),
        outbox: remap_entries(projection.outbox, :event, targets),
        inbox: remap_inbox(projection.inbox, targets)
    }
    |> Map.update(:operations, %{}, &remap_entries(&1, :event, targets))
  end

  defp remap_entries(entries, field, targets) do
    Map.new(entries, fn {id, entry} ->
      {id, Map.update!(entry, field, &remap_event(&1, targets))}
    end)
  end

  defp remap_inbox(inbox, targets) do
    Map.new(inbox, fn {id, entry} ->
      worker = Map.update!(entry.worker, :event, &remap_event(&1, targets))
      result = remap_result(worker.kind, entry.result, targets)
      {id, %{entry | worker: worker, result: result}}
    end)
  end

  defp remap_result(:route, {:ok, key, routing}, targets),
    do: {:ok, remap_key(key, targets), remap_routing(routing, targets)}

  defp remap_result(:interrupt, {:interrupt, key, routing}, targets),
    do: {:interrupt, remap_key(key, targets), remap_routing(routing, targets)}

  defp remap_result(:route, {:unmatched, routing}, targets),
    do: {:unmatched, remap_routing(routing, targets)}

  defp remap_result(_kind, result, _targets), do: result

  defp remap_key(key, targets) do
    case Map.fetch(targets, key) do
      {:ok, {new_key, _rule}} -> new_key
      :error -> key
    end
  end

  defp remap_event(nil, _targets), do: nil
  defp remap_event(event, targets), do: %{event | routing: remap_routing(event.routing, targets)}

  defp remap_routing(
         %{checkpoint_route: %{kind: :definition_rule, key: key} = snapshot} = routing,
         targets
       ) do
    case Map.fetch(targets, key) do
      {:ok, {new_key, rule}} ->
        routing
        |> Map.put(:route_key, new_key)
        |> Map.put(:checkpoint_route, %{snapshot | key: new_key})
        |> Map.put(:scope, rule.scope)
        |> Map.put(:protected, Keyword.get(rule.opts, :protected, false))
        |> Map.update(:previous_route_keys, [key], &Enum.uniq(&1 ++ [key]))

      :error ->
        routing
    end
  end

  defp remap_routing(routing, _targets), do: routing

  defp preserve_reconciliation(saved, migrated) do
    immutable = [
      :version,
      :agent,
      :server,
      :identity,
      :sequence,
      :current,
      :queue,
      :outbox,
      :inbox,
      :pending,
      :seen_events,
      :external_submissions,
      :seen_event_order,
      :operations,
      :dead_letters
    ]

    if Enum.all?(immutable, &(Map.get(saved, &1) == Map.get(migrated, &1))),
      do: :ok,
      else: {:error, :checkpoint_migration_changed_reconciliation}
  end

  defp definition_modules(module, {seen, flows}) do
    if MapSet.member?(seen, module) do
      {seen, flows}
    else
      definition = Definition.fetch!(module)
      seen = MapSet.put(seen, module)

      seen =
        Enum.reduce(definition.extensions, seen, fn extension, seen ->
          MapSet.put(seen, extension.module)
        end)

      seen = if definition.stack, do: MapSet.put(seen, definition.stack), else: seen

      flows = Enum.reduce(definition.rules, flows, &collect_flow_module/2)

      Enum.reduce(definition.activity_mounts, {seen, flows}, fn mount, accumulator ->
        definition_modules(mount.module, accumulator)
      end)
    end
  end

  defp collect_flow_module(%{handler: {:server, _, [flow_port: {_, _, module}]}}, set),
    do: MapSet.put(set, module)

  defp collect_flow_module(_, set), do: set

  defp validate(%{version: 1, agent: agent, server: server, identity: identity} = value, state) do
    cond do
      agent != state.agent or server != state.server ->
        {:error, :checkpoint_definition_mismatch}

      identity != state.identity ->
        {:error, :checkpoint_identity_mismatch}

      Map.get(value, :definition_fingerprint) != cached_fingerprint(state) ->
        {:error, :checkpoint_definition_fingerprint_mismatch}

      not Enum.all?(
        [:assigns, :pending, :outbox, :inbox, :seen_events],
        &is_map(Map.get(value, &1))
      ) ->
        {:error, :invalid_checkpoint_shape}

      not is_integer(value.sequence) ->
        {:error, :invalid_checkpoint_sequence}

      not SubmissionIndex.valid?(Map.get(value, :external_submissions, %{})) ->
        {:error, :invalid_checkpoint_submissions}

      true ->
        :ok
    end
  end

  defp validate(_, _), do: {:error, :unsupported_checkpoint_version}
end
