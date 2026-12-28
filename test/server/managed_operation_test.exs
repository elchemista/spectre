defmodule Spectre.Server.ManagedOperationTest do
  use ExUnit.Case, async: false
  alias Spectre.{GAM, Server}
  alias Spectre.Server.GAM.Managed.Idempotency
  alias Spectre.Server.Runtime.Submissions

  defmodule Effect do
    @behaviour Spectre.Server.GAM.EffectAdapter
    @impl true
    def execute_effect(op, args, _) do
      send(Spectre.Server.ManagedOperationTest, {:executed, op, args})

      if args[:hold] do
        send(Spectre.Server.ManagedOperationTest, {:executing, self()})

        receive do
          :release -> :ok
        after
          10_000 -> raise "effect was not released"
        end
      end

      if args[:lost], do: {:error, :ambiguous, :timeout}, else: {:ok, :done}
    end

    @impl true
    def observe_effect(op, _, _) do
      send(Spectre.Server.ManagedOperationTest, {:observed, op})
      {:ok, :succeeded, %{reference: "original"}}
    end
  end

  defmodule Package do
    use Spectre.Stack.Installable, id: :operations, version: "0.1.0", spectre: "~> 0.5.0"
    @impl true
    def effects(_) do
      for op <- [:task, :publish], into: %{} do
        {op,
         %{
           contract: 1,
           adapter: Effect,
           operation: op,
           side_effect: :reconcilable,
           material: :arguments,
           partition: [:subject],
           schema_hash: nil,
           config: %{}
         }}
      end
    end
  end

  defmodule Child do
    use Spectre.Activity
    def handle_start(args, ctx), do: propose(ctx, :task, args)
    def handle_result(:propose, {:governed, _}, ctx), do: complete(ctx, :ok)
    def handle_result(:propose, {:error, reason}, ctx), do: complete(ctx, reason)
    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule Stack do
    use Spectre.Stack
    install(Package)
    activity(:child, Child)
  end

  defmodule App do
    use Spectre.Server
    def handle_action(%{args: %{mode: :invalid}}, _), do: :unsupported
    def handle_action(%{args: %{mode: :volatile}}, _), do: {:reject, self()}
    def handle_action(%{args: %{mode: :deny}}, _), do: {:reject, :application_policy}
    def handle_action(%{args: %{mode: :ask}}, _), do: :confirm
    def handle_action(_, _), do: :default

    def handle_info(:resume_wait, ctx) do
      [pending] = Map.values(ctx.pending_by_id)
      {:noreply, resume_pending(ctx, pending.id)}
    end

    def handle_info(message, ctx), do: super(message, ctx)

    def handle_call({:run, args}, _, ctx), do: {:reply, :ok, start_activity(ctx, :child, args)}
    def handle_call(request, from, ctx), do: super(request, from, ctx)

    def handle_result(:submission, result, ctx) do
      send(Spectre.Server.ManagedOperationTest, {:result, result})
      no_response(ctx)
    end

    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule Agent do
    use Spectre.Agent, stack: Stack, server: App
  end

  setup do
    Process.register(self(), __MODULE__)
    :ok
  end

  defp opts(gam, options \\ []) do
    [
      agent: Agent,
      consumer: self(),
      identity: %{subject: "user-#{inspect(self())}", tenant: "one"},
      gam: gam
    ] ++
      options
  end

  defp accept(server) do
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 5000
    ref = material["presentation_ref"]
    :ok = Server.presented(server, ref)
    assert_receive {Server, ^server, {:pending, _, _}}, 5000
    {:ok, _} = Server.decide(server, nil, ref, :confirm)
  end

  test "managed effect telemetry reports an outcome without exposing arguments" do
    recipient = self()
    handler = fn event, measures, metadata -> send(recipient, {event, measures, metadata}) end

    server =
      start_supervised!({Server, opts([operations: %{task: []}], telemetry_handler: handler)})

    assert {:ok, _} = GAM.submit(server, :task, %{secret: "private"})
    assert_receive {[:spectre, :server, :effect, :stop], %{duration_us: elapsed}, meta}, 5000
    assert elapsed >= 0
    assert meta == %{outcome: :succeeded}
    assert_receive {:result, {:governed, _}}, 5000
  end

  test "ordinary tasks have no counter, even when a separate optional meter is exhausted" do
    server =
      start_supervised!(
        {Server,
         opts(
           [
             meters: %{optional: 0},
             operations: %{
               task: [],
               publish: [meter: :optional, amount: 1, confirm: true]
             }
           ],
           submission_capacity: 1
         )}
      )

    assert {:ok, %{available: 0}} = GAM.balance(server, :optional)
    assert {:ok, blocked} = GAM.submit(server, :publish, %{})
    assert_receive {:result, {:error, {:insufficient_meter_quantity, "optional"}}}, 5000
    assert {:ok, %{status: :rejected, attempt_ref: nil}} = GAM.status(server, blocked)
    refute_receive {Server.GAM.Managed, _, {:presentation, _}}
    refute_receive {:executed, :publish, _}

    for n <- 1..5 do
      assert {:ok, id} = GAM.submit(server, :task, %{n: n})
      assert_receive {:executed, :task, %{n: ^n}}, 5000
      assert_receive {:result, {:governed, %{outcome: %{status: :succeeded}}}}, 5000
      assert {:ok, %{command_id: ^id, status: :succeeded}} = GAM.status(server, id)
    end

    assert {:ok, %{used: 0}} = GAM.submission_capacity(server)
  end

  test "the application can deny, request confirmation or allow, without any meters" do
    server = start_supervised!({Server, opts(operations: %{task: []})})
    assert {:ok, rejected} = GAM.submit(server, :task, %{mode: :deny})
    assert_receive {:result, {:error, {:action_rejected, :application_policy}}}, 5000
    assert {:ok, %{status: :rejected, attempt_ref: nil}} = GAM.recover(server, rejected)
    refute_receive {:executed, _, _}
    assert {:ok, id} = GAM.submit(server, :task, %{mode: :ask})
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 5000
    ref = material["presentation_ref"]
    :ok = Server.presented(server, ref)
    assert_receive {Server, ^server, {:pending, _, _}}, 5000
    assert {:ok, %{status: :awaiting_confirmation}} = GAM.recover(server, id)
    assert {:error, :unknown_command} = GAM.status(server, "show:" <> id)
    {:ok, _} = Server.decide(server, nil, ref, :confirm)
    assert_receive {:executed, :task, _}, 5000
    assert_receive {:result, {:governed, _}}, 5000
    assert {:ok, %{status: :succeeded}} = GAM.status(server, id)
    assert {:error, :unknown_meter} = GAM.balance(server, :absent)
    assert {:error, :unknown_command} = GAM.status(server, "unknown")
    assert {:error, :invalid_command_id} = GAM.recover(server, "")
    assert {:error, :invalid_meter} = GAM.balance(server, nil)

    assert {:error, :untrusted_audit_transport} =
             Task.async(fn -> GAM.status(server, id) end) |> Task.await()

    assert {:error, :untrusted_audit_transport} =
             Task.async(fn -> GAM.balance(server, :absent) end) |> Task.await()
  end

  @tag :tmp_dir
  test "refused requests retain their status without spending or executing", %{tmp_dir: dir} do
    task = [
      meter: :budget,
      amount: {:field, :cents},
      max_amount: 80,
      require_fields: %{currency: "EUR"}
    ]

    options = opts(storage: {:disk, dir}, meters: %{budget: 100}, operations: %{task: task})
    {:ok, server} = Server.start_link(options)

    refusals = [
      {%{mode: :deny}, {:action_rejected, :application_policy}},
      {%{cents: 81, currency: "EUR"}, :managed_amount_exceeded},
      {%{cents: 20, currency: "USD"}, :managed_condition_unsatisfied},
      {%{currency: "EUR"}, :invalid_meter_amount}
    ]

    requests =
      for {args, reason} <- refusals do
        key = Spectre.Identity.uuid7()
        assert {:ok, id} = GAM.submit(server, :task, args, key: key)
        assert_receive {:result, {:error, ^reason}}, 5000
        assert {:ok, %{status: :rejected, attempt_ref: nil}} = GAM.status(server, id)
        {id, args, key}
      end

    GenServer.stop(server)
    {:ok, server} = Server.start_link(options)

    for {id, args, key} <- requests do
      assert {:ok, ^id} = GAM.submit(server, :task, args, key: key)

      assert {:ok, %{status: :rejected, next_action: :none, attempt_ref: nil}} =
               GAM.recover(server, id)
    end

    assert {:ok, %{available: 100}} = GAM.balance(server, :budget)
    GenServer.stop(server)
    refute_receive {:executed, _, _}
    refute_receive {:observed, _}
  end

  @tag :tmp_dir
  test "a declined presentation stays rejected across a restart", %{tmp_dir: dir} do
    options = opts(storage: {:disk, dir}, operations: %{task: [confirm: true]})
    {:ok, server} = Server.start_link(options)
    assert {:ok, id} = GAM.submit(server, :task, %{})
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 5000
    ref = material["presentation_ref"]
    :ok = Server.presented(server, ref)
    assert_receive {Server, ^server, {:pending, _, _}}, 5000
    {:ok, _} = Server.decide(server, nil, ref, :reject)
    assert_receive {:result, {:consent, :rejected}}, 5000
    GenServer.stop(server)
    {:ok, server} = Server.start_link(options)

    assert {:ok, %{status: :rejected, next_action: :none, attempt_ref: nil}} =
             GAM.recover(server, id)

    refute_receive {:executed, _, _}
    refute_receive {:observed, _}
    GenServer.stop(server)
  end

  @tag :tmp_dir
  test "a renewed presentation reports the refusal on the original command", %{tmp_dir: dir} do
    options = opts(storage: {:disk, dir}, operations: %{task: [confirm: true]})
    {:ok, first} = Server.start_link(options)
    assert {:ok, id} = GAM.submit(first, :task, %{})
    assert_receive {Server.GAM.Managed, _, {:presentation, material}}, 5000
    :ok = Server.presented(first, material["presentation_ref"])
    assert_receive {Server, ^first, {:pending, _, _}}, 5000
    GenServer.stop(first)

    {:ok, second} = Server.start_link(options)
    assert {:ok, %{status: :suspended, next_action: :resume}} = GAM.status(second, id)
    send(second, :resume_wait)
    assert_receive {Server.GAM.Managed, _, {:presentation, renewed}}, 5000
    ref = renewed["presentation_ref"]
    :ok = Server.presented(second, ref)
    assert_receive {Server, ^second, {:pending, _, _}}, 5000
    assert {:ok, %{status: :awaiting_confirmation}} = GAM.status(second, id)
    {:ok, _} = Server.decide(second, nil, ref, :reject)
    assert_receive {:result, {:consent, :rejected}}, 5000
    GenServer.stop(second)

    {:ok, third} = Server.start_link(options)
    assert {:ok, %{status: :rejected, attempt_ref: nil}} = GAM.recover(third, id)
    refute_receive {:executed, _, _}
    refute_receive {:observed, _}
    GenServer.stop(third)
  end

  @tag :tmp_dir
  test "a field binds one command across confirmations and disk restart", %{tmp_dir: dir} do
    args = %{document: %{id: "A"}, revision: 1}
    task = [confirm: true, idempotency_key: {:field, ["document", "id"]}]
    options = opts(storage: {:disk, dir}, operations: %{task: task})
    {:ok, server} = Server.start_link(options)
    assert {:ok, id} = GAM.submit(server, :task, args)
    accept(server)
    assert_receive {:result, {:governed, _}}, 5000
    assert_receive {:executed, :task, ^args}
    GenServer.stop(server)
    {:ok, server} = Server.start_link(options)
    assert {:ok, ^id} = GAM.submit(server, :task, args)
    assert {:ok, %{status: :succeeded, requires_review: false}} = GAM.recover(server, id)
    assert {:error, :submission_key_conflict} = GAM.submit(server, :task, %{args | revision: 2})

    for invalid <- [
          %{},
          %{document: %{id: ""}},
          %{document: %{id: nil}},
          %{document: %{"id" => "x", id: "y"}}
        ] do
      assert {:error, :invalid_idempotency_key} = GAM.submit(server, :task, invalid)
    end

    assert {:error, :invalid_idempotency_key} = GAM.submit(server, :task, args, key: "bypass")
    refute_receive {:executed, _, _}
    refute_receive {Server.GAM.Managed, _, {:presentation, _}}
    GenServer.stop(server)
  end

  @tag :tmp_dir
  test "recovery by command id observes once and leaves independent review open", %{tmp_dir: dir} do
    options = opts(storage: {:disk, dir}, operations: %{task: []})
    {:ok, server} = Server.start_link(options)
    assert {:ok, id} = GAM.submit(server, :task, %{lost: true})
    assert_receive {:executed, :task, _}, 5000
    assert_receive {:result, {:governed, %{attempt: %{ref: ref}}}}, 5000
    GenServer.stop(server)
    {:ok, server} = Server.start_link(options)

    assert {:ok, %{status: :uncertain, attempt_ref: ^ref, next_action: :reconcile}} =
             GAM.status(server, id)

    assert {:ok,
            %{status: :succeeded, attempt_ref: ^ref, next_action: :review, requires_review: true} =
              result} = GAM.recover(server, id)

    assert_receive {:observed, :task}
    assert {:ok, ^result} = GAM.recover(server, id)
    refute_receive {:observed, :task}
    refute_receive {:executed, _, _}
    GenServer.stop(server)
  end

  test "reconciliation hides an attempt from another tenant with the same subject" do
    first = opts(operations: %{task: []})
    second = Keyword.update!(first, :identity, &%{&1 | tenant: "two"})
    owner = start_supervised!({Server, first}, id: :owner)
    other = start_supervised!({Server, second}, id: :other)

    assert {:ok, _} = GAM.submit(owner, :task, %{lost: true})
    assert_receive {:executed, :task, _}, 5000
    assert_receive {:result, {:governed, %{attempt: %{ref: ref}}}}, 5000

    assert {:error, :unknown_attempt} = GAM.reconcile(other, ref)
    refute_receive {:observed, _}
    assert {:ok, %{status: :succeeded, attempt_ref: ^ref}} = GAM.reconcile(owner, ref)
    assert_receive {:observed, :task}
    refute_receive {:executed, _, _}
  end

  test "concurrent activities share one operation identity" do
    task = [idempotency_key: {:field, :id}, activities: [Child]]
    server = start_supervised!({Server, opts(operations: %{task: task})})
    for _ <- 1..2, do: assert(:ok == GenServer.call(server, {:run, %{id: "same"}}))
    assert_receive {Server, ^server, {:activity, _, {:completed, :ok}}}, 5000

    assert_receive {Server, ^server,
                    {:activity, _, {:completed, {:duplicate_submission, original}}}},
                   5000

    assert {:ok, %{status: :succeeded}} = GAM.status(server, original)
    assert_receive {:executed, :task, _}
    refute_receive {:executed, _, _}
  end

  @tag :tmp_dir
  test "an Activity owns the original ID during execution and after restart", %{tmp_dir: dir} do
    task = [idempotency_key: {:field, "id"}, activities: [Child]]
    options = opts([storage: {:disk, dir}, operations: %{task: task}], submission_capacity: 1)
    {:ok, server} = Server.start_link(options)
    args = %{id: "refund-123", cents: 25, hold: true}
    wrong = %{args | cents: 30}
    :ok = GenServer.call(server, {:run, args})
    assert_receive {:executed, :task, ^args}, 5000
    assert_receive {:executing, worker}, 5000
    assert {:error, :submission_key_conflict} = GAM.submit(server, :task, wrong)
    assert {:ok, original} = GAM.submit(server, :task, args)
    send(worker, :release)
    assert_receive {Server, ^server, {:activity, _, {:completed, :ok}}}, 5000
    assert {:ok, %{command_id: ^original, status: :succeeded}} = GAM.recover(server, original)
    assert {:ok, %{used: 0}} = GAM.submission_capacity(server)
    assert {:ok, _} = GAM.submit(server, :task, %{id: "other"})
    assert_receive {:executed, :task, %{id: "other"}}, 5000
    assert_receive {:result, {:governed, _}}, 5000
    GenServer.stop(server)

    {:ok, server} = Server.start_link(options)
    assert {:ok, %{status: :full}} = GAM.submission_capacity(server)
    assert {:error, :submission_key_conflict} = GAM.submit(server, :task, wrong)
    assert {:ok, ^original} = GAM.submit(server, :task, args)
    assert {:ok, %{status: :succeeded}} = GAM.recover(server, original)
    GenServer.stop(server)
    refute_receive {:executed, _, _}
    refute_receive {:result, _}
  end

  @tag :tmp_dir
  test "an Activity winning between lookup and commit leaves no external key", %{tmp_dir: dir} do
    task = [idempotency_key: {:field, :id}, activities: [Child]]
    options = opts(storage: {:disk, dir}, operations: %{task: task})
    {:ok, server} = Server.start_link(options)
    args = %{id: "refund-456", cents: 25}
    wrong = %{args | cents: 30}
    caller = self()
    initial = :sys.get_state(server)

    # Split the two phases of submit/4 to force the race without timing sleeps.
    prepared =
      for input <- [wrong, args] do
        assert {:ok, key, fingerprint} =
                 Server.Submission.acquire(initial, caller, :task, input, [])

        {input, key, fingerprint}
      end

    :ok = GenServer.call(server, {:run, args})
    assert_receive {:executed, :task, ^args}, 5000
    assert_receive {Server, ^server, {:activity, _, {:completed, :ok}}}, 5000

    for {input, key, fingerprint} <- prepared do
      :sys.replace_state(server, fn state ->
        {:reply, reply, next} =
          Submissions.commit(state, caller, :task, input, [], key, fingerprint)

        send(caller, {:submitted, reply})
        next
      end)
    end

    assert_receive {:submitted, {:error, :submission_key_conflict}}
    assert_receive {:submitted, {:ok, id}}
    assert {:ok, %{status: :succeeded}} = GAM.recover(server, id)
    GenServer.stop(server)

    {:ok, server} = Server.start_link(options)
    assert {:ok, %{used: 0}} = GAM.submission_capacity(server)
    assert {:ok, ^id} = GAM.submit(server, :task, args)
    assert {:error, :submission_key_conflict} = GAM.submit(server, :task, wrong)
    GenServer.stop(server)
    refute_receive {:executed, _, _}
    refute_receive {:result, _}
  end

  @tag :tmp_dir
  test "an interrupted acquisition resumes the staged ID on either side of the claim", %{
    tmp_dir: dir
  } do
    task = [idempotency_key: {:field, :id}]
    options = opts(storage: {:disk, dir}, operations: %{task: task})

    for claimed <- [false, true] do
      {:ok, server} = Server.start_link(options)
      args = %{id: to_string(claimed)}
      id = Spectre.Identity.uuid7()
      state = :sys.get_state(server)
      {:ok, key, fingerprint} = Server.Submission.acquire(state, self(), :task, args, [])
      {:ok, index} = Server.SubmissionIndex.remember(state, key, fingerprint, id)
      provenance = %{source: :external_actor, submitter_ref: "test"}

      command = %Server.Command{
        kind: :propose,
        args: [:task, args],
        opts: [on_result: :submission, external_submission: provenance]
      }

      entry = %{command: command, execution_started: false, event: nil, submission_key: key}

      :sys.replace_state(server, fn current ->
        Server.Checkpoint.save(%{current | external_submissions: index, outbox: %{id => entry}})
      end)

      if claimed do
        assert :ok = Idempotency.claim_external(state, key, :task, args, id)
      end

      GenServer.stop(server)
      {:ok, server} = Server.start_link(options)
      assert_receive {:executed, :task, ^args}, 5000
      assert_receive {:result, {:governed, _}}, 5000
      assert {:ok, ^id} = GAM.submit(server, :task, args)
      assert {:ok, %{status: :succeeded}} = GAM.recover(server, id)
      GenServer.stop(server)
    end

    refute_receive {:executed, _, _}
  end

  @tag :tmp_dir
  test "an operation claim also protects a later Activity after a restart", %{tmp_dir: dir} do
    task = [idempotency_key: {:field, "id"}]
    options = opts(storage: {:disk, dir}, operations: %{task: task, publish: task})
    {:ok, server} = Server.start_link(options)
    args = %{id: 42, value: "A"}
    assert {:ok, id} = GAM.submit(server, :task, args)
    assert_receive {:executed, :task, ^args}, 5000
    assert_receive {:result, {:governed, _}}, 5000
    GenServer.stop(server)

    {:ok, server} = Server.start_link(options)

    for {input, result} <- [
          {args, {:duplicate_submission, id}},
          {%{args | value: "B"}, :submission_key_conflict},
          {%{}, :invalid_idempotency_key}
        ] do
      :ok = GenServer.call(server, {:run, input})
      assert_receive {Server, ^server, {:activity, _, {:completed, ^result}}}, 5000
    end

    refute_receive {:executed, :task, _}
    assert {:ok, other} = GAM.submit(server, :publish, args)
    refute other == id
    assert_receive {:executed, :publish, ^args}, 5000
    assert_receive {:result, {:governed, _}}, 5000
    GenServer.stop(server)
  end

  test "a refused admission has a status and cannot be executed through recovery" do
    gam = [meters: %{optional: 0}, operations: %{task: [meter: :optional, amount: 1]}]
    server = start_supervised!({Server, opts(gam)})
    assert {:ok, id} = GAM.submit(server, :task, %{})
    assert_receive {:result, {:governed, %{act: nil, decision: %{outcome: reason}}}}, 5000

    assert {:ok, %{status: ^reason, attempt_ref: nil, next_action: :none}} =
             GAM.recover(server, id)

    refute_receive {:executed, _, _}
    refute_receive {:observed, _}
  end

  test "operation authority can be limited to the root independently of resource accounting" do
    server = start_supervised!({Server, opts(operations: %{task: [activities: []]})})
    :ok = GenServer.call(server, {:run, %{id: "private"}})

    assert_receive {Server, ^server,
                    {:activity, _, {:completed, :activity_operation_not_allowed}}},
                   5000

    refute_receive {:executed, _, _}
    assert {:ok, _} = GAM.submit(server, :task, %{})
    assert_receive {:executed, :task, _}, 5000
  end

  @tag :tmp_dir
  test "old external keys remain idempotent on disk even at capacity", %{tmp_dir: dir} do
    options =
      opts([storage: {:disk, dir}, operations: %{task: []}],
        submission_hot_keys: 1,
        submission_capacity: 3
      )

    {:ok, server} = Server.start_link(options)

    ids =
      for i <- 1..3 do
        assert {:ok, id} = GAM.submit(server, :task, %{i: i}, key: to_string(i))
        assert_receive {:executed, :task, _}, 5000
        assert_receive {:result, {:governed, _}}, 5000
        id
      end

    GenServer.stop(server)
    {:ok, server} = Server.start_link(options)
    assert {:ok, %{used: 3, status: :full}} = GAM.submission_capacity(server)

    for {id, i} <- Enum.with_index(ids, 1) do
      assert {:ok, ^id} = GAM.submit(server, :task, %{i: i}, key: to_string(i))

      assert {:ok, ^id} =
               GAM.submit(server, :task, %{i: i}, key: to_string(i), on_result: :submission)

      assert {:ok, ^id} =
               GAM.submit(server, :task, %{i: i},
                 confirmation: false,
                 on_result: :submission,
                 key: to_string(i)
               )
    end

    assert {:error, :submission_key_conflict} = GAM.submit(server, :task, %{}, key: "1")
    assert {:error, :submission_key_capacity_reached} = GAM.submit(server, :task, %{}, key: "4")
    refute_receive {:executed, _, _}
    GenServer.stop(server)
  end

  test "invalid application policies reject acquisition without claiming the key" do
    server = start_supervised!({Server, opts(operations: %{task: []})})

    for mode <- [:invalid, :volatile] do
      assert {:error, {:submission_rejected, _}} =
               GAM.submit(server, :task, %{mode: mode}, key: "one")
    end

    assert {:ok, %{used: 0}} = GAM.submission_capacity(server)
    assert {:ok, _} = GAM.submit(server, :task, %{}, key: "one")
    assert_receive {:executed, :task, %{}}, 5000
    assert_receive {:result, {:governed, _}}, 5000
  end

  test "invalid application bindings fail at startup" do
    for bindings <- [[], %{task: []}, %{task: %{candidate: {App, :missing}}}] do
      assert {:error, {:invalid_managed_bindings, _}} =
               Server.start_link(opts(operations: %{task: []}, bindings: bindings))
    end

    assert {:error, {:invalid_managed_limits, %{path: [:gam, :meters]}}} =
             Server.start_link(opts(operations: %{task: []}, meters: %{nil => 1}))
  end

  test "configuration errors identify the operation and invalid setting" do
    for {key, settings} <- [
          idempotency_key: [idempotency_key: :id],
          idempotency_key: [idempotency_key: {:field, []}],
          activities: [activities: "child"],
          meter: [meter: :missing, amount: 1],
          amount: [meter: :test],
          amount: [meter: :test, amount: -1],
          amount: [amount: 2],
          max_amount: [meter: :test, amount: 1, max_amount: 0],
          require_fields: [require_fields: false],
          risk: [risk: 1],
          reversible: [reversible: nil],
          observation_window_ms: [observation_window_ms: 0]
        ] do
      assert {:error, {:invalid_managed_limits, %{path: [:gam, :operations, :task, ^key]}}} =
               Server.start_link(opts(operations: %{task: settings}, meters: %{test: 5}))
    end
  end
end
