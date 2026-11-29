defmodule Spectre.Server.ActivityChatTest do
  use ExUnit.Case, async: true
  alias Spectre.{Activity, Integration, Server}

  defmodule Mission do
    use Spectre.Activity
    def handle_start(_args, ctx), do: ctx
    def handle_signal(:interrupt, ctx), do: fail(ctx, :connection_lost)
    def handle_signal(:finish, ctx), do: complete(ctx, "delivered")
    def handle_signal(request, ctx), do: super(request, ctx)
  end

  defmodule Interpreter do
    @behaviour Spectre.Activity.Chat

    @impl true
    def interpret(%{text: "new mission"}, _, _, _),
      do: {:start, {:missions, :mission}, %{topic: "delivery"}, [restartable: true]}

    def interpret(%{text: "status"}, history, entries, _),
      do: {:reply, "#{length(entries)} missions; #{length(history)} previous messages"}

    def interpret(%{text: "stop " <> ref}, _, _, _), do: {:cancel, ref, []}
    def interpret(%{text: "interrupt " <> ref}, _, _, _), do: {:signal, ref, :interrupt, []}
    def interpret(%{text: "retry " <> ref}, _, _, _), do: {:restart, ref}
    def interpret(%{text: "finish " <> ref}, _, _, _), do: {:signal, ref, :finish, []}
    def interpret(_, _, _, _), do: :cont
  end

  defmodule Package do
    use Spectre.Stack.Installable, id: :missions, version: "1.0.0"

    @impl true
    def integration(_) do
      Integration.new()
      |> Integration.service(Activity.Chat, Interpreter)
      |> Integration.activity(:mission, Mission)
    end
  end

  defmodule Stack do
    use Spectre.Stack
    install(Package)
  end

  defmodule Root do
    use Spectre.Server
    def handle_flow({:chat, :ping}, _, ctx), do: respond(ctx, "pong")
    def handle_flow(route, input, ctx), do: super(route, input, ctx)
  end

  defmodule Agent do
    use Spectre.Agent, stack: Stack, server: Root
    router(strategies: [:regex])

    flow :chat do
      on(:ping, regex: ~r/^ping$/)
    end
  end

  test "a Stack interpreter sees prior history and manages independent Activity attempts through chat" do
    root = start_supervised!({Server, agent: Agent, consumer: self()})
    assert {:ok, first} = Server.input(root, "status")

    assert_receive {Server, ^root, {:response, ^first, "0 missions; 0 previous messages", _}},
                   5000

    assert {:ok, _} = Server.input(root, "new mission")
    assert_receive {Server, ^root, {:activity, %{ref: ref}, :started}}, 5000
    assert {:ok, ping} = Server.input(root, "ping")
    assert_receive {Server, ^root, {:response, ^ping, "pong", _}}, 5000
    assert {:ok, status} = Server.input(root, "status")
    assert_receive {Server, ^root, {:response, ^status, reply, _}}, 5000
    assert reply =~ ~r/^1 missions; [1-9]\d* previous messages$/

    assert {:ok, _} = Server.input(root, "stop " <> ref)
    assert_receive {Server, ^root, {:activity, %{ref: ^ref}, :cancelled}}, 5000
    assert {:ok, rejected} = Server.input(root, "retry " <> ref)

    assert_receive {Server, ^root,
                    {:response, ^rejected, "The request could not be completed.", _}},
                   5000

    assert {:ok, _} = Server.input(root, "new mission")
    assert_receive {Server, ^root, {:activity, %{ref: second}, :started}}, 5000
    assert {:ok, _} = Server.input(root, "interrupt " <> second)

    assert_receive {Server, ^root, {:activity, %{ref: ^second}, {:failed, :connection_lost}}},
                   5000

    assert {:ok, _} = Server.input(root, "retry " <> second)
    assert_receive {Server, ^root, {:activity, %{ref: retry}, :started}}, 5000
    assert retry != second
    assert {:ok, _} = Server.input(root, "finish " <> retry)
    assert_receive {Server, ^root, {:activity, %{ref: ^retry}, {:completed, "delivered"}}}, 5000
    assert {:ok, %{status: :cancelled}} = Server.activity(root, ref)
    assert {:ok, %{status: :completed}} = Server.activity(root, retry)
  end
end
