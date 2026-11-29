Code.require_file("support/gam/projection_store.ex", __DIR__)

defmodule Spectre.GAM.StorageContractTest do
  use ExUnit.Case, async: true

  alias Spectre.GAM.{History, Projection, Value}
  alias Spectre.Test.GAM.ProjectionStore

  test "a host can append, page and verify the same captured history through Spectre" do
    adapter = ExGAM.Ledger.Store.ETS
    store = {adapter, server: start_supervised!({adapter, []})}
    domain = "domain:archive"
    assert :not_found = History.load(store, domain)

    assert {:ok, 2} =
             History.append(store, domain, "batch:one", [%{seq: 1}, %{seq: 2}], 0, recorded_at: 1)

    assert {:ok, 3} = History.append(store, domain, "batch:two", [%{seq: 3}], 2, recorded_at: 2)
    assert {:ok, %{revision: 3, head_digest: digest}} = History.head(store, domain)
    assert History.valid_digest?(digest)
    assert digest != History.genesis_digest()
    assert {:ok, %{entries: [%{payload: %{seq: 3}}]}} = History.read_batch(store, domain, 3)
    assert {:ok, 3} = History.verify(store, domain)
    assert {:ok, snapshot} = History.load(store, domain, [])
    assert {:ok, %{head_digest: ^digest}} = History.verify_snapshot(snapshot)

    assert {:error, _} =
             History.verify_snapshot(%{snapshot | head_digest: History.genesis_digest()})

    assert {:error, _} = History.replay(snapshot)
    assert :ok = History.load_schemas()
  end

  test "the PostgreSQL migration uses the namespace requested by the host" do
    opts = [schema: "audit", table_prefix: "missions"]
    assert {ExGAM.Ledger.Store.Postgres, ^opts} = History.postgres(opts)
    assert {:ok, %{schema: "audit", table_prefix: "missions"}} = History.namespace(opts)
    assert {:ok, %{up: up, down: down}} = History.migration_sql(opts)
    assert Enum.join(up) =~ ~s("audit"."missions_heads")
    assert Enum.join(down) =~ ~s("audit"."missions_heads")
  end

  test "projection readers can pin a revision and reject a stale cursor after a commit" do
    {:ok, pid} = ProjectionStore.start_link()
    store = {ProjectionStore, server: pid}
    assert :not_found = Projection.head(store, "domain:test")
    assert {:ok, handle} = Projection.open(store, "domain:test")
    assert {:ok, %{handle: ^handle, cursor: before}} = Projection.head(store, handle.domain)
    next = %{revision: 1, head_digest: Value.digest!(1)}
    key = {:evidence_revisions, 1}
    assert :evidence_revisions in Projection.collections()
    assert Projection.position(:evidence_revisions, 1) == 1
    assert Projection.group(:act_declassifications, {"act", "row"}) == "act"
    assert :ok = Projection.commit(store, handle, before, next, [{:put, key, "evidence:one"}])
    assert {:error, _} = Projection.fetch(store, handle, before, [key])
    assert {:ok, %{^key => bytes}} = Projection.fetch(store, handle, next, [key])

    assert {:ok, [{^key, ^bytes}], nil} =
             Projection.page(store, handle, next, :evidence_revisions)

    assert {:ok, [{^key, ^bytes}], nil} =
             Projection.page(store, handle, next, :evidence_revisions, limit: 1)

    assert {:ok, ^bytes} = Projection.encode("evidence:one")
    assert {:ok, "evidence:one"} = Projection.decode(bytes)
  end

  test "a recognized archived row is decoded as the current typed governance record" do
    record = struct(ExGAM.Principal)

    opts = [
      allowed_structs: [ExGAM.Principal],
      struct_tags: %{ExGAM.Principal => "Elixir.Spectre.GAM.Principal"}
    ]

    assert {:ok, bytes} = Spectre.Canonical.Value.encode_budgeted(record, opts)
    assert {:ok, ^record} = Projection.decode(bytes)
    assert {:error, _} = Projection.decode("invalid")
  end

  test "canonical values preserve their identity across storage round trips and enforce byte limits" do
    value = %{"decision" => ["approve", 7]}
    assert :ok = Value.validate(value)
    assert {:ok, bytes} = Value.encode(value)
    assert bytes == Value.encode!(value)
    assert {:ok, ^value} = Value.decode(bytes)
    assert Value.digest!(value) == Value.digest!(value, max_bytes: 4096)
    assert {:error, _} = Value.validate(value, max_bytes: 1)
    assert {:error, _} = Value.encode(value, max_bytes: 1)
    assert {:error, _} = Value.decode(bytes, max_bytes: 1)
  end
end
