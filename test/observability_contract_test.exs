defmodule SpectreObservabilityContractTest.Agent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/does-not-exist"

  fail(:agent_failure_reply)
end

defmodule SpectreObservabilityContractTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Spectre.Canonical.Value
  @agent SpectreObservabilityContractTest.Agent

  test "custom and standard telemetry handlers fail independently" do
    setup_standard_telemetry_stub()

    assert :ok =
             Spectre.Telemetry.emit(
               [:handler_isolation],
               %{count: 1},
               %{contract_pid: self()},
               telemetry_handler: fn _event, _measurements, _metadata ->
                 raise "custom handler failed"
               end
             )

    assert_receive {:standard_telemetry, [:spectre, :handler_isolation], %{count: 1}}

    test_pid = self()

    assert :ok =
             Spectre.Telemetry.emit(
               [:standard_isolation],
               %{count: 1},
               %{contract_pid: self(), raise_standard?: true},
               telemetry_handler: fn event, measurements, _metadata ->
                 send(test_pid, {:custom_telemetry, event, measurements})
               end
             )

    assert_receive {:custom_telemetry, [:spectre, :standard_isolation], %{count: 1}}
  end

  test "Monitor logs contain only digested identifiers and reason classes" do
    raw_conversation_id = "private-conversation-id"
    raw_message_id = "private-message-id"
    raw_user_id = "private-user-id"
    raw_chat_id = "private-chat-id"
    raw_channel = "private-channel"
    raw_reason = "private-adapter-response"
    raw_outbound_id = "private-outbound-id"

    context = %{
      conversation_id: raw_conversation_id,
      message_id: raw_message_id,
      user_id: raw_user_id,
      external_chat_id: raw_chat_id,
      channel: raw_channel
    }

    log =
      capture_log(fn ->
        assert {:ok, result} =
                 Spectre.Monitor.dispatch(@agent, context,
                   run: fn -> {:error, {:adapter_failed, raw_reason}} end,
                   fallback_exists?: fn _context -> :not_found end,
                   create_fallback: fn _context, _text, _reason ->
                     {:ok,
                      %{
                        status: "private-status",
                        delivery: {:sent, raw_reason},
                        outbound_id: raw_outbound_id,
                        conversation_id: raw_conversation_id,
                        message_id: raw_message_id
                      }}
                   end
                 )

        assert result.outbound_id == raw_outbound_id
      end)

    assert log =~ "reason=adapter_failed"
    assert log =~ Value.digest!(raw_conversation_id)
    assert log =~ "result=%{"
    assert log =~ "delivery: :sent"
    assert log =~ "status: :present"

    for private <- [
          raw_conversation_id,
          raw_message_id,
          raw_user_id,
          raw_chat_id,
          raw_channel,
          raw_reason,
          raw_outbound_id
        ] do
      refute log =~ private
    end
  end

  defp setup_standard_telemetry_stub do
    refute Code.ensure_loaded?(:telemetry)

    {:module, :telemetry, _binary, _term} =
      Module.create(
        :telemetry,
        quote do
          def execute(event, measurements, metadata) do
            if Map.get(metadata, :raise_standard?) do
              raise "standard telemetry handler failed"
            end

            send(Map.fetch!(metadata, :contract_pid), {:standard_telemetry, event, measurements})
            :ok
          end
        end,
        Macro.Env.location(__ENV__)
      )

    on_exit(fn ->
      :code.purge(:telemetry)
      :code.delete(:telemetry)
    end)
  end
end
