defmodule Spectre.Server.SubmissionIndexTest do
  use ExUnit.Case, async: true
  alias ExGAM.Canonical.Value
  alias Spectre.Server.{Checkpoint, Submission, SubmissionIndex}
  alias Spectre.Server.GAM.Managed.{Idempotency, Store}

  defmodule Unavailable do
    def put_new(:lost, _, _), do: {:error, :exists}
    def put_new(:offline, _, _), do: {:error, :offline}
    def fetch(_, _), do: :not_found
  end

  defp sample(n) do
    key = if rem(n, 2) == 0, do: "external-#{n}", else: {:operation, Value.digest!({"job", n})}
    {key, Value.digest!({:task, n}), String.pad_leading(to_string(n), 36, "0")}
  end

  defp add(state, rows) do
    Enum.reduce(rows, state, fn {key, digest, id}, state ->
      assert {:ok, index} = SubmissionIndex.remember(state, key, digest, id)
      %{state | external_submissions: index}
    end)
  end

  defp read(state, rows) do
    assert SubmissionIndex.valid?(state.external_submissions)
    assert SubmissionIndex.count(state.external_submissions) == length(rows)

    for {key, fingerprint, id} <- rows do
      assert %{fingerprint: ^fingerprint, id: ^id} = SubmissionIndex.lookup(state, key)
    end

    refute SubmissionIndex.lookup(state, "absent")
  end

  test "legacy maps rotate without losing a key and the whole checkpoint stays portable" do
    rows = Enum.map(1..1200, &sample/1)
    original = add(%{opts: [submission_hot_keys: :infinity], external_submissions: %{}}, rows)
    state = add(%{opts: [], external_submissions: %{}}, rows)
    assert {:submission_pages, recent, pages} = state.external_submissions
    assert map_size(recent) in 1000..1063
    assert length(pages) == 3
    assert {:ok, bytes} = Checkpoint.encode_value(state.external_submissions)
    assert {:ok, restored} = Checkpoint.decode_snapshot(bytes)
    read(%{state | external_submissions: restored}, rows)
    assert byte_size(bytes) < byte_size(Value.encode!(original.external_submissions))
    refute SubmissionIndex.valid?({:submission_pages, recent, []})
    refute SubmissionIndex.valid?({:submission_pages, recent, [{"bad", :missing}]})
    refute SubmissionIndex.valid?({:submission_pages, recent, [{<<0::64>>, {:inline, "bad"}}]})
    refute SubmissionIndex.valid?({:submission_pages, recent, [{<<0::64>>, :unknown}]})
    for n <- [false, nil, 0, -1, 0.1], do: refute(Submission.valid_limit?(submission_hot_keys: n))
  end

  test "a matching short hint alone cannot identify another request" do
    key = "fresh"
    <<hint::binary-size(8), rest::binary>> = :crypto.hash(:sha256, Value.encode!(key))
    <<head, tail::binary>> = rest
    other = <<hint::binary, Bitwise.bxor(head, 1), tail::binary, 0::size(544)>>
    pages = [{hint, {:inline, other}}]
    state = %{external_submissions: {:submission_pages, %{}, pages}}
    assert SubmissionIndex.valid?(state.external_submissions)
    refute SubmissionIndex.lookup(state, key)
  end

  test "legacy fingerprints accept only equivalent options in packed and recent keys" do
    first = [on_result: :submission, confirmation: false]
    second = [on_result: :sent, confirmation: true]
    a = Spectre.Identity.uuid7()
    b = Spectre.Identity.uuid7()

    state =
      add(%{opts: [submission_hot_keys: 1], external_submissions: %{}, consumer: self()}, [
        {"a", Value.digest!({:task, %{}, first}), a},
        {"b", Value.digest!({:task, %{}, second}), b}
      ])

    assert {:submission_pages, _, [_]} = state.external_submissions
    assert {:existing, ^a} = Submission.acquire(state, self(), :task, %{}, key: "a")

    assert {:existing, ^b} =
             Submission.acquire(state, self(), :task, %{},
               key: "b",
               confirmation: true,
               on_result: :sent
             )

    for opts <- [
          [key: "a", on_result: :sent],
          [key: "b", on_result: :sent],
          [key: "a", confirmation: true]
        ] do
      assert {:error, :submission_key_conflict} =
               Submission.acquire(state, self(), :task, %{}, opts)
    end
  end

  test "a failed page write cannot consume the next key or discard the old one" do
    assert Submission.valid_limit?(submission_hot_keys: :infinity)
    opts = [checkpoint: {Unavailable, :offline, :root}, submission_hot_keys: 1]
    state = add(%{opts: opts, external_submissions: %{}}, [sample(1)])
    {key, fp, id} = sample(2)
    assert {:error, :offline} = SubmissionIndex.remember(state, key, fp, id)
    read(state, [sample(1)])
    refute SubmissionIndex.lookup(state, key)
  end

  test "only the same command can resume a claim and uncertainty blocks competing proposals" do
    task = %{settings: [idempotency_key: {:field, "request"}]}
    host = %{effects: %{task: task}, refs: %{domain: "domain"}}
    ctx = %{managed: host, managed_operation: :task, command_id: "one"}
    args = %{request: 1}
    config = [store: {Store, start_supervised!({Store, []})}]
    assert :ok = Idempotency.claim(config, ctx, args)
    assert :ok = Idempotency.claim(config, ctx, args)

    assert {:error, {:duplicate_submission, "one"}} =
             Idempotency.claim(config, %{ctx | command_id: "two"}, args)

    assert {:error, :submission_index_unavailable} =
             Idempotency.claim([store: {Unavailable, :lost}], ctx, args)

    assert {:error, :offline} = Idempotency.claim([store: {Unavailable, :offline}], ctx, args)
  end

  test "immutable pages survive a repeated write and missing data prevents an unsafe retry" do
    store = start_supervised!({Store, []})
    options = [checkpoint: {Store, store, :root}, submission_hot_keys: 2]
    base = %{opts: options, external_submissions: %{}}
    rows = Enum.map(1..10, &sample/1)
    state = add(base, rows)
    assert ^state = add(base, rows)
    read(state, rows)
    assert {:submission_pages, _, pages} = state.external_submissions
    [{_, {:stored, digest}} | _] = pages
    key = {:submission_page, digest}
    assert {:ok, entry} = Store.fetch(store, key)
    assert {:ok, revision} = Store.compare_and_swap(store, key, entry.revision, "broken")
    assert {:error, :submission_index_unavailable} = SubmissionIndex.lookup(state, "external-8")
    assert :ok = Store.delete(store, key, revision)
    assert {:error, :submission_index_unavailable} = SubmissionIndex.lookup(state, "external-8")

    assert {:error, :submission_index_unavailable} =
             Submission.acquire(Map.put(state, :consumer, self()), self(), :task, %{},
               key: "external-8"
             )

    detached = add(%{base | opts: [payload_store: :external] ++ options}, rows)
    assert {:submission_pages, _, [{_, {:inline, _}} | _]} = detached.external_submissions
    read(detached, rows)
  end
end
