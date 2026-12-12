defmodule Spectre.Server.GAM.Managed.Command do
  @moduledoc false

  alias ExGAM, as: GAM
  alias ExGAM.Canonical.Value
  alias ExGAM.Domain.Sequencer
  alias Spectre.Server.Activities
  alias Spectre.Server.GAM, as: Bridge
  alias Spectre.Server.GAM.Invocation
  alias Spectre.Server.GAM.Managed.{Binding, Gate, Payload}

  @policy_keys [:confirm, :message, :expires_in, :bind, :reject]

  # Runs in the invoking worker. The owner tracks its checkout until both
  # the bridge and any Activity effect observer have finished.
  @spec invoke(atom(), list(), map(), keyword(), term()) :: term()
  def invoke(function, args, context, opts, operation \\ nil) do
    with config when is_list(config) <- opts[:bridge_config],
         server when is_pid(server) <- config[:server],
         {:ok, state} <-
           GenServer.call(
             server,
             {:checkout, config[:control], Map.get(context, :activity),
              effect_command(function, context)}
           ) do
      try do
        result = invoke_bridge(function, args, context, opts, operation, state)

        if observer = state[:effect_observer],
          do: settle_observed_effect(server, observer, result)

        result
      after
        GenServer.cast(server, {:checkin, self()})
      end
    else
      _ -> {:error, :managed_gam_not_running}
    end
  end

  defp settle_observed_effect(server, {owner, control} = observer, result) do
    if Process.alive?(owner) do
      Activities.settle_effect(observer, result)
    else
      with {:ok, {replacement, _}} <- GenServer.call(server, :effect_observer),
           do: Activities.settle_effect({replacement, control}, result)
    end
  catch
    :exit, _ -> :ok
  end

  defp effect_command(function, context)
       when function in [:propose, :confirm, :explain, :resume, :recover_command],
       do: Map.get(context, :command_id)

  defp effect_command(_function, _context), do: nil

  @spec invoke_bridge(atom(), list(), map(), keyword(), term(), map()) :: term()
  defp invoke_bridge(function, args, context, opts, operation, state) do
    with {:ok, policy} <- effective_policy(args, opts, context, state),
         :ok <- validate_policy(policy) do
      context =
        Map.merge(context, %{
          managed: binding_context(state),
          managed_operation: operation,
          managed_policy: policy,
          managed_revision: managed_revision(args)
        })

      bridge = [
        scope: state.scope,
        activity_fence: state[:activity_fence],
        response_scope: response_scope(state, context),
        bindings: Binding.bindings(state, operation, policy),
        lifecycle: true,
        store: state.journal,
        consent_ttl_ms: ttl(state, policy, operation),
        ingress_opts: [
          gate: state.gate,
          renewed_command: renewed_command(function, args),
          consent_proof: Map.get(context, :consent_proof),
          source_digest: Map.get(context, :consent_source_digest),
          payload_store: state.options[:payload_store]
        ]
      ]

      case {function, Map.has_key?(state.effects, operation), Map.fetch(policy, :reject)} do
        {:propose, false, _} ->
          reject_preparation(state, context, operation, :operation_not_allowed)

        {:propose, true, {:ok, reason}} ->
          reject_preparation(state, context, operation, reason)

        _ ->
          result =
            apply(
              Bridge,
              function,
              args ++ [context, Keyword.put(opts, :bridge_config, bridge)]
            )

          cleanup_closed_show(state.gate, function, args, result)
          bound = bind_pending_deadline(state.gate, result)
          retire_previous_show(state.gate, args, bound)
          record_preflight(state, context, operation, function, bound)
      end
    end
  end

  # Only definitive refusals belong in the ledger. A failed store read or a
  # competing claim says nothing about the outcome of the original request.
  defp record_preflight(state, context, operation, :propose, {:error, reason} = result) do
    if match?({:insufficient_meter_quantity, _}, reason) or
         reason in [
           :managed_amount_exceeded,
           :managed_condition_unsatisfied,
           :invalid_meter_amount,
           :activity_operation_not_allowed
         ] do
      with {:ok, _} <- record_rejection(state, context, operation, reason), do: result
    else
      result
    end
  end

  defp record_preflight(_, _, _, _, result), do: result

  defp renewed_command(:reject, [%{kind: :consent, revision: revision, command_id: id} | _])
       when revision > 1, do: id

  defp renewed_command(_, _), do: nil

  defp managed_revision([%{kind: :consent, revision: revision} | _]), do: revision + 1
  defp managed_revision(_), do: 1

  defp response_scope(state, context) do
    proof = Map.get(context, :consent_proof)

    case Gate.external_auth(state.gate, proof) do
      {:ok, _} ->
        with {:ok, authenticated} <-
               Sequencer.authenticate(state.scope.domain.server, state.refs.scope, %{
                 gate: state.gate,
                 external_proof: proof
               }),
             {:ok, scope} <- GAM.Scope.new(state.scope.domain, authenticated) do
          scope
        else
          _ -> state.scope
        end

      _ ->
        state.scope
    end
  end

  @spec reject_preparation(map(), map(), term(), term()) :: term()
  defp reject_preparation(state, context, operation, reason) do
    with {:ok, _} <-
           Invocation.record(state.scope, context, operation,
             ingress_opts: [gate: state.gate, payload_store: state.options[:payload_store]]
           ),
         {:ok, _} <- record_rejection(state, context, operation, reason) do
      {:error, {:action_rejected, reason}}
    end
  end

  defp record_rejection(state, context, operation, reason) do
    GAM.observe(
      state.scope,
      %{
        kind: :spectre_action_rejected,
        operation: operation,
        reason: reason,
        command_id: context.command_id
      },
      ingress_opts: [gate: state.gate, payload_store: state.options[:payload_store]]
    )
  end

  @spec cleanup_closed_show(pid(), atom(), list(), term()) :: :ok
  defp cleanup_closed_show(
         gate,
         :record_lifecycle,
         [%{phase: :applied, kind: kind, show_ref: show_ref}],
         {:lifecycle_recorded, _}
       )
       when kind in [:close, :suspend] and is_binary(show_ref),
       do: Gate.close_show(gate, show_ref)

  defp cleanup_closed_show(_gate, _function, _args, _result), do: :ok

  @spec retire_previous_show(pid(), list(), term()) :: :ok
  defp retire_previous_show(
         gate,
         [%{kind: :consent, show: %{primary: %{act: %{ref: old_ref}}}} | _],
         {:pending, %{kind: :consent, show: %{primary: %{act: %{ref: new_ref}}}}}
       )
       when old_ref != new_ref,
       do: Gate.close_show(gate, old_ref)

  defp retire_previous_show(_gate, _args, _result), do: :ok

  @spec binding_context(map()) :: map()
  defp binding_context(state) do
    effects =
      Map.new(state.effects, fn {operation, entry} ->
        {operation,
         %{
           class: entry.class,
           settings: entry.settings,
           effect: Map.take(entry.effect, [:contract_ref, :schema_hash])
         }}
      end)

    state
    |> Map.take([:refs, :row, :mandate, :show_mandate, :gate])
    |> Map.put(:effects, effects)
    |> Map.put(:options, Keyword.take(state.options, [:bindings, :approvals, :payload_store]))
  end

  @spec validate_policy(term()) :: :ok | {:error, atom()}
  defp validate_policy(policy) when is_map(policy) and not is_struct(policy) do
    valid? =
      Map.keys(policy) -- @policy_keys == [] and
        is_boolean(Map.get(policy, :confirm, false)) and
        is_binary(Map.get(policy, :message, "")) and
        is_map(Map.get(policy, :bind, %{})) and
        valid_ttl?(Map.get(policy, :expires_in, :infinity)) and Value.validate(policy) == :ok

    if valid?, do: :ok, else: {:error, :invalid_managed_action_policy}
  end

  defp validate_policy(_), do: {:error, :invalid_managed_action_policy}

  @spec valid_ttl?(term()) :: boolean()
  defp valid_ttl?(:infinity), do: true
  defp valid_ttl?(value), do: is_integer(value) and value > 0

  @spec bind_pending_deadline(pid(), term()) :: term()
  defp bind_pending_deadline(_gate, {:pending, %{status: :suspended}} = result), do: result

  defp bind_pending_deadline(
         gate,
         {:pending, %{kind: :consent, presentation: presentation} = pending} = result
       ) do
    show_ref = get_in(pending, [:show, Access.key(:primary), Access.key(:act), Access.key(:ref)])

    case Gate.bind_deadline(gate, presentation.ref, pending.expires_at, show_ref) do
      :ok -> result
      {:error, _} = error -> error
    end
  end

  defp bind_pending_deadline(_gate, result), do: result

  @spec ttl(map(), map(), term()) :: pos_integer() | :infinity
  defp ttl(state, policy, operation) do
    configured = Keyword.get(state.options, :consent_ttl_ms, 300_000)

    operation_ttl =
      case Map.get(state.effects, operation) do
        nil -> configured
        entry -> Keyword.get(entry.settings, :expires_in, configured)
      end

    configured =
      if configured == :infinity, do: operation_ttl, else: min(configured, operation_ttl)

    case Map.get(policy, :expires_in) do
      ttl when is_integer(ttl) and ttl > 0 ->
        if configured == :infinity, do: ttl, else: min(ttl, configured)

      _ ->
        configured
    end
  end

  @spec effective_policy(list(), keyword(), map(), map()) :: {:ok, map()} | {:error, term()}
  defp effective_policy(args, opts, context, state) do
    with {:ok, policy} <- requested_policy(args, opts, state) do
      if is_map(policy) and
           (get_in(context, [:routing, :protected]) not in [nil, false] or
              Keyword.get(opts, :confirmation) not in [nil, false]),
         do: {:ok, Map.put(policy, :confirm, true)},
         else: {:ok, policy}
    end
  end

  defp requested_policy(
         [%{candidate: %{consequence: %{"managed_policy" => frozen}}} | _],
         _,
         state
       ) do
    with {:ok, frozen} <- restore_policy(state, frozen) do
      policy =
        @policy_keys
        |> Map.new(fn key ->
          {key, Map.get(frozen, Atom.to_string(key), Map.get(frozen, key))}
        end)
        |> Map.reject(fn {_, value} -> is_nil(value) end)

      {:ok, policy}
    end
  end

  defp requested_policy(_, opts, _), do: {:ok, Keyword.get(opts, :action_policy, %{})}

  defp restore_policy(state, frozen) do
    with {:ok, material} <-
           Payload.restore(
             state.options[:payload_store],
             frozen,
             %{kind: :operation, domain_ref: state.refs.domain}
           ) do
      policy = if is_map(material), do: Map.get(material, "managed_policy", material)
      if is_map(policy), do: {:ok, policy}, else: {:error, :invalid_operation_payload}
    end
  end
end
