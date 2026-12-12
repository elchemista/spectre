defmodule Spectre.Server.Runtime.Consent do
  @moduledoc false

  # Binds decisions to their presentation and relays authenticated mount replies.
  alias Spectre.Server.{Activities, ActivityBinding, ActivityMounts, Failure, Runtime}
  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.Runtime.{ActivityControl, Input, Notifications, Turn, Workers}

  @spec accept(map(), String.t(), :confirm | :reject, String.t()) :: tuple()
  def accept(state, ref, decision, proof) do
    pending = Map.get(state.pending, state.foreground)

    if pending && get_in(pending, [:presentation, Access.key(:ref)]) == ref &&
         pending.status == :foreground do
      input = Spectre.Input.new(if decision == :confirm, do: "confermo", else: "annulla")
      Input.accept(state, input, nil, nil, {pending.id, pending.revision}, proof)
    else
      {:reply, {:error, :stale_presentation}, state}
    end
  end

  @spec textual_consent_proof(map(), Spectre.Input.t(), pid()) :: String.t() | nil
  def textual_consent_proof(%{gam: {Managed, _}} = state, input, caller) do
    with true <- caller == state.consumer,
         %{kind: :consent, presentation: %{ref: ref}} <- Map.get(state.pending, state.foreground),
         {:ok, proof} <- authorize_reply(state, ref, input.text, caller) do
      proof
    else
      _ -> nil
    end
  end

  def textual_consent_proof(_state, _input, _caller), do: nil

  @spec authorize_reply(map(), binary(), binary(), pid()) :: {:ok, binary()} | {:error, term()}
  defp authorize_reply(state, ref, text, caller) do
    case decision_from_text(text) do
      nil -> Workers.managed_call(state, :authorize_input, [ref, text, caller])
      decision -> Workers.managed_call(state, :authorize_decision, [ref, decision, caller])
    end
  end

  @spec decision_from_text(String.t()) :: :confirm | :reject | nil
  defp decision_from_text(text) do
    case String.downcase(String.trim(text)) do
      answer when answer in ["yes", "confirm", "confermo", "si", "sì"] -> :confirm
      answer when answer in ["no", "cancel", "annulla"] -> :reject
      _ -> nil
    end
  end

  @spec dispatch(map(), term(), binary(), atom(), GenServer.from()) :: tuple()
  def dispatch(state, activity_mount, ref, decision, {caller, _} = from)
      when activity_mount in [nil, :agent] do
    with true <- valid_decision_target?(Map.get(state.pending, state.foreground), ref),
         {:ok, proof} <- Workers.managed_call(state, :authorize_decision, [ref, decision, caller]) do
      accept(state, ref, decision, proof)
    else
      false -> start_activity_decision(state, ref, decision, from)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def dispatch(state, activity_mount, ref, decision, from) do
    case ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount) do
      {:ok, child} ->
        start_decision_query(state, child, from, ref, decision)
        {:noreply, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp start_activity_decision(state, ref, decision, {caller, _} = from) do
    with {:ok, pid, token, revision} <- ActivityBinding.presentation(state, ref),
         {:ok, proof} <- Workers.managed_call(state, :authorize_decision, [ref, decision, caller]) do
      relay_decision(
        state,
        pid,
        {Activities, token, :decision, revision, ref, decision, proof},
        from
      )
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale_presentation}, state}
    end
  end

  def relay_decision(state, ref, decision, proof, from, fallback) do
    case ActivityBinding.presentation(state, ref) do
      {:ok, pid, token, revision} ->
        relay_decision(
          state,
          pid,
          {Activities, token, :decision, revision, ref, decision, proof},
          from
        )

      _ ->
        {:reply, fallback, state}
    end
  end

  def relay_decision(state, pid, message, from) do
    case Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
           GenServer.reply(from, activity_decision_reply(pid, message))
         end) do
      {:ok, _pid} -> {:noreply, state}
      {:error, _reason} -> {:reply, {:error, :activity_unavailable}, state}
    end
  end

  defp activity_decision_reply(pid, message) do
    GenServer.call(pid, message, 2_500)
  catch
    :exit, {:timeout, _} -> {:error, :decision_outcome_unknown}
    :exit, _ -> {:error, :activity_unavailable}
  end

  @spec start_decision_query(map(), pid(), GenServer.from(), binary(), atom()) :: {:ok, pid()}
  defp start_decision_query(state, child, from, ref, decision) do
    owner = self()
    token = state.control

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      result = Failure.capture(fn -> foreground_activity_mount_pending(child) end)
      send(owner, {Runtime, token, :decision_ready, from, child, ref, decision, result})
    end)
  end

  @spec valid_decision_target?(map() | nil, binary()) :: boolean()
  def valid_decision_target?(
        %{kind: :consent, status: :foreground, presentation: %{ref: ref}},
        ref
      ),
      do: true

  def valid_decision_target?(_pending, _ref), do: false

  @spec start_transport_query(map(), pid(), GenServer.from(), term(), keyword()) :: {:ok, pid()}
  def start_transport_query(state, child, from, value, opts) do
    owner = self()
    token = state.control

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      result = Failure.capture(fn -> foreground_activity_mount_pending(child) end)
      send(owner, {Runtime, token, :transport_ready, from, child, value, opts, result})
    end)
  end

  @spec foreground_activity_mount_pending(pid()) :: map() | nil
  defp foreground_activity_mount_pending(child) do
    status = GenServer.call(child, {Runtime, :status}, 1_500)
    Enum.find(status.pending, &(Map.get(&1, :status) == :foreground))
  end

  @spec relay_request(map(), pid(), GenServer.from(), tuple()) :: {:ok, pid()}
  def relay_request(state, child, from, request) do
    token = state.control

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      reply =
        case call_activity_mount(child, token, request) do
          {:ok, reply} -> reply
          {:error, reason} -> {:error, {:activity_mount_unavailable, reason}}
        end

      GenServer.reply(from, reply)
    end)
  end

  defp call_activity_mount(child, token, request) do
    Failure.capture(fn -> activity_mount_reply(child, token, request) end)
  end

  defp activity_mount_reply(child, token, request) do
    GenServer.call(child, {Runtime, :relay, token, request}, 2_000)
  catch
    :exit, {:timeout, _} when elem(request, 0) == :decision ->
      {:error, :decision_outcome_unknown}
  end

  def apply_deferred_approval(state, %{status: :foreground, presentation: %{ref: ref}}) do
    case Workers.managed_call(state, :pending_approval, [ref]) do
      {:decision, _, ^ref, decision, proof} ->
        {:reply, _, state} = accept(state, ref, decision, proof)
        state

      _ ->
        state
    end
  end

  def apply_deferred_approval(state, _pending), do: state

  def notify_pending(state, pending, event) do
    cond do
      is_nil(state.activity) or state.opts[:activity_mount] != nil ->
        Notifications.emit(state, {:pending, Turn.event_id(event), pending.id})

      pending.status == :foreground ->
        ActivityBinding.report(
          state,
          {:pending, pending.presentation.ref, ActivityControl.show_ref(pending)}
        )

      true ->
        :ok
    end
  end
end
