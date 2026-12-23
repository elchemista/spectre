defmodule Spectre.Server.LegacyDeclarationsTest do
  use ExUnit.Case, async: true

  defmodule App do
    use Spectre.Server
  end

  defmodule ExplicitShutdown do
    use Spectre.Agent, shutdown: 600_000
  end

  test "late binding distinguishes a declared shutdown from the identical default" do
    assert_raise ArgumentError, ~r/unsupported AgentServer.*shutdown/, fn ->
      Spectre.Server.Runtime.Bootstrap.initial_state(agent: ExplicitShutdown, server: App)
    end
  end

  defmodule OldAgent do
    use Spectre.Agent

    policy :consent do
      accept(:yes, regex: ~r/^yes$/)
    end

    protect(:wipe, with: :consent)
    before_action(:wipe, run: :veto)
    def veto(_), do: {:suppress, "denied"}
  end

  test "server-bound agents reject declarations with no enforcement path, including block syntax" do
    for declaration <- [
          "policy :consent do\n accept :yes, regex: ~r/^yes$/\n end",
          "before_action :wipe, run: :veto",
          "after_action :wipe, on: :delivered, run: :audit",
          "protect :wipe, with: :consent",
          "actions SomeActions do\n protect :wipe, with: :consent\n end",
          "shutdown 600_000",
          "idle 100",
          "approval_pending_reply :notice"
        ] do
      assert_raise ArgumentError, ~r/unsupported AgentServer.*handle_action.*confirm: true/, fn ->
        Code.compile_string("""
        defmodule #{inspect(__MODULE__)}.Bad#{System.unique_integer([:positive])} do
          use Spectre.Agent, server: #{inspect(App)}
          def veto(_), do: {:suppress, "denied"}
          #{declaration}
        end
        """)
      end
    end
  end

  test "late binding cannot turn a metadata-only protection into a live Server" do
    assert_raise ArgumentError, ~r/unsupported AgentServer.*protect/, fn ->
      Spectre.Server.Runtime.Bootstrap.initial_state(agent: OldAgent, server: App)
    end

    assert {:ok, report} = Spectre.Doctor.run(agent: OldAgent)

    assert Enum.any?(
             report.checks,
             &(&1.code == :unsupported_server_declarations and &1.status == :warning)
           )

    refute Enum.any?(report.checks, &(&1.code == :planner_actions_protected))
  end
end
