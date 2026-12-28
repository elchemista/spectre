defmodule Spectre.Server.FlowNavigationTest do
  use ExUnit.Case, async: true

  alias Spectre.Server

  defmodule Output do
    @behaviour Spectre.Flow.Navigation.Decoder

    @impl true
    def decode(text) do
      case text do
        "go " <> id -> {:navigate, {:enter, id}}
        "back " <> id -> {:navigate, {:resume, id}}
        "leave" -> {:navigate, :leave}
        "mixed" -> {:error, :mixed_output}
        "broken" -> raise "invalid"
        _ -> :reply
      end
    end
  end

  defmodule Stream do
    @behaviour Spectre.Inference.StreamAdapter
    alias Spectre.Inference.ProviderEvent

    def capabilities(_, _), do: MapSet.new([:stream, :pull_transport])

    def open(_, opts) do
      if opts[:invalid], do: {:ok, []}, else: open_valid()
    end

    defp open_valid do
      {:ok,
       [
         ProviderEvent.delta("go "),
         ProviderEvent.delta("booking"),
         ProviderEvent.completed("go booking")
       ], %{}}
    end

    def request_transport_item([event | rest]) do
      send(self(), {:event, event})
      {:ok, rest}
    end

    def handle_transport({:event, event}, state), do: {:ok, [event], state}
    def handle_transport(_, state), do: {:ignore, state}
    def cancel(_, _), do: :ok
  end

  defmodule App do
    use Spectre.Server

    def handle_flow(:unmatched, %{text: "invalid stream"}, ctx),
      do:
        generate(ctx, :chat,
          stream: true,
          stream_adapter: {Stream, [invalid: true]},
          navigation: Output,
          on_result: :chat
        )

    def handle_flow(:unmatched, %{text: "stream"}, ctx),
      do:
        generate(ctx, :chat,
          stream: true,
          stream_adapter: {Stream, []},
          navigation: Output,
          on_result: :chat
        )

    def handle_flow(:unmatched, %{text: "mixed commands"}, ctx),
      do: ctx |> navigate({:enter, :booking}) |> propose(:reserve, %{})

    def handle_flow(:unmatched, %{text: "double"}, ctx),
      do: navigate(ctx, {:enter, :booking}, on_result: :again)

    def handle_flow(:unmatched, %{text: "bad"}, ctx),
      do: navigate(ctx, {:enter, %{}}, on_result: :moved)

    def handle_flow(:unmatched, %{text: "8"}, ctx),
      do: ctx |> assign(:booking, %{passengers: 8}) |> chat()

    def handle_flow(:unmatched, _input, ctx), do: chat(ctx)

    def handle_flow({_, label}, _input, ctx),
      do: respond(ctx, "#{label} #{ctx.navigation.active}")

    defp chat(ctx), do: generate(ctx, ctx.navigation.prompt, navigation: Output, on_result: :chat)

    def handle_result(:chat, {:navigate, move}, ctx), do: navigate(ctx, move, on_result: :moved)

    def handle_result(:moved, {:navigated, topic}, ctx) do
      true = topic == ctx.navigation.active
      generate(ctx, ctx.navigation.prompt, navigation: Output, on_result: :answer)
    end

    def handle_result(:again, {:navigated, _}, ctx),
      do: navigate(ctx, {:enter, "policies"}, on_result: :moved)

    def handle_result(_, {:error, reason}, ctx), do: respond(ctx, inspect(reason))
    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
    def handle_call(:view, _from, ctx), do: {:reply, ctx.navigation, ctx}
    def handle_call(request, from, ctx), do: super(request, from, ctx)
  end

  defmodule Model do
    def complete(prompt, opts) do
      send(opts[:test_pid], {:actual_prompt, prompt})
      text = if prompt =~ "BASE", do: "go booking", else: "Which date?"
      {:ok, %{text: text, usage: %{total_tokens: 4, cost: 1}}}
    end
  end

  defmodule Yacht do
    use Spectre.Agent, server: App
    model(Model)
    router(strategies: [:regex], semantic_cache?: false)
    interrupt(:help, regex: ~r/^help$/)

    flow :experiences, navigation: [description: "Day trips", prompt: :trips] do
      on(:tour, regex: ~r/^details$/)
    end

    flow :pricing, navigation: [description: "Prices", prompt: :pricing] do
      on(:quote, regex: ~r/^quote$/)
    end

    flow :booking, navigation: [description: "Reservations", prompt: :book] do
      on(:reserve, regex: ~r/^(details|reserve|help)$/)
    end

    flow :policies, navigation: [description: "Pet rules", prompt: :pets, mode: :push] do
      on(:rules, regex: ~r/^rules$/)
    end

    flow :restricted, navigation: [description: "Italian offers", prompt: :offers] do
      on(:offer, check: {:language, "it"})
    end
  end

  defmodule Plain do
    use Spectre.Agent, server: App
    router(strategies: [:regex], semantic_cache?: false)
  end

  defmodule FakeModel do
    def generate(req, context, _opts) do
      send(context.options[:test_pid], {:generate, req, self()})

      receive do
        {:complete, text} ->
          {:generated,
           %{model_output: text, text: "public " <> text, proposals: [], planning: false}}
      end
    end
  end

  defp options do
    [agent: Yacht, services: [generate: FakeModel], test_pid: self(), consumer: self()]
  end

  defp start(opts) do
    {:ok, pid} = Server.Runtime.start_link(opts)
    pid
  end

  defp complete(prompt, output) do
    assert_receive {:generate, %{prompt: ^prompt, preview: :off, planning: false} = req, worker},
                   5_000

    send(worker, {:complete, output})
    req.assigns.navigation
  end

  defp response(pid, id, answer) do
    assert_receive {Server, ^pid, {:response, ^id, ^answer, _}}, 5_000
  end

  defp move(pid, input, before, output, after_prompt) do
    {:ok, id} = Server.input(pid, input)
    menu = complete(before, output)
    assert %{choices: []} = complete(after_prompt, "answer")
    response(pid, id, "public answer")
    menu
  end

  @tag :tmp_dir
  test "one conversation survives restarts during a detour and after resuming", %{tmp_dir: dir} do
    store = start_supervised!({Server.Store.Disk, path: Path.join(dir, "checkpoint")})
    opts = Keyword.put(options(), :checkpoint, {store, "trip"})
    pid = start(opts)
    {:ok, chat} = Server.input(pid, "hello")
    assert %{active: "chat", choices: choices} = complete(:chat, "hello")
    assert Enum.map(choices, & &1.id) == ~w(experiences pricing booking policies)
    assert Enum.all?(choices, &(Enum.sort(Map.keys(&1)) == [:description, :id]))
    response(pid, chat, "public hello")

    move(pid, "boat", :chat, "go experiences", :trips)
    move(pid, "8", :trips, "go pricing", :pricing)
    move(pid, "Saturday", :pricing, "go booking", :book)
    {:ok, id} = Server.input(pid, "Dogs?")
    complete(:book, "go policies")
    assert_receive {:generate, %{prompt: :pets}, _}, 5_000
    assert %{active: :policies, suspended: [:chat, :booking]} = GenServer.call(pid, :view)
    GenServer.stop(pid)

    pid = start(opts)
    complete(:pets, "allowed")
    response(pid, id, "public allowed")
    menu = move(pid, "back", :pets, "back booking", :book)
    assert menu.suspended == ["chat", "booking"]
    GenServer.stop(pid)

    pid = start(opts)
    assert %{active: :booking, suspended: [:chat], prompt: :book} = GenServer.call(pid, :view)
    state = :sys.get_state(pid)
    assert state.assigns.booking.passengers == 8
    assert state.current_flow == nil
    assert state.current_scope == nil
    assert state.operations == %{}
    assert length(state.history) == 6
    assert Enum.all?(state.history, &String.starts_with?(&1.assistant, "public "))
    refute_receive {:generate, _, _}
    refute_receive {Server, _, {:response, _, _, _}}
    GenServer.stop(pid)
  end

  test "ordinary routes track eligible topics, keep interrupts first and preserve route identity" do
    pid = start(options())
    {:ok, id} = Server.input(pid, "quote")
    response(pid, id, "quote pricing")
    move(pid, "book", :pricing, "go booking", :book)
    assert %{current_flow: :pricing, current_scope: :agent} = :sys.get_state(pid)
    {:ok, id} = Server.input(pid, "help")
    response(pid, id, "help booking")
    {:ok, id} = Server.input(pid, "details")
    response(pid, id, "reserve booking")
    {:ok, id} = Server.input(pid, "rules")
    response(pid, id, "rules policies")
    assert GenServer.call(pid, :view).suspended == [:chat, :booking]
    move(pid, "done", :pets, "leave", :book)
    move(pid, "done", :book, "leave", :chat)
    {:ok, id} = Server.input(pid, "details")
    response(pid, id, "tour experiences")
    GenServer.stop(pid)
  end

  test "rejects invalid moves, hidden targets, invalid decoder output and repeated navigation" do
    pid = start(options())

    for {out, expected} <- [
          {"go unknown", ":unavailable_flow"},
          {"go restricted", ":unavailable_flow"},
          {"back booking", ":flow_not_suspended"},
          {"leave", ":empty_flow_stack"},
          {"mixed", ":mixed_output"},
          {"broken", ":navigation_decoder_failed"}
        ] do
      {:ok, id} = Server.input(pid, "go booking")
      complete(:chat, out)
      response(pid, id, expected)
      assert %{active: :chat, suspended: []} = GenServer.call(pid, :view)
    end

    {:ok, id} = Server.input(pid, "bad")
    response(pid, id, ":invalid_navigation")
    {:ok, id} = Server.input(pid, "double")
    response(pid, id, ":navigation_limit")
    {:ok, id} = Server.input(pid, "another")
    complete(:book, "go policies")
    complete(:pets, "go booking")
    response(pid, id, ":navigation_limit")
    assert %{active: :policies, suspended: [:chat, :booking]} = GenServer.call(pid, :view)
    refute_receive {:generate, _, _}
    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "the standard model sees the menu and the same input, charging both generations", %{
    tmp_dir: dir
  } do
    for {name, prefix} <- [chat: "BASE", book: "BOOKING"] do
      File.write!(
        Path.join(dir, "#{name}.text.heex"),
        "#{prefix} <%= JSON.encode!(@navigation) %> <%= Spectre.Prompt.data(@input.text) %>"
      )
    end

    opts = [
      agent: Yacht,
      consumer: self(),
      prompt_root: dir,
      test_pid: self(),
      inference_budget: [max_tokens: 8]
    ]

    pid = start_supervised!({Server, opts})
    {:ok, id} = Server.input(pid, "Saturday")
    assert_receive {:actual_prompt, first}, 5_000
    assert first =~ "BASE"
    assert first =~ "Saturday"
    assert first =~ "Reservations"
    refute first =~ "Italian offers"
    assert_receive {:actual_prompt, second}, 5_000
    assert second =~ "BOOKING"
    assert second =~ "Saturday"
    refute second =~ "Reservations"
    response(pid, id, "Which date?")
    assert %{total_tokens: 8, cost: 2} = Server.status(pid).inference_usage
    refute_receive {:actual_prompt, _}
  end

  test "an attempted move combined with an effect is rejected before acquisition" do
    pid = start(options())
    {:ok, id} = Server.input(pid, "mixed commands")
    assert_receive {Server, ^pid, {:callback_error, ^id, :handle_flow, _}}, 5_000

    assert %{navigation: %{active: :chat, suspended: []}, outbox_size: 0, operations: ops} =
             Server.status(pid)

    assert ops == %{}
    GenServer.stop(pid)
  end

  defmodule BookingEffect do
    @behaviour Server.GAM.EffectAdapter
    @impl true
    def execute_effect(_, _, _), do: raise("unexpected booking")
  end

  defmodule BookingPackage do
    use Spectre.Stack.Installable, id: :reservations, version: "0.1.0", spectre: "~> 0.5.4"
    @impl true
    def effects(_) do
      %{
        reserve: %{
          contract: 1,
          adapter: BookingEffect,
          operation: :reserve,
          side_effect: :non_idempotent,
          material: :arguments,
          partition: [:subject, :flow],
          schema_hash: nil,
          config: %{}
        }
      }
    end
  end

  defmodule Stack do
    use Spectre.Stack
    install(BookingPackage)
  end

  defmodule BookingServer do
    use Spectre.Server

    def handle_flow({:booking, :reserve}, _, ctx),
      do: propose(ctx, :reserve, %{passengers: 8})

    def handle_pending(_, _, ctx), do: navigate(ctx, {:enter, "policies"})
    def handle_result(:navigate, {:error, reason}, ctx), do: respond(ctx, inspect(reason))
    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule BookingAgent do
    use Spectre.Agent, server: BookingServer, stack: Stack
    router(strategies: [:regex])

    flow :booking, navigation: [description: "Booking", prompt: :booking] do
      on(:reserve, regex: ~r/^reserve$/)
    end

    flow :policies, navigation: [description: "Policies", prompt: :policies, mode: :push] do
      on(:policies)
    end
  end

  test "a move cannot answer, displace or rewrite an active GAM presentation" do
    pid =
      start_supervised!(
        {Server,
         agent: BookingAgent,
         consumer: self(),
         identity: %{subject: "passenger"},
         gam: [storage: :ephemeral, operations: %{reserve: [confirm: true]}]}
      )

    {:ok, _} = Server.input(pid, "reserve")
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 5_000
    ref = material["presentation_ref"]
    assert :ok = Server.presented(pid, ref)
    assert_receive {Server, ^pid, {:pending, _, _}}, 5_000
    before = Server.status(pid)
    assert [%{kind: :consent, status: :foreground}] = before.pending
    assert before.navigation.active == :booking
    {:ok, id} = Server.input(pid, "what about pets?")
    response(pid, id, ":pending_in_foreground")
    after_request = Server.status(pid)
    assert after_request.pending == before.pending
    assert after_request.navigation == before.navigation
    assert after_request.operations == before.operations
    assert {:ok, _} = Server.decide(pid, nil, ref, :reject)
  end

  @tag :tmp_dir
  test "a split control is hidden throughout a stream and only processed on completion", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "chat.text.heex"), "BASE")
    File.write!(Path.join(dir, "book.text.heex"), "BOOKING")

    pid =
      start_supervised!(
        {Server, agent: Yacht, prompt_root: dir, test_pid: self(), consumer: self()}
      )

    {:ok, invalid} = Server.input(pid, "invalid stream")
    response(pid, invalid, ":invalid_stream_open")
    assert Server.status(pid).navigation.active == :chat
    {:ok, id} = Server.input(pid, "stream")
    response(pid, id, "Which date?")
    assert Server.status(pid).navigation.active == :booking
    refute_receive {Server, ^pid, {:preview, ^id, _, _}}
    refute_receive {Server, ^pid, {:response, ^id, _, _}}
  end

  @tag :tmp_dir
  test "no implicit navigation on a plain agent or outside a current turn", %{tmp_dir: dir} do
    plain = start(Keyword.put(options(), :agent, Plain))
    assert is_nil(GenServer.call(plain, :view))
    {:ok, id} = Server.input(plain, "double")
    response(plain, id, ":navigation_disabled")
    GenServer.stop(plain)

    store = start_supervised!({Server.Store.Disk, path: Path.join(dir, "stale")})
    pid = start(Keyword.put(options(), :checkpoint, {store, "trip"}))
    assert :ok = Server.deliver(pid, "late", :chat, {:navigate, {:enter, "booking"}})
    response(pid, nil, ":stale_navigation")
    assert %{active: :chat, suspended: []} = Server.status(pid).navigation
    GenServer.stop(pid)
  end
end
