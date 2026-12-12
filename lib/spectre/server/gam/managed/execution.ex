defmodule Spectre.Server.GAM.Managed.Execution do
  @moduledoc false

  alias Spectre.Server.Activities
  alias Spectre.Server.GAM.Managed.{ActivityOwner, Attachment}

  # Only the owner can issue a worker snapshot. Keep authorization coupled
  # to the choice of fields the worker may receive.
  @spec checkout(map(), pid(), reference() | nil, map() | nil, binary() | nil) ::
          {:reply, {:ok, map()} | {:error, term()}, map()}
  def checkout(state, worker, control, origin, command_id) do
    with true <- checkout_authorized?(state, control, origin),
         snapshot = snapshot(state, origin),
         {:ok, snapshot} <- track_activity_effect(state, snapshot, worker, origin, command_id) do
      workers =
        Map.put_new_lazy(state.workers, worker, fn ->
          %{monitor: Process.monitor(worker), origin: if(origin, do: :activity, else: :root)}
        end)

      {:reply, {:ok, snapshot}, %{state | workers: workers}}
    else
      false -> {:reply, {:error, :untrusted_governance_transport}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp checkout_authorized?(%{host_monitor: nil}, nil, nil), do: true

  defp checkout_authorized?(state, control, nil),
    do: Attachment.authorized?(state, nil, control)

  defp checkout_authorized?(state, control, %{ref: ref, revision: revision})
       when is_binary(ref) and byte_size(ref) > 0 and is_integer(revision) and revision >= 0,
       do: ActivityOwner.authorized?(state, control)

  defp checkout_authorized?(_, _, _), do: false

  defp snapshot(state, origin) do
    # Ordinary proposal workers receive only their own scope and bridge
    # configuration. The independent reviewer scope never leaves its owner.
    options =
      Keyword.take(state.options, [:bindings, :store, :consent_ttl_ms, :approvals, :payload_store])

    options =
      case options[:approvals] do
        nil -> options
        config -> Keyword.put(options, :approvals, Map.take(config, [:address, :approvers]))
      end

    snapshot =
      state
      |> Map.take([:scope, :refs, :row, :mandate, :show_mandate, :effects, :journal, :gate])
      |> Map.put(:options, options)

    if origin,
      do: Map.put(snapshot, :activity_fence, state.activity_fence_token),
      else: snapshot
  end

  defp track_activity_effect(%{activity_owner: owner}, snapshot, worker, %{ref: ref}, command_id)
       when is_binary(command_id) do
    with :ok <- Activities.track_effect(owner, ref, command_id, worker),
         do: {:ok, Map.put(snapshot, :effect_observer, owner)}
  end

  defp track_activity_effect(_state, snapshot, _worker, _origin, _command_id), do: {:ok, snapshot}

  @spec context(map(), ExGAM.Act.t()) :: {:ok, map(), map()} | {:error, atom()}
  def context(state, act) do
    entry =
      Enum.find_value(state.effects, fn {_, value} -> if value.class == act.class, do: value end)

    with %{effect: effect} <- entry,
         true <- act.consequence["effect_contract_ref"] == effect.contract_ref,
         identity when is_map(identity) <- act.consequence["execution_identity"],
         true <- identity == canonical_identity(state.options[:identity]),
         frozen = Map.get(act.consequence, "execution_context", %{}),
         :ok <- validate_execution_context(frozen) do
      {:ok, effect, execution_context(state, act, frozen)}
    else
      {:error, _} = error -> error
      _ -> {:error, :managed_execution_binding_mismatch}
    end
  end

  defp validate_execution_context(%{"skill" => mount}) when not is_nil(mount),
    do: {:error, :incompatible_0_4_1_mount_execution}

  defp validate_execution_context(context) when is_map(context), do: :ok
  defp validate_execution_context(_), do: {:error, :managed_execution_binding_mismatch}

  defp execution_context(state, act, frozen) do
    options =
      Keyword.merge(
        Keyword.take(Keyword.get(state.options, :options, []), [:namespace]),
        Keyword.take(state.options, [:stack_runtime])
      )

    options =
      if frozen["namespace"],
        do: Keyword.put(options, :namespace, frozen["namespace"]),
        else: Keyword.delete(options, :namespace)

    context = %{
      agent: state.options[:agent],
      command_id: act.ref,
      identity: state.options[:identity],
      options: options,
      current_flow: frozen["current_flow"],
      current_scope: frozen["current_scope"],
      activity_mount: frozen["activity_mount"]
    }

    case frozen["activity"] do
      %{"ref" => ref, "revision" => revision} ->
        Map.put(context, :activity, %{ref: ref, revision: revision})

      nil ->
        context
    end
  end

  @spec canonical_identity(map()) :: map()
  defp canonical_identity(identity),
    do: Map.new(identity, fn {key, value} -> {to_string(key), value} end)
end
