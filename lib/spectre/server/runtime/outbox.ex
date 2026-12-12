defmodule Spectre.Server.Runtime.Outbox do
  @moduledoc false
  alias Spectre.Server.Operations

  def recovery_continuation(state, %{command: command}) do
    pending_id =
      case {command.kind, command.args} do
        {kind, [pending_id]}
        when kind in [
               :await_reply,
               :confirm_pending,
               :reject_pending,
               :explain_pending,
               :resume_pending
             ] ->
          pending_id

        _ ->
          nil
      end

    tag =
      case Map.get(state.pending, pending_id) do
        %{on_result: on_result} -> on_result
        _ -> Keyword.get(command.opts, :on_result, command.kind)
      end

    {tag, if(pending_id, do: [pending_id: pending_id], else: [])}
  end

  def delivery_worker(state, {:command, id}) do
    case Operations.continuation(state, id) do
      {:ok, worker} -> {:ok, worker}
      {:error, _} -> outbox_continuation(state, id)
    end
  end

  def delivery_worker(state, {:pending, id}) do
    case Map.fetch(state.pending, id) do
      {:ok, pending} ->
        pending_delivery_worker(state, pending)

      :error ->
        {:error, :unknown_pending_continuation}
    end
  end

  def delivery_worker(_state, tag), do: {:ok, %{kind: :delivery, tag: tag, event: nil}}

  defp pending_delivery_worker(state, pending) do
    workers =
      for {_ref, worker} <- state.workers,
          Map.get(worker, :pending_id) == pending.id,
          do: worker

    commands =
      for {id, %{command: command}} <- state.outbox,
          governed?(command.kind) and command.args == [pending.id],
          do: id

    select_pending_continuation(state, pending, workers, commands)
  end

  defp select_pending_continuation(_state, _pending, [worker], []), do: {:ok, worker}

  defp select_pending_continuation(_state, _pending, [%{command_id: id} = worker], [id]),
    do: {:ok, worker}

  defp select_pending_continuation(state, pending, [], commands) do
    case commands do
      [id] ->
        outbox_continuation(state, id)

      [] ->
        {:ok,
         %{kind: :delivery, tag: pending.on_result, event: pending.origin, pending_id: pending.id}}

      _ ->
        {:error, :ambiguous_pending_continuation}
    end
  end

  defp select_pending_continuation(_state, _pending, _workers, _commands),
    do: {:error, :ambiguous_pending_continuation}

  defp outbox_continuation(state, id) do
    case Map.fetch(state.outbox, id) do
      {:ok, entry} ->
        {tag, extra} = recovery_continuation(state, entry)
        worker = %{kind: entry.command.kind, tag: tag, event: entry.event, command_id: id}
        {:ok, Map.merge(worker, Map.new(extra))}

      :error ->
        {:error, :unknown_command_continuation}
    end
  end

  def governed?(kind),
    do: kind in [:propose, :confirm_pending, :explain_pending, :resume_pending]
end
