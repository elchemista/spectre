defmodule Spectre.Server.Runtime.Reconciliation do
  @moduledoc false

  # Recovers started effects and fences commands whose tool contract changed.
  alias Spectre.Server.{Command, Tool}
  alias Spectre.Server.Runtime.{Notifications, Outbox, Results, Workers}

  def changed_tool(
        state,
        id,
        %{command: %{kind: :propose}, execution_started: started} = entry
      )
      when started != false do
    Notifications.emit(state, {:tool_contract_changed, id, :reconciliation_required})
    governed(state, id, entry)
  end

  def changed_tool(state, id, %{command: %{kind: :propose}} = entry)
      when not is_map_key(entry, :execution_started) do
    Notifications.emit(state, {:tool_contract_changed, id, :reconciliation_required})
    governed(state, id, entry)
  end

  def changed_tool(state, id, entry) do
    command = entry.command

    worker = %{
      kind: :tool_rejected,
      tag: Keyword.fetch!(command.opts, :on_result),
      event: entry.event,
      command_id: id
    }

    result =
      case command do
        %Command{kind: :tool_call, args: [%{retry: :never} = identity, _]} ->
          Tool.unknown(identity, id, :tool_contract_changed)

        _ ->
          {:error, :tool_contract_changed}
      end

    Results.receive_result(state, worker, result)
  end

  def governed(state, id, entry) do
    if recoverable_bridge?(state.gam) do
      start_governed_recovery(state, id, entry)
    else
      # Missing receipts cannot establish absence of an external effect.
      Notifications.emit(state, {:recovery_required, id, entry.command.kind})
      state
    end
  end

  defp recoverable_bridge?({module, _opts}), do: recoverable_bridge?(module)

  defp recoverable_bridge?(module) do
    is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
      function_exported?(module, :recover_command, 3)
  end

  defp start_governed_recovery(state, id, entry) do
    {tag, extra} = Outbox.recovery_continuation(state, entry)
    extra = Keyword.put(extra, :recovered, true)
    state = %{state | active_command: id}

    state =
      Workers.start(
        state,
        entry.command.kind,
        tag,
        entry.event,
        entry.command.opts,
        fn state ->
          Workers.bridge(state, :recover_command, [
            id,
            Workers.service_context(state, entry.event),
            entry.command.opts
          ])
        end,
        extra
      )

    %{state | active_command: nil}
  end
end
