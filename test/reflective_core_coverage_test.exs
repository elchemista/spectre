defmodule SpectreReflectiveCoreCoverageTest.Agent do
  @moduledoc false

  use Spectre.Agent, id: :reflective_core_coverage_agent
end

defmodule SpectreReflectiveCoreCoverageTest.OwnerMissingValidate do
  @moduledoc false
end

defmodule SpectreReflectiveCoreCoverageTest.ContractValidator do
  @moduledoc false

  def accept(_component), do: :ok
  def reject(_component), do: {:error, :payload_rejected}
  def invalid_reply(_component), do: :accepted
  def raise_error(_component), do: raise("validator failed")
  def throw_error(_component), do: throw(:validator_failed)
end

defmodule SpectreReflectiveCoreCoverageTest do
  use ExUnit.Case, async: false

  alias Spectre.AgentRef
  alias Spectre.Authority.Envelope
  alias Spectre.Definition
  alias Spectre.Definition.Canonical.Data, as: CanonicalData
  alias Spectre.Definition.Component
  alias Spectre.Definition.ContractRegistry
  alias Spectre.Definition.Manifest
  alias Spectre.Execution.Closure
  alias SpectreReflectiveCoreCoverageTest.Agent
  @digest_a String.duplicate("a", 64)
  test "canonical lowering preserves data shape but never treats code as structural data" do
    callback = fn value -> String.trim(value) end

    input = %{
      regex: ~r/^safe$/iu,
      struct: %URI{scheme: "https", host: "example.test"},
      callback: callback,
      callback_pair: {String, :trim},
      callback_with_arguments: {String, :trim, [" value "]},
      ordinary_tuple: {:not_a_module, :value, [1, 2]},
      module: String
    }

    assert {:ok, lowered} = CanonicalData.lower(input, owner: Agent, path: [:root])
    assert get_in(lowered, [:regex, "$spectre_type"]) == "regex"
    assert get_in(lowered, [:struct, "$spectre_type"]) == "struct"
    assert get_in(lowered, [:callback, "$spectre_type"]) == "code_ref"
    assert get_in(lowered, [:callback_pair, "kind"]) == "callback"
    assert get_in(lowered, [:callback_with_arguments, "arguments"]) == [" value "]
    assert lowered.ordinary_tuple == {:not_a_module, :value, [1, 2]}

    assert {:error, {:executable_structural_value, [:payload]}} =
             CanonicalData.structural(%{nested: [{String, :trim}]}, path: [:payload])

    assert {:ok, %{safe: [1, {"two", false}]}} =
             CanonicalData.structural(%{safe: [1, {"two", false}]})
  end

  test "canonical lowering rejects deep, improper and VM-local values without raising" do
    deep = Enum.reduce(1..130, :leaf, fn _index, nested -> [nested] end)

    assert {:error, {:compiled_definition_depth_exceeded, path}} = CanonicalData.lower(deep)
    assert length(path) > 128

    assert {:error, {:improper_compiled_definition_list, [{:tail, 1}]}} =
             CanonicalData.lower([:head | :tail])

    assert {:error, {:nonportable_compiled_definition_value, [], :pid}} =
             CanonicalData.lower(self())

    assert {:error, {:nonportable_compiled_definition_value, [], :reference}} =
             CanonicalData.lower(make_ref())

    assert {:error, {:nonportable_compiled_definition_value, [], :bitstring}} =
             CanonicalData.lower(<<1::1>>)

    port = Port.open({:spawn, "true"}, [])

    assert {:error, {:nonportable_compiled_definition_value, [], :port}} =
             CanonicalData.lower(port)

    if Port.info(port), do: Port.close(port)
  end

  test "components round-trip exactly and reject secrets, AST and ambiguous fields" do
    assert {:ok, component} =
             Component.new(
               component_type: :audit_note,
               schema_ref: "spectre.test/audit-note/1",
               criticality: :descriptive,
               payload: %{"facts" => [1, true, "safe"]}
             )

    assert {:ok, ^component} = component |> Component.to_data() |> Component.from_data()

    assert {:error, {:invalid_definition_component_fields, ["extra"]}} =
             component
             |> Component.to_data()
             |> Map.put("extra", true)
             |> Component.from_data()

    assert {:error, {:invalid_definition_component_data, :list}} = Component.from_data([])
    assert {:error, {:invalid_definition_component, :tuple}} = Component.new({:bad})

    assert {:error, {:invalid_component_schema_ref, ""}} =
             Component.new(
               component_type: :audit_note,
               schema_ref: "",
               criticality: :descriptive,
               payload: %{}
             )

    assert {:error, {:secret_component_payload, ["nested", "auth_token"]}} =
             Component.new(
               component_type: :audit_note,
               schema_ref: "spectre.test/audit-note/1",
               criticality: :descriptive,
               payload: %{"nested" => %{"auth_token" => "private"}}
             )

    ast = {:remote_call, [line: 1], [:argument]}

    assert {:error, {:executable_component_ast, ["nested", 0]}} =
             Component.new(
               component_type: :audit_note,
               schema_ref: "spectre.test/audit-note/1",
               criticality: :descriptive,
               payload: %{"nested" => [ast]}
             )

    assert {:error, {:nonportable_component_payload, _reason}} =
             Component.new(
               component_type: :audit_note,
               schema_ref: "spectre.test/audit-note/1",
               criticality: :descriptive,
               payload: [1 | 2]
             )

    assert_raise ArgumentError, ~r/invalid Definition component/, fn -> Component.new!(%{}) end
  end

  test "component registry construction fails closed on malformed and duplicate contracts" do
    valid = [
      component_type: :coverage_contract,
      schema_ref: "spectre.test/registry/1",
      criticalities: [:advisory],
      version: 1
    ]

    assert {:ok, registry} = ContractRegistry.new([valid])
    assert {:ok, entry} = ContractRegistry.fetch(registry, "spectre.test/registry/1")
    assert entry.validator == nil

    assert {:error, {:duplicate_component_contract, "spectre.test/registry/1"}} =
             ContractRegistry.register(registry, valid)

    assert {:error, {:invalid_component_contract_ref, nil}} =
             ContractRegistry.new([valid, %{Map.new(valid) | schema_ref: nil}])

    for {attrs, expected} <- [
          {%{Map.new(valid) | component_type: {}}, {:invalid_component_contract_type, {}}},
          {%{Map.new(valid) | schema_ref: ""}, {:invalid_component_contract_ref, ""}},
          {%{Map.new(valid) | criticalities: []},
           {:invalid_component_contract_criticalities, []}},
          {%{Map.new(valid) | criticalities: [:invented]},
           {:invalid_component_contract_criticalities, [:invented]}},
          {%{Map.new(valid) | version: 0}, {:invalid_component_contract_version, 0}},
          {Map.put(Map.new(valid), :validator, :dynamic),
           {:invalid_component_contract_validator, :dynamic}}
        ] do
      assert {:error, ^expected} = ContractRegistry.register(registry, attrs)
    end

    for {value, shape} <- [
          {%{}, :map},
          {{:bad}, :tuple},
          {"bad", :binary},
          {:bad, :other}
        ] do
      assert {:error, {:invalid_component_contract_registry, ^shape}} =
               ContractRegistry.new(value)
    end

    for {value, shape} <- [{{:bad}, :tuple}, {"bad", :binary}, {:bad, :other}] do
      assert {:error, {:invalid_component_contract, ^shape}} =
               ContractRegistry.register(registry, value)
    end

    assert {:error, {:invalid_component_contract_snapshot, :binary}} =
             ContractRegistry.verify_snapshot(registry, definition_fixture() |> elem(0), "bad")

    assert_raise ArgumentError, ~r/invalid component registry/, fn ->
      ContractRegistry.new!([%{}])
    end
  end

  test "authority composition keeps the strict intersection and transports limit identities" do
    requested =
      Envelope.new!(
        operations: [:read, :write],
        effects: [%{"kind" => "lookup"}],
        limits: %{max_tokens: 80, max_pages: 4}
      )

    ceiling =
      Envelope.new!(
        operations: [:read, :admin],
        effects: [%{"kind" => "lookup"}],
        limits: %{max_tokens: 50, max_cost: 2.5}
      )

    effective = Envelope.compose!(requested, ceiling)
    assert effective.operations == [:read]
    assert effective.effects == [%{"kind" => "lookup"}]
    assert effective.limits == %{max_tokens: 50, max_pages: 4, max_cost: 2.5}
    assert Envelope.allows?(effective, :operations, :read)
    refute Envelope.allows?(effective, :operations, :write)
    refute Envelope.allows?(effective, :operations, self())
    refute Envelope.allows?(effective, :invented, :read)

    assert {:ok, ^effective} = effective |> Envelope.to_data() |> Envelope.from_data()

    atom_limit_data = %{"schema_version" => 1, "limits" => %{max_tokens: 12}}
    assert {:ok, %Envelope{limits: %{max_tokens: 12}}} = Envelope.from_data(atom_limit_data)

    assert {:error, {:unknown_authority_limits, ["unknown"]}} =
             Envelope.from_data(%{"schema_version" => 1, "limits" => %{"unknown" => 1}})

    assert {:error, {:invalid_authority_limits, :list}} =
             Envelope.from_data(%{"schema_version" => 1, "limits" => []})

    for {value, shape} <- [
          {%{}, :map},
          {{:bad}, :tuple},
          {"bad", :binary},
          {:bad, :other}
        ] do
      assert {:error, {:invalid_authority_envelope_data, ^shape}} = Envelope.from_data(value)
    end

    for {value, shape} <- [{{:bad}, :tuple}, {"bad", :binary}, {:bad, :other}] do
      assert {:error, {:invalid_authority_envelope, ^shape}} = Envelope.new(value)
    end

    assert_raise ArgumentError, ~r/cannot compose authority/, fn ->
      Envelope.compose!([:not_keyword], %{})
    end
  end

  test "AgentRef transport preserves logical identity and never interns unknown modules" do
    assert AgentRef.schema_version() == 2

    ref = AgentRef.from_id("agent:portable")
    data = AgentRef.to_data(ref)
    assert data["source"] == nil
    assert {:ok, ^ref} = AgentRef.from_data(data)

    assert {:error, {:invalid_agent_ref_id, ""}} =
             AgentRef.from_data(%{"schema_version" => 2, "id" => "", "source" => nil})

    assert {:error, {:unsupported_agent_ref_schema, 1}} =
             AgentRef.from_data(%{"schema_version" => 1})

    missing_module = "Elixir.SpectreReflectiveCoreCoverageTest.UnknownAgentSource"

    assert {:error, {:unknown_agent_ref_source, ^missing_module}} =
             AgentRef.from_data(%{
               "schema_version" => 2,
               "id" => "agent:portable",
               "source" => %{
                 "module" => missing_module,
                 "declared_version" => 1,
                 "stack_digest" => nil
               }
             })

    for {source, shape} <- [
          {%{}, :map},
          {[], :list},
          {"bad", :binary},
          {{:bad}, :tuple},
          {42, :other}
        ] do
      assert {:error, {:invalid_agent_ref_source, ^shape}} =
               AgentRef.from_data(%{
                 "schema_version" => 2,
                 "id" => "agent:portable",
                 "source" => source
               })
    end

    for {value, shape} <- [
          {%{}, :map},
          {[], :list},
          {"bad", :binary},
          {{:bad}, :tuple},
          {42, :other}
        ] do
      assert {:error, {:invalid_agent_ref_data, ^shape}} = AgentRef.from_data(value)
    end

    assert {:error, {:unsupported_agent_ref_schema, 3}} =
             AgentRef.validate(%{ref | schema_version: 3})

    assert {:error, {:invalid_agent_ref_definition, "Elixir.Agent"}} =
             AgentRef.validate(%{ref | definition: "Elixir.Agent"})

    assert {:error, :agent_ref_source_module_missing} =
             AgentRef.validate(%{ref | version: 1})

    assert {:error, :agent_ref_source_version_missing} =
             AgentRef.validate(%{ref | definition: Agent})
  end

  defp definition_fixture do
    canonical = Definition.canonical!(Agent)
    manifest = Manifest.new!(canonical, Envelope.empty(), closure())
    {canonical, manifest}
  end

  defp closure do
    Closure.new!(%{
      stack_ref: "spectre.stack:none",
      package_refs: [],
      contract_refs: [],
      prompt_fragment_digests: [],
      projection_generators: [%{id: "spectre.projection.audit", version: 1}],
      state_schema_ref: "spectre.instance.canonical/1",
      state_codec_ref: "spectre.instance.canonical.codec/1",
      model_profile_refs: [],
      recording_refs: [],
      build_fingerprints: %{"beam:Agent" => @digest_a},
      evaluation_corpus_digest: nil,
      compatibility_mode: :adapted_v1
    })
  end
end
