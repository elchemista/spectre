defmodule SpectreJournalPublicContractTest do
  use ExUnit.Case, async: true

  alias Spectre.Journal

  test "extension journal metadata is operational and privacy safe" do
    assert :ok =
             Journal.record(__MODULE__, :canonical_transition, %{revision: 1}, journal: false)

    assert :ok =
             Journal.record(__MODULE__, :canonical_transition, %{7 => :non_sensitive},
               journal: false
             )

    assert {:error, {:sensitive_journal_metadata, :text}} =
             Journal.record(__MODULE__, :canonical_transition, %{text: "private"}, journal: false)

    assert {:error, {:sensitive_journal_metadata, "TOKEN"}} =
             Journal.record(__MODULE__, :canonical_transition, %{"TOKEN" => "private"},
               journal: false
             )
  end

  test "applications can configure the same journal adapter in each supported form" do
    alias Spectre.Journal.Store
    for disabled <- [nil, false], do: assert({:ok, nil} == Store.normalize(disabled))
    assert {:ok, {__MODULE__, []}} == Store.normalize(__MODULE__)
    config = {__MODULE__, [topic: :events]}
    assert {:ok, ^config} = Store.normalize(config)
    assert {:ok, ^config} = Store.normalize(store: __MODULE__, topic: :events)

    for malformed <- [[], [store: false], %{}, true],
        do: assert({:error, :invalid_journal_store} == Store.normalize(malformed))

    for malformed <- [[:invalid], {__MODULE__, [:invalid]}],
        do: assert({:error, {:invalid_journal_store, :options}} == Store.normalize(malformed))
  end

  defmodule AuditStore do
    @behaviour Spectre.Journal.Store
    @impl true
    def append(record, opts) do
      send(opts[:observer], {:audit, record})
      opts[:result] || :ok
    end
  end

  defmodule Audited do
    use Spectre.Agent
    journal(AuditStore, mode: :sync, events: [:run])
  end

  test "extension events honor selection, turn identity and the store's failure policy" do
    config = [store: AuditStore, observer: self(), mode: :sync, events: [:run], on_error: :error]

    assert :ok =
             Journal.record(Audited, :run_started, %{revision: 3},
               journal: config,
               turn_id: "turn",
               trace_id: "trace"
             )

    assert_receive {:audit,
                    %{
                      turn_id: "turn",
                      trace_id: "trace",
                      phase: :run_started,
                      metadata: %{revision: 3}
                    }}

    assert :ok = Journal.record(Audited, :extension_ready, %{}, journal: config)
    refute_received {:audit, _}
    failed = Keyword.merge(config, events: [:extensions], result: {:error, :offline})

    assert {:error, {:journal_append_failed, :offline}} =
             Journal.record(Audited, :extension_ready, %{}, journal: failed)

    assert {:error, {:invalid_journal_configuration, _}} =
             Journal.record(Audited, :run_started, %{}, journal: true)

    assert {:error, {:invalid_journal_agent, nil}} = Journal.record(nil, :run_started, %{})
  end

  test "JSON storage restores typed journal fields and binary values inside nested lists" do
    alias Spectre.Journal.Record
    raw = <<0, 255>>

    record =
      Record.new(agent: Audited, phase: :run_started, metadata: %{"ids" => [[raw]], raw => 1})

    data = Record.to_json_map(record)
    assert data["metadata"]["$spectre:binary-key:AP8"] == 1

    assert {:ok, restored} =
             data |> Spectre.JSON.encode!() |> Spectre.JSON.decode!() |> Record.restore()

    assert restored.metadata["ids"] == [[raw]]
    assert restored.occurred_at == record.occurred_at
    assert restored.agent == Audited
    assert {:ok, ^restored} = Record.restore(restored)
    bad_data = put_in(data, ["metadata", "ids"], [[%{"$spectre" => "binary", "value" => "*"}]])
    assert {:error, {:invalid_journal_binary, "*"}} = Record.restore(bad_data)
    assert {:error, {:invalid_journal_record, nil}} = Record.restore(nil)
  end
end
