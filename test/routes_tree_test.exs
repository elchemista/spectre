defmodule Spectre.RoutesTreeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Spectre.Routes

  defmodule App do
    use Spectre.Server
    def init(_, _), do: raise("route inspection must not start a Server")
  end

  defmodule YachtAgent do
    use Spectre.Agent, server: App
    entry_policy(:free)

    flow :information do
      on(:prices, protected: true)
      on(:services)
    end

    flow :booking, entry_policy: :governed do
      on(:availability)
      on(:reservation)
      on(:cancellation, entry_policy: :confirm)
    end

    flow :payments, entry_policy: :confirm do
      on(:checkout)
      on(:refund)
    end
  end

  defmodule Activity do
    use Spectre.Activity, routes: true

    flow :billing do
      on(:refund, entry_policy: :governed)
    end
  end

  defmodule NestedAgent do
    use Spectre.Agent, server: App
    entry_policy(:confirm)
    interrupt(:help, regex: ~r/^help$/, entry_policy: :free)

    flow :support, entry_policy: :free do
      on(:overview)

      flow :billing do
        on(:refund)
      end

      on(:other)
    end

    activity(Activity, as: :billing)
  end

  defmodule EmptyAgent do
    use Spectre.Agent, server: App
  end

  defp tree(agent), do: capture_io(fn -> assert :ok = Routes.run([inspect(agent), "--tree"]) end)

  test "the terminal demo prints the documented tree and honors a refusal" do
    output =
      capture_io("no\n", fn ->
        Mix.Task.reenable("spectre.routes")
        modules = Code.compile_file("../docs/examples/entry_policies.exs", __DIR__)

        on_exit(fn ->
          for {module, _} <- modules do
            :code.delete(module)
            :code.purge(module)
          end
        end)
      end)

    [tree, conversation] = String.split(output, "\n\n> prices", parts: 2)
    assert File.read!(Path.expand("../docs/ROUTING.md", __DIR__)) =~ "```text\n#{tree}\n```"
    assert conversation =~ "Two seats are available."
    assert conversation =~ ~s(Open route "payments" / "refund"?)
    assert conversation =~ "Staying in booking."
    refute conversation =~ "Refund form opened."
  end

  test "prints the declaration order, aligns policies and keeps protected effects separate" do
    assert tree(YachtAgent) == """
           #{inspect(YachtAgent)}
            ├── information       free
            │   ├── prices        free
            │   └── services      free
            ├── booking           governed
            │   ├── availability  governed
            │   ├── reservation   governed
            │   └── cancellation  confirm
            └── payments          confirm
                ├── checkout      confirm
                └── refund        confirm
           """

    routes =
      capture_io(fn -> Routes.run(["--json", inspect(YachtAgent)]) end)
      |> Spectre.JSON.decode!()

    assert Enum.map(routes, & &1["entry_policy"]) ==
             ~w(free free governed governed confirm confirm confirm)

    assert hd(routes)["protected"]
  end

  test "global interrupts, nested branches and mounted duplicates retain their own scope" do
    output = tree(NestedAgent)
    assert output =~ ~r/├── \(global\) +confirm/
    assert output =~ ~r/│   └── help +free/
    assert output =~ ~r/│   ├── billing +free\n │   │   └── refund +free\n │   └── other +free/

    assert output =~
             ~r/└── Activity :billing +confirm\n     └── billing +confirm\n         └── refund +governed/
  end

  test "empty Agents and incompatible formats" do
    assert tree(EmptyAgent) == "#{inspect(EmptyAgent)}\n  (no routes)\n"

    assert_raise Mix.Error, ~r/--tree/, fn ->
      Routes.run([inspect(YachtAgent), "--tree", "--json"])
    end
  end
end
