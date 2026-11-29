defmodule SpectreTurnHandlerTest.First do
  @moduledoc false

  @behaviour Spectre.Turn.Handler

  alias Spectre.Turn.Handler.Reply
  alias Spectre.Turn.Handler.Request

  @impl Spectre.Turn.Handler
  def handle_turn(%Request{} = request, opts) do
    if test_pid = Keyword.get(opts, :test_pid) do
      send(test_pid, {:first_handler, request, opts})
    end

    case Keyword.get(opts, :handler_mode, :cont) do
      :cont ->
        :cont

      :reply ->
        {:reply,
         Reply.new("integration reply",
           events: [%{type: :integration_waiting}],
           metadata: %{integration: :first}
         )}

      :error ->
        {:error, :integration_unavailable}

      :raise ->
        raise "private handler failure"

      :malformed ->
        {:reply, "not a typed reply"}

      :invalid_reply ->
        {:reply, %Reply{reply_text: "invalid", events: :invalid}}

      :timeout ->
        Process.sleep(250)
        :cont
    end
  end
end

defmodule SpectreTurnHandlerTest.Second do
  @moduledoc false

  @behaviour Spectre.Turn.Handler

  alias Spectre.Turn.Handler.Reply
  alias Spectre.Turn.Handler.Request

  @impl Spectre.Turn.Handler
  def handle_turn(%Request{} = request, opts) do
    if test_pid = Keyword.get(opts, :test_pid) do
      send(test_pid, {:second_handler, request.input.text})
    end

    case Keyword.get(opts, :second_mode, :cont) do
      :cont ->
        :cont

      :reply ->
        {:reply, Reply.new("second integration reply", metadata: %{integration: :second})}
    end
  end
end

defmodule SpectreTurnHandlerTest.Agent do
  @moduledoc false

  use Spectre.Agent

  turn_handler(SpectreTurnHandlerTest.First, namespace: :profile)
  turn_handler(SpectreTurnHandlerTest.Second)

  policy :terms do
    request(:accept_terms)
    accept(:accepted, regex: ~r/^yes$/i)
    reject(:rejected, regex: ~r/^no$/i)
    otherwise(ask: :try_again)
  end

  flow :normal do
    on :NORMAL, regex: ~r/.*/ do
      run(:routed)
    end
  end

  def routed(input, context) do
    if test_pid = Keyword.get(context.opts, :test_pid) do
      send(test_pid, {:routed, input.text})
    end

    "normal:#{input.text}"
  end
end

defmodule SpectreTurnHandlerTest.PlainAgent do
  @moduledoc false

  use Spectre.Agent

  flow :normal do
    on :NORMAL, regex: ~r/.*/ do
      run(:routed)
    end
  end

  def routed(_input), do: "plain"
end

defmodule SpectreTurnHandlerTest do
  use ExUnit.Case, async: true

  alias Spectre.Turn.Handler.Reply
  alias Spectre.Turn.Handler.Request
  alias SpectreTurnHandlerTest.First
  alias SpectreTurnHandlerTest.Second

  @agent SpectreTurnHandlerTest.Agent

  test "typed reply construction rejects every malformed public field" do
    assert_raise ArgumentError, ~r/expects binary text/, fn -> Reply.new(:not_text) end
    assert_raise ArgumentError, ~r/expects binary text/, fn -> Reply.new("text", %{}) end

    assert_raise ArgumentError, ~r/invalid turn handler reply/, fn ->
      Reply.new("text", metadata: [])
    end

    assert {:error, {:invalid_turn_handler_reply_text, :other}} =
             Reply.validate(%Reply{reply_text: 10})

    assert {:error, {:invalid_turn_handler_metadata, :tuple}} =
             Reply.validate(%Reply{reply_text: "text", metadata: {:bad, :metadata}})
  end

  test "the DSL appends, replaces, disables, and validates handler configuration" do
    assert [{First, [namespace: :profile]}, {Second, []}] =
             Keyword.fetch!(@agent.__spectre_config__(), :turn_handlers)

    disabled = Module.concat(__MODULE__, "Disabled#{System.unique_integer([:positive])}")

    Code.compile_string("""
    defmodule #{inspect(disabled)} do
      use Spectre.Agent
      turn_handler SpectreTurnHandlerTest.First
      turn_handlers false
    end
    """)

    assert Keyword.fetch!(disabled.__spectre_config__(), :turn_handlers) == false
    assert Reply.validate(Reply.new("next")) == :ok

    invalid = Module.concat(__MODULE__, "Invalid#{System.unique_integer([:positive])}")

    assert_raise ArgumentError, ~r/invalid_turn_handlers/, fn ->
      Code.compile_string("""
      defmodule #{inspect(invalid)} do
        use Spectre.Agent
        turn_handlers :not_a_pipeline
      end
      """)
    end

    activity_mount = Module.concat(__MODULE__, "Activity#{System.unique_integer([:positive])}")

    assert_raise ArgumentError, ~r/activity_mount_cannot_configure_agent_infrastructure/, fn ->
      Code.compile_string("""
      defmodule #{inspect(activity_mount)} do
        use Spectre.Activity, routes: true
        turn_handler SpectreTurnHandlerTest.First
      end
      """)
    end
  end
end
