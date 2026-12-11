defmodule Spectre.Server.ManagedLimitsTest do
  use ExUnit.Case, async: false
  alias Spectre.{GAM, Server}
  alias Spectre.Server.GAM.Managed.Limits

  defmodule Effect do
    @behaviour Spectre.Server.GAM.EffectAdapter
    @impl true
    def execute_effect(:charge, args, _) do
      send(Spectre.Server.ManagedLimitsTest, {:execution, args})
      if args[:lost], do: {:error, :ambiguous, :timeout}, else: {:ok, :done}
    end

    @impl true
    def observe_effect(:charge, args, _) do
      send(Spectre.Server.ManagedLimitsTest, {:lookup, args})
      {:ok, :succeeded, %{reference: "receipt-42"}}
    end
  end

  defmodule Package do
    use Spectre.Stack.Installable, id: :limits, version: "0.1.0", spectre: "~> 0.5.0"
    @impl true
    def effects(_) do
      %{
        charge: %{
          contract: 1,
          adapter: Effect,
          operation: :charge,
          side_effect: :reconcilable,
          material: :arguments,
          partition: [:subject],
          schema_hash: nil,
          config: %{}
        }
      }
    end
  end

  defmodule Refund do
    use Spectre.Activity
    def handle_start(args, ctx), do: propose(ctx, :charge, args)

    def handle_result(:propose, {:governed, %{outcome: %{status: :succeeded}}}, ctx),
      do: complete(ctx, :charged)

    def handle_result(:propose, _, ctx), do: complete(ctx, :denied)
    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule Stack do
    use Spectre.Stack
    install(Package)
    activity(:refund, Refund)
  end

  defmodule App do
    use Spectre.Server

    def handle_call({:refund, amount}, _from, ctx),
      do: {:reply, :queued, start_activity(ctx, :refund, %{currency: "EUR", cents: amount})}

    def handle_call(request, from, ctx), do: super(request, from, ctx)

    def handle_result(:submission, result, ctx) do
      send(Spectre.Server.ManagedLimitsTest, {:done, result})
      no_response(ctx)
    end

    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule Agent do
    use Spectre.Agent, stack: Stack, server: App
  end

  @charge [
    meter: :refunds,
    amount: {:field, "cents"},
    max_amount: 80,
    activity_max_amount: 40,
    risk: "refund",
    reversible: true,
    require_fields: %{currency: "EUR"}
  ]
  setup do
    Process.register(self(), __MODULE__)
    :ok
  end

  defp options(extra) do
    gam = Keyword.merge([meters: %{refunds: 100}, operations: %{charge: @charge}], extra)

    [
      agent: Agent,
      consumer: self(),
      identity: %{subject: "customer-#{inspect(self())}"},
      gam: gam
    ]
  end

  defp charge(server, amount, lost \\ false) do
    assert {:ok, _} = GAM.submit(server, :charge, %{cents: amount, currency: "EUR", lost: lost})
    assert_receive {:done, result}, 5000
    result
  end

  @tag :tmp_dir
  test "an uncertain charge holds its budget across restart and reconciliation is idempotent",
       c do
    opts = options(storage: {:disk, c.tmp_dir})
    {:ok, server} = Server.start_link(opts)

    assert {:governed, %{outcome: %{status: :ambiguous}, attempt: attempt, act: act}} =
             charge(server, 60, true)

    assert act.consequence["meter_requests"] == %{"refunds" => 60}
    assert_receive {:execution, %{cents: 60}}
    GenServer.stop(server)
    {:ok, server} = Server.start_link(opts)
    assert {:governed, %{act: nil}} = charge(server, 60)
    refute_receive {:execution, _}
    ref = attempt.ref

    assert {:error, :untrusted_governance_transport} =
             Task.async(fn -> GAM.reconcile(server, ref) end) |> Task.await()

    assert {:ok, %{status: :succeeded, attempt_ref: ^ref} = receipt} = GAM.reconcile(server, ref)
    assert_receive {:lookup, %{cents: 60}}
    assert {:ok, ^receipt} = GAM.reconcile(server, ref)
    refute_receive {:lookup, _}
    assert {:ok, %{duties: [%{status: :open}]}} = Server.gam_view(server)
    assert {:governed, %{outcome: %{status: :succeeded}}} = charge(server, 40)
    assert_receive {:execution, %{cents: 40}}
    assert {:governed, %{act: nil}} = charge(server, 1)
    GenServer.stop(server)

    assert {:error, _} =
             Server.start_link(options(storage: {:disk, c.tmp_dir}, meters: %{refunds: 101}))
  end

  test "no unbound amounts, ambiguous names or widening by Activity" do
    for bad <- [%{}, %{cents: 0}, %{cents: -1}, %{cents: 1.0}, %{"cents" => 1, cents: 2}] do
      assert {:error, :invalid_meter_amount} =
               Limits.charge(@charge, Map.put(bad, :currency, "EUR"), %{})
    end

    assert {:error, :managed_condition_unsatisfied} = Limits.charge(@charge, %{cents: 5}, %{})

    assert {:error, :managed_amount_exceeded} =
             Limits.charge(@charge, %{cents: 50, currency: "EUR"}, %{activity: %{}})

    assert {:error, :managed_amount_exceeded} =
             Limits.charge(@charge, %{cents: 90, currency: "EUR"}, %{})

    assert {:ok, %{"mail" => 1}, 1} = Limits.charge([meter: :mail, amount: 1], %{}, %{})
    assert {:ok, %{}, 0} = Limits.charge([], %{}, %{})

    for meters <- [%{}, %{refunds: -1}, %{"refunds" => 1, refunds: 1}, nil] do
      assert {:error, _} = Server.start_link(options(meters: meters))
    end
  end

  test "a full key ledger still permits exact retries" do
    {:ok, server} = Server.start_link([submission_capacity: 1] ++ options([]))
    assert {:error, :invalid_attempt_ref} = GAM.reconcile(server, "")
    assert {:error, :unknown_attempt} = GAM.reconcile(server, "absent")
    assert {:ok, %{used: 0, remaining: 1, status: :ok}} = GAM.submission_capacity(server)
    args = %{cents: 25, currency: "EUR"}
    assert {:ok, id} = GAM.submit(server, :charge, args, key: "one")
    assert_receive {:done, _}, 5000
    assert_receive {:execution, _}
    assert {:ok, %{used: 1, remaining: 0, status: :full}} = GAM.submission_capacity(server)
    assert {:ok, ^id} = GAM.submit(server, :charge, args, key: "one")

    assert {:error, :submission_key_conflict} =
             GAM.submit(server, :charge, %{args | cents: 5}, key: "one")

    assert {:error, :submission_key_capacity_reached} =
             GAM.submit(server, :charge, args, key: "two")

    refute_receive {:execution, _}
    GenServer.stop(server)
  end

  test "a human sees the cost before confirmation and the exact amount is charged" do
    {:ok, server} = Server.start_link(options(operations: %{charge: [confirm: true] ++ @charge}))
    assert {:ok, _} = GAM.submit(server, :charge, %{currency: "EUR", cents: 30})
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 5000
    assert material["rendered_payload"] =~ "Refunds: 30"
    refute_receive {:execution, _}
    ref = material["presentation_ref"]
    assert :ok = Server.presented(server, ref)
    assert_receive {Server, ^server, {:pending, _, _}}, 5000
    assert {:ok, _} = Server.decide(server, nil, ref, :confirm)
    assert_receive {:execution, %{cents: 30}}, 5000
    assert_receive {:done, {:governed, %{act: act}}}, 5000
    assert act.consequence["meter_requests"] == %{"refunds" => 30}
    GenServer.stop(server)
  end

  test "two Activities share the last units, each subject to a tighter cap" do
    {:ok, server} = Server.start_link(options(meters: %{refunds: 60}))
    assert :queued = GenServer.call(server, {:refund, 41})
    assert_receive {Server, ^server, {:activity, _, {:completed, :denied}}}, 5000
    refute_receive {:execution, _}
    for _ <- 1..2, do: assert(:queued == GenServer.call(server, {:refund, 40}))
    assert_receive {Server, ^server, {:activity, _, {:completed, :charged}}}, 5000
    assert_receive {Server, ^server, {:activity, _, {:completed, :denied}}}, 5000
    assert_receive {:execution, %{cents: 40}}
    refute_receive {:execution, _}
    assert {:governed, %{outcome: %{status: :succeeded}}} = charge(server, 20)
    GenServer.stop(server)
  end

  test "a nested service input binds currency and quantity to the signed request" do
    rule = [
      meter: :refunds,
      amount: {:field, ["input", "cents"]},
      require_fields: %{["input", "currency"] => "EUR"}
    ]

    {:ok, server} = Server.start_link(options(operations: %{charge: rule}))
    args = %{"input" => %{"currency" => "EUR", "cents" => 25}, "cents" => 1}
    assert {:ok, _} = GAM.submit(server, :charge, args)
    assert_receive {:done, {:governed, %{act: act}}}, 5000
    assert act.consequence["meter_requests"] == %{"refunds" => 25}
    assert {:error, :managed_condition_unsatisfied} = Limits.charge(rule, %{"input" => []}, %{})

    assert {:error, :invalid_meter_amount} =
             Limits.charge(rule, put_in(args, ["input", :cents], 5), %{})

    GenServer.stop(server)
  end

  test "a smaller capacity never invalidates retained keys and warning starts at 80 percent" do
    alias Spectre.Server.Submission
    state = %{external_submissions: Map.new(1..4, &{&1, :stored}), opts: [submission_capacity: 5]}
    assert %{status: :warning, remaining: 1} = Submission.capacity(state)

    assert %{status: :full, remaining: 0, used: 4} =
             Submission.capacity(%{state | opts: [submission_capacity: 3]})

    for invalid <- [1.5, 0, -1, nil],
        do: refute(Submission.valid_limit?(submission_capacity: invalid))
  end
end
