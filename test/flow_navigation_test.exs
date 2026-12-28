defmodule Spectre.Flow.NavigationTest do
  use ExUnit.Case, async: true

  alias Spectre.Flow.{Constraint, Navigation}
  alias Spectre.Flow.Navigation.Decoder
  alias Spectre.Server.{Command, Context}

  @catalog (for name <- ~w(a b c d e f g h i)a do
              %{id: Atom.to_string(name), name: name, mode: :push}
            end)

  test "a bounded stack unwinds to the exact suspended entry" do
    full =
      Enum.reduce(Enum.take(@catalog, 8), Navigation.initial(@catalog), fn entry, state ->
        assert {:ok, next} = Navigation.transition(state, {:enter, entry.id}, @catalog)
        next
      end)

    assert :ok = Navigation.validate_snapshot(full, @catalog)
    assert {:ok, ^full} = Navigation.transition(full, {:enter, "h"}, @catalog)
    assert {:error, :flow_stack_full} = Navigation.transition(full, {:enter, "i"}, @catalog)

    assert {:error, :flow_already_suspended} =
             Navigation.transition(full, {:enter, "a"}, @catalog)

    assert {:error, :unavailable_flow} = Navigation.transition(full, :leave, [])

    assert {:ok, %{active: :b, suspended: [:chat, :a]}} =
             Navigation.transition(full, {:resume, "b"}, @catalog)

    assert {:ok, %{active: :chat, suspended: []}} =
             Navigation.transition(full, {:resume, "chat"}, [])

    assert {:ok, %{active: :g}} = Navigation.transition(full, :leave, @catalog)
  end

  test "rejects corrupt stacks, removed topics and untrusted targets" do
    base = Navigation.initial(@catalog)

    for invalid <- [
          false,
          %{},
          %{base | attempted: 42},
          %{base | active: :a},
          %{base | suspended: [:chat]},
          %{base | active: :unknown, suspended: [:chat]},
          %{base | active: :i, suspended: ~w(chat a b c d e f g h)a}
        ] do
      assert {:error, :invalid_navigation_checkpoint} =
               Navigation.validate_snapshot(invalid, @catalog)
    end

    for target <- ["", <<255>>, String.duplicate("x", 256), true, nil, %{}, [:nested]] do
      assert :invalid = Navigation.normalize({:enter, target})
    end

    assert :invalid = Navigation.normalize({:run, "book"})
    assert :invalid = Navigation.normalize({:resume, false})
  end

  test "a hidden topic cannot be offered or resumed from a different source" do
    constraint = Constraint.new(namespace: :web, values: [:public])

    entry = %{
      name: :a,
      id: "a",
      mode: :push,
      description: "Topic",
      prompt: :special,
      conditions: [{[], [constraint]}]
    }

    input = Spectre.Input.new("hi")
    assert Navigation.visible([entry], input) == []
    source = %Spectre.Input.Source{kind: :web, mount: :public}
    assert [^entry] = Navigation.visible([entry], %{input | source: source})

    assert %{active: :chat, prompt: :chat, choices: [], suspended: []} =
             Navigation.view(%{active: :a, suspended: [:chat]}, [])
  end

  test "flow options fail at compilation instead of propagating into child or extension rules" do
    for {declaration, error} <- [
          {"flow :chat, navigation: [description: \"A\", prompt: :foo] do on :show end",
           "reserved"},
          {"flow :a, navigation: [description: \"A\"] do on :show end", "prompt atom"},
          {"flow :a, navigation: [description: \"\", prompt: :foo] do on :show end", "nonempty"},
          {"flow :a, navigation: [mode: :other, description: \"A\", prompt: :foo] do on :show end",
           "invalid navigation mode"},
          {"flow :a, navigation: [other: true] do on :show end", "invalid navigation options"},
          {"flow :outer do flow :a, navigation: [] do on :show end end", "top-level"},
          {"flow :a, navigation: [], navigation: [] do on :show end", "duplicate"},
          {"flow :a, navigation: [] do on :show end\nflow :a, navigation: [] do on :other end",
           "duplicate"},
          {"flow :a, navigation: [description: \"A\", prompt: :a] do on :show end\nflow :a do on :other end",
           "duplicate"},
          {"flow :a, navigation: [description: \"A\", prompt: :foo], other: true do on :show end",
           "unknown flow options"}
        ] do
      exception =
        assert_raise ArgumentError, fn ->
          Code.compile_string("""
          defmodule Spectre.Flow.NavigationTest.Invalid do
            use Spectre.Agent, server: Example
            #{declaration}
          end
          """)
        end

      assert Exception.message(exception) =~ error
    end
  end

  defmodule InvalidDecoder do
    def decode("invalid"), do: {:navigate, {:enter, 1}}
    def decode(_), do: {:navigate, :leave, :action}
  end

  test "navigation generation rejects planning, public previews and mixed output" do
    for opts <- [[planning: true], [preview: :required], [preview: :auto], [planning: "yes"]] do
      ctx = Spectre.Server.generate(%Context{}, :chat, [navigation: InvalidDecoder] ++ opts)
      assert {:error, :invalid_navigation_options} = Command.validate(hd(ctx.commands))
    end

    result = %{text: "", model_output: "invalid", planning: false, proposals: []}

    assert {:error, :invalid_navigation} =
             Decoder.interpret({:generated, result}, InvalidDecoder, false)

    for invalid <- [
          %{result | proposals: [:action]},
          %{result | planning: true},
          %{result | model_output: "mixed"}
        ] do
      assert {:error, :invalid_navigation_output} =
               Decoder.interpret({:generated, invalid}, InvalidDecoder, false)
    end
  end
end
