defmodule Spectre.Server.EntryPolicyTest do
  use ExUnit.Case, async: true

  alias Spectre.Agent.EntryPolicy
  alias Spectre.Server

  defmodule Model do
    @behaviour Spectre.Flow.Navigation.Decoder

    def generate(_, _, _),
      do: {:generated, %{model_output: "payment", text: "", planning: false, proposals: []}}

    @impl true
    def decode("payment"), do: {:navigate, {:enter, "payments"}}
  end

  defmodule App do
    use Spectre.Server

    def handle_flow(:unmatched, %{text: "ask model"}, ctx),
      do: generate(ctx, :chat, navigation: Model, on_result: :chat)

    def handle_flow(:unmatched, %{text: "enter"}, ctx),
      do: navigate(ctx, {:enter, :payments}, on_result: :moved)

    def handle_flow(:unmatched, %{text: "leave"}, ctx), do: navigate(ctx, :leave)
    def handle_flow(:unmatched, %{text: "resume"}, ctx), do: navigate(ctx, {:resume, :booking})

    def handle_flow(key, input, ctx),
      do: respond(ctx, inspect({key, input.text, ctx.navigation && ctx.navigation.active}))

    def handle_info(:resume_first, ctx) do
      [pending] = Map.values(ctx.pending_by_id)
      {:noreply, resume_pending(ctx, pending.id)}
    end

    def handle_result(:chat, {:navigate, move}, ctx), do: navigate(ctx, move)

    def handle_result(:entry, {:governed_unknown, _}, ctx),
      do: respond(ctx, inspect(ctx.routing[:route_key]))

    def handle_result(tag, result, ctx),
      do: respond(ctx, inspect({tag, result, ctx.input && ctx.input.text, ctx.navigation.active}))
  end

  defmodule Agent do
    use Spectre.Agent, server: App
    router(strategies: [:regex], log_decisions: false)
    entry_policy(:confirm)

    interrupt(:help, regex: ~r/^help$/, entry_policy: :free)

    flow :information, entry_policy: :free do
      on(:prices, regex: ~r/^prices$/, protected: true)
      on(:services, regex: ~r/^services$/)
    end

    flow :booking,
      entry_policy: :governed,
      navigation: [description: "Booking", prompt: :booking] do
      on(:availability, regex: ~r/^book$/, protected: true)
      on(:reservation, regex: ~r/^reserve$/)
      on(:cancellation, regex: ~r/^cancel booking$/, entry_policy: :confirm)

      flow :details do
        on(:dates, regex: ~r/^dates$/)
        on(:info, entry_policy: :free, regex: ~r/^info$/)
      end
    end

    flow :payments, navigation: [description: "Payments", prompt: :payments, mode: :push] do
      on(:checkout, regex: ~r/^pay$/)
      on(:refund, regex: ~r/^refund$/)
    end
  end

  defmodule Child do
    use Spectre.Server

    def handle_flow({:payments, :checkout}, input, ctx),
      do: respond(ctx, "child " <> input.text)

    def handle_result(tag, result, ctx), do: respond(ctx, inspect({tag, result}))
  end

  defmodule Billing do
    use Spectre.Activity, server: Child

    flow :payments, entry_policy: :confirm do
      on(:checkout, regex: ~r/^child$/)
    end
  end

  defmodule MountedAgent do
    use Spectre.Agent, server: App
    router(strategies: [:regex], log_decisions: false)

    flow :payments do
      on(:checkout, regex: ~r/^parent$/)
    end

    activity(Billing, as: :billing)
  end

  defp start(agent \\ Agent, opts \\ []) do
    start_supervised!(
      {Server,
       Keyword.merge([agent: agent, consumer: self(), identity: %{subject: "alice"}], opts)}
    )
  end

  defp input(pid, text) do
    assert {:ok, id} = Server.input(pid, text)
    id
  end

  defp response(pid, id) do
    assert_receive {Server, ^pid, {:response, ^id, text, _}}, 3_000
    text
  end

  defp present(pid, id, name) do
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 3_000
    assert material["rendered_payload"] =~ name
    ref = material["presentation_ref"]
    assert :ok = Server.presented(pid, ref)
    assert_receive {Server, ^pid, {:pending, ^id, _}}, 3_000
    ref
  end

  defmodule MismatchedRouter do
    def route(agent, _, _) do
      {:ok, _, metadata} = Server.Router.route(agent, "pay")
      {:ok, {:information, :prices}, metadata}
    end
  end

  defmodule UnavailableBridge do
    def propose(_, _, _, _), do: exit(:transport_lost)
  end

  @tag :capture_log
  test "an uncertain admission cannot deliver callbacks to the unopened route" do
    pid =
      start_supervised!({Server.Runtime, agent: Agent, consumer: self(), gam: UnavailableBridge})

    assert response(pid, input(pid, "book")) == "nil"
    assert Server.status(pid).navigation.active == :chat
  end

  test "a different dispatch key cannot downgrade entry for the selected route" do
    pid = start(Agent, services: [router: MismatchedRouter])
    assert response(pid, input(pid, "something")) =~ "{:entry_denied, :undeclared_route}"
    assert Server.status(pid).navigation.active == :chat
    refute_received {Server.GAM.Managed, _, {:presentation, _}}
  end

  test "the scoped dispatch key inherits the nearest policy" do
    catalog = EntryPolicy.catalog(Agent)
    assert EntryPolicy.route(catalog, {:payments, :refund}) == :confirm
    assert EntryPolicy.route(catalog, {:booking, :reservation}) == :governed
    assert EntryPolicy.route(catalog, {:booking, :cancellation}) == :confirm
    assert EntryPolicy.route(catalog, {[:booking, :details], :dates}) == :governed
    assert EntryPolicy.route(catalog, {[:booking, :details], :info}) == :free
    assert EntryPolicy.route(catalog, {nil, :help}) == :free
  end

  test "GAM admits ordinary entry before dispatch and revocation prevents later governed entry" do
    pid = start()
    assert response(pid, input(pid, "prices")) =~ ":prices"
    assert response(pid, input(pid, "book")) =~ ":availability"
    assert Server.status(pid).navigation.active == :booking
    assert {:ok, _} = Spectre.GAM.revoke(pid)
    assert response(pid, input(pid, "dates")) =~ ":entry_denied"
    assert response(pid, input(pid, "info")) =~ ":info"
    refute_receive {Server.GAM.Managed, _, {:presentation, _}}
  end

  test "a matched route waits for exact approval and receives the original input once" do
    pid = start()
    id = input(pid, "pay")
    ref = present(pid, id, "checkout")
    assert Server.status(pid).navigation.active == :chat
    refute_received {Server, ^pid, {:response, _, _, _}}
    assert {:ok, decision} = Server.decide(pid, nil, ref, :confirm)
    assert response(pid, decision) == ~s({{:payments, :checkout}, "pay", :payments})
    assert Server.status(pid).navigation.active == :payments
    assert {:error, _} = Server.decide(pid, nil, ref, :confirm)
    refute_receive {Server, ^pid, {:response, _, _, _}}
  end

  test "route overrides can reject without changing topic or executing the handler" do
    pid = start()
    ref = present(pid, input(pid, "cancel booking"), "cancellation")
    assert {:ok, decision} = Server.decide(pid, nil, ref, :reject)
    assert response(pid, decision) =~ "{:entry_denied, :rejected}"
    assert Server.status(pid).navigation == %{active: :chat, suspended: []}
  end

  test "model proposals and explicit resume use the destination policy" do
    pid = start(Agent, services: [generate: Model])
    assert response(pid, input(pid, "book")) =~ ":availability"
    ref = present(pid, input(pid, "ask model"), "payments")
    assert Server.status(pid).navigation.active == :booking
    assert {:ok, id} = Server.decide(pid, nil, ref, :confirm)
    assert response(pid, id) =~ "{:navigated, :payments}"
    assert {:ok, _} = Spectre.GAM.revoke(pid)
    assert response(pid, input(pid, "resume")) =~ ":entry_denied"
    assert Server.status(pid).navigation == %{active: :payments, suspended: [:chat, :booking]}
  end

  test "a move only commits after approval and leaving goes through the destination policy" do
    pid = start()
    assert response(pid, input(pid, "book")) =~ ":availability"
    ref = present(pid, input(pid, "enter"), "payments")
    assert Server.status(pid).navigation.active == :booking
    assert {:ok, decision} = Server.decide(pid, nil, ref, :confirm)
    assert response(pid, decision) == ~s({:moved, {:navigated, :payments}, "enter", :payments})
    assert Server.status(pid).navigation == %{active: :payments, suspended: [:chat, :booking]}
    assert response(pid, input(pid, "leave")) =~ "{:navigated, :booking}"
    ref = present(pid, input(pid, "enter"), "payments")
    assert {:ok, decision} = Server.decide(pid, nil, ref, :reject)
    assert response(pid, decision) =~ "{:entry_denied, :rejected}"
    assert Server.status(pid).navigation == %{active: :booking, suspended: [:chat]}
  end

  test "a mounted route asks once before delegation and also protects direct child input" do
    pid = start(MountedAgent)
    assert response(pid, input(pid, "parent")) =~ ":checkout"
    ref = present(pid, input(pid, "child"), "billing")
    assert {:ok, _} = Server.decide(pid, nil, ref, :confirm)

    assert_receive {Server, ^pid,
                    {:activity, %{key: :billing}, {:output, {:response, _, "child child", _}}}},
                   3_000

    refute_receive {Server.GAM.Managed, _, {:presentation, _}}
    assert {:ok, _} = Server.input(pid, "child", activity: :billing)
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 3_000
    ref = material["presentation_ref"]
    assert :ok = Server.presented(pid, ref)

    assert_receive {Server, ^pid, {:activity, %{key: :billing}, {:output, {:pending, _, _}}}},
                   3_000

    assert {:ok, _} = Server.decide(pid, :billing, ref, :confirm)

    assert_receive {Server, ^pid,
                    {:activity, %{key: :billing}, {:output, {:response, _, "child child", _}}}},
                   3_000

    assert {:ok, view} = Server.gam_view(pid)
    assert Enum.count(view.acts, &(&1.class == "spectre.entry.confirm")) == 2
  end

  test "expired entry leaves the stack alone" do
    pid = start(Agent, gam: [consent_ttl_ms: 500])
    id = input(pid, "enter")
    ref = present(pid, id, "payments")
    assert response(pid, id) =~ "{:entry_denied, :expired}"
    assert Server.status(pid).navigation == %{active: :chat, suspended: []}
    assert {:error, _} = Server.decide(pid, nil, ref, :confirm)
  end

  @tag :tmp_dir
  test "a disk restart requires a fresh presentation and keeps the original routing context", %{
    tmp_dir: dir
  } do
    opts = [
      agent: Agent,
      consumer: self(),
      identity: %{subject: "alice"},
      gam: [storage: {:disk, dir}]
    ]

    {:ok, first} = Server.start_link(opts)
    ref = present(first, input(first, "pay"), "checkout")
    :ok = GenServer.stop(first, :normal, 35_000)
    {:ok, second} = Server.start_link(opts)
    on_exit(fn -> Spectre.Test.Processes.stop(second) end)
    assert [%{status: :suspended}] = Server.status(second).pending
    assert {:error, _} = Server.decide(second, nil, ref, :confirm)
    send(second, :resume_first)
    fresh = present(second, nil, "checkout")
    refute fresh == ref
    assert {:ok, decision} = Server.decide(second, nil, fresh, :confirm)
    assert response(second, decision) == ~s({{:payments, :checkout}, "pay", :payments})
  end

  test "invalid or repeated policies are rejected during compilation" do
    for declaration <- [
          "entry_policy :unknown",
          "entry_policy :confirm\n entry_policy :free",
          "flow :a, entry_policy: nil do on :show end",
          "flow :a do on :show, entry_policy: :automatic end",
          "flow :a, entry_policy: :confirm do on :one end\n flow :a, entry_policy: :free do on :two end"
        ] do
      assert_raise ArgumentError, ~r/entry_policy/, fn ->
        Code.compile_string("""
        defmodule Spectre.Server.EntryPolicyTest.Invalid do
          use Spectre.Agent, server: Example
          #{declaration}
        end
        """)
      end
    end
  end
end
