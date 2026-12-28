defmodule Spectre.Server.FlowNavigationSelectionTest do
  use ExUnit.Case, async: true

  alias Spectre.Reply.Sanitizer
  alias Spectre.Server
  alias Spectre.Server.Store.Disk

  defmodule Output do
    @behaviour Spectre.Flow.Navigation.Decoder

    @impl true
    def decode("ENTER " <> id), do: {:navigate, {:enter, id}}
    def decode("LEAVE"), do: {:navigate, :leave}
    def decode(text), do: if(text =~ "ENTER", do: {:error, :mixed}, else: :reply)
  end

  # The input text is the model output.
  defmodule Echo do
    def generate(%{input: %{text: "menu"}, assigns: %{navigation: menu}}, _context, _opts) do
      json = JSON.encode!(menu)
      {:generated, %{text: json, model_output: json, proposals: [], planning: false}}
    end

    def generate(%{input: %{text: text}}, _context, _opts) do
      public = Sanitizer.sanitize(text)
      {:generated, %{text: public, model_output: text, proposals: [], planning: false}}
    end
  end

  defmodule App do
    use Spectre.Server

    def handle_flow(:unmatched, _input, ctx),
      do: generate(ctx, ctx.navigation.prompt, navigation: Output, on_result: :chat)

    def handle_flow({[:other, :booking], _}, _, ctx), do: respond(ctx, "nested booking")

    def handle_flow({flow, _label}, _input, ctx), do: respond(ctx, "route #{flow || :interrupt}")

    def handle_result(:chat, {:navigate, move}, ctx), do: navigate(ctx, move, on_result: :moved)

    def handle_result(:moved, {:navigated, name}, ctx) do
      if pid = :persistent_term.get({App, :block}, nil) do
        send(pid, {:moved, name, self()})
        Process.sleep(:infinity)
      end

      respond(ctx, "moved #{name}")
    end

    def handle_result(_, {:error, reason}, ctx), do: respond(ctx, "error #{reason}")
    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule RepeatedName do
    use Spectre.Agent, server: App
    router(strategies: [:regex], semantic_cache?: false)

    flow :other do
      flow :booking do
        on(:other_details, regex: ~r/^(other|details)$/)
      end
    end

    flow :booking, navigation: [description: "Reservations", prompt: :booking] do
      on(:reservation, regex: ~r/^(reserve|details)$/)
    end
  end

  defmodule Yacht do
    use Spectre.Agent, server: App
    router(strategies: [:regex], semantic_cache?: false)
    interrupt(:help, regex: ~r/^help$/)

    flow :booking, navigation: [description: "Reservations", prompt: :booking] do
      on(:reserve, regex: ~r/^(reserve|details)$/)
    end

    flow :pricing, navigation: [description: "Prices", prompt: :pricing, mode: :push] do
      on(:quote, check: {:language, "it"})
    end

    flow :policies, navigation: [description: "Rules", prompt: :policies, mode: :push] do
      on(:rules, regex: ~r/^rules$/)
    end

    flow :account do
      on(:account, regex: ~r/^(account|details)$/)
    end
  end

  defp start(opts \\ []) do
    base = [agent: Yacht, services: [generate: Echo], consumer: self()]
    {:ok, pid} = Server.Runtime.start_link(opts ++ base)
    pid
  end

  defp say(pid, input) do
    {:ok, id} = Server.input(pid, input)
    assert_receive {Server, ^pid, {:response, ^id, answer, _}}, 2_000

    answer
  end

  defp italian(text), do: %{Spectre.Input.new(text) | meta: %{language: "it"}}
  defp topic(pid), do: Server.status(pid).navigation

  test "reset starts an empty, navigable chat with the original catalog" do
    pid = start(gam: [storage: :ephemeral], identity: %{subject: "passenger"})
    assert say(pid, "ENTER booking") == "moved booking"
    assert say(pid, "account") == "route account"
    assert :ok = Server.reset(pid)
    assert topic(pid) == %{active: :chat, suspended: []}
    assert %{"active" => "chat", "choices" => [_, _]} = JSON.decode!(say(pid, "menu"))
    assert say(pid, "details") == "route booking"
    assert say(pid, "ENTER policies") == "moved policies"
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "a repeated name in a different branch cannot take the topic's priority", %{tmp_dir: dir} do
    store = start_supervised!({Disk, path: Path.join(dir, "names")})
    opts = [agent: RepeatedName, checkpoint: {store, "trip"}]
    pid = start(opts)
    assert say(pid, "ENTER booking") == "moved booking"
    assert say(pid, "details") == "route booking"
    assert say(pid, "other") == "nested booking"
    GenServer.stop(pid)

    pid = start(opts)
    assert say(pid, "details") == "nested booking"
    assert say(pid, "reserve") == "route booking"
    assert say(pid, "details") == "route booking"
    GenServer.stop(pid)
  end

  test "the menu keeps visible return destinations when the active topic is hidden" do
    pid = start()
    say(pid, "ENTER booking")
    say(pid, italian("ENTER pricing"))
    menu = JSON.decode!(say(pid, "menu"))
    assert menu["active"] == "chat"
    assert menu["suspended"] == ["booking"]
    refute inspect(menu) =~ "pricing"
    assert topic(pid).active == :pricing
    assert say(pid, "LEAVE") == "moved booking"
    GenServer.stop(pid)
  end

  test "a full stack hides new pushes but still follows an explicit route" do
    agent = Module.concat(__MODULE__, "FullStack")
    compile(agent, ~w(a b c d e f g h i)a)
    pid = start(agent: agent)
    for id <- ~w(a b c d e f g h), do: assert(say(pid, "ENTER " <> id) == "moved " <> id)
    menu = JSON.decode!(say(pid, "menu"))
    assert Enum.map(menu["choices"], & &1["id"]) == ~w(a b c d e f g h)
    assert say(pid, "ENTER i") == "error flow_stack_full"
    assert say(pid, "select i") == "route i"
    assert topic(pid) == %{active: :i, suspended: ~w(chat b c d e f g h)a}
    assert say(pid, "LEAVE") == "moved h"
    GenServer.stop(pid)
  end

  test "entering a suspended topic resumes it, as an ordinary route does" do
    for back <- ["ENTER booking", "<think>back to it</think>\nENTER booking", "reserve"] do
      pid = start()
      assert say(pid, "ENTER booking") == "moved booking"
      assert say(pid, "ENTER policies") == "moved policies"
      assert say(pid, back) in ["moved booking", "route booking"]
      assert topic(pid) == %{active: :booking, suspended: [:chat]}
      GenServer.stop(pid)
    end
  end

  test "a control found only in reasoning leaves the conversation in place" do
    pid = start()
    assert say(pid, "<think>ENTER booking</think>\nHello!") == "Hello!"
    assert say(pid, "<think>ENTER booking") == "error incomplete_reasoning"
    assert topic(pid) == %{active: :chat, suspended: []}
    GenServer.stop(pid)
  end

  test "only visible prose or one contiguous command can complete a turn" do
    pid = start()

    for text <- [
          "ENTER booking</think>Ciao",
          "<think>a<think>b</think>ENTER booking</think>Ciao",
          "<think>ENTER booking</think >Ciao"
        ] do
      assert say(pid, text) == "Ciao"
    end

    for text <- [
          "ENT<think>x</think>ER booking",
          "ENTER <think>x</think>booking",
          "ENTER book<think>x</think>ing"
        ] do
      assert say(pid, text) == "error fragmented_control"
    end

    assert say(pid, "<intent>ciao</intent>") == "error missing_answer"
    assert topic(pid) == %{active: :chat, suspended: []}
    GenServer.stop(pid)
  end

  test "leaving skips a topic hidden from the current input and drops it" do
    pid = start()
    say(pid, "ENTER booking")
    assert say(pid, italian("ENTER pricing")) == "moved pricing"
    say(pid, "ENTER policies")
    assert topic(pid).suspended == [:chat, :booking, :pricing]
    assert say(pid, "LEAVE") == "moved booking"
    assert topic(pid) == %{active: :booking, suspended: [:chat]}
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "the last explicit selection owns the routing preference", %{tmp_dir: dir} do
    store = start_supervised!({Disk, path: Path.join(dir, "checkpoint")})
    opts = [checkpoint: {store, "trip"}]
    pid = start(opts)

    assert say(pid, "reserve") == "route booking"
    assert say(pid, "account") == "route account"
    assert topic(pid) == %{active: :booking, suspended: [:chat]}
    assert say(pid, "details") == "route account"
    assert say(pid, "help") == "route interrupt"
    assert say(pid, "ENTER unknown") == "error unavailable_flow"
    assert say(pid, "details") == "route account"
    GenServer.stop(pid)

    pid = start(opts)
    assert say(pid, "details") == "route account"
    # Selecting the topic that is already active is explicit too.
    assert say(pid, "ENTER booking") == "moved booking"
    assert say(pid, "details") == "route booking"
    say(pid, "account")
    assert say(pid, "reserve") == "route booking"
    assert say(pid, "details") == "route booking"
    say(pid, "account")
    assert say(pid, "LEAVE") == "moved chat"
    assert say(pid, "details") == "route booking"
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "a crash between the committed move and its callback replays the result once", %{
    tmp_dir: dir
  } do
    Process.flag(:trap_exit, true)
    store = start_supervised!({Disk, path: Path.join(dir, "checkpoint")})
    opts = [checkpoint: {store, "trip"}]
    pid = start(opts)
    say(pid, "ENTER booking")
    GenServer.stop(pid)

    :persistent_term.put({App, :block}, self())
    on_exit(fn -> :persistent_term.erase({App, :block}) end)
    pid = start(opts)
    {:ok, id} = Server.input(pid, "ENTER policies")
    assert_receive {:moved, :policies, ^pid}, 5_000
    Process.exit(pid, :kill)
    assert_receive {:EXIT, ^pid, :killed}, 5_000
    :persistent_term.erase({App, :block})

    pid = start(opts)
    assert_receive {Server, ^pid, {:response, ^id, "moved policies", _}}, 5_000
    assert topic(pid) == %{active: :policies, suspended: [:chat, :booking]}
    refute_receive {Server, ^pid, {:response, _, _, _}}
    GenServer.stop(pid)
  end

  def keep(saved, _), do: {:ok, saved}
  def drop(saved, _), do: {:ok, Map.delete(saved, :navigation)}

  @tag :tmp_dir
  test "removing an active or suspended topic needs a migrator that drops it", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    agent = Module.concat(__MODULE__, "Migrated#{System.unique_integer([:positive])}")

    for {moves, index} <- Enum.with_index([["ENTER policies"], ["ENTER policies", "ENTER extra"]]) do
      compile(agent, [:booking, :policies, :extra])
      store = start_supervised!({Disk, path: Path.join(dir, "#{index}")}, id: index)
      opts = [agent: agent, checkpoint: {store, "trip"}]
      pid = start(opts)
      Enum.each(moves, &say(pid, &1))
      say(pid, "account")
      GenServer.stop(pid)
      compile(agent, [:booking, :extra])

      assert {:error, {%ArgumentError{message: message}, _}} =
               Server.Runtime.start_link(
                 [consumer: self(), checkpoint_migrator: {__MODULE__, :keep}] ++ opts
               )

      assert message =~ "invalid_navigation_checkpoint"
      pid = start([checkpoint_migrator: {__MODULE__, :drop}] ++ opts)
      assert topic(pid) == %{active: :chat, suspended: []}
      # Without a saved topic, the last route still guides the next input.
      assert say(pid, "details") == "route account"
      GenServer.stop(pid)
    end
  end

  defp compile(agent, topics) do
    :code.purge(agent)
    :code.delete(agent)

    flows =
      for name <- topics do
        """
        flow :#{name}, navigation: [description: "Topic", prompt: :#{name}, mode: :push] do
          on :#{name}_route, regex: ~r/^(details|select #{name})$/
        end
        """
      end

    Code.compile_string("""
    defmodule #{inspect(agent)} do
      use Spectre.Agent, server: #{inspect(App)}
      router strategies: [:regex], semantic_cache?: false
      #{flows}
      flow :account do
        on :account, regex: ~r/^(account|details)$/
      end
    end
    """)
  end
end
