defmodule SpectreReflectiveGovernanceArtifactContractTest.MissingCallbacks do
  @moduledoc false
end

defmodule SpectreReflectiveGovernanceArtifactContractTest do
  use ExUnit.Case, async: true

  alias Spectre.Authority.Envelope
  alias Spectre.Definition.Canonical
  alias Spectre.Definition.Component
  alias Spectre.Definition.Manifest
  alias Spectre.Execution.Closure
  @digest String.duplicate("a", 64)
  test "Manifest is a sealed binding, and every malformed transport boundary fails closed" do
    canonical = canonical("parent", "before")
    manifest = Manifest.new!(canonical, Envelope.empty(), closure())

    assert Manifest.schema_version() == 1
    assert Manifest.contract_version() == 2
    assert :ok = Manifest.verify(manifest, canonical)
    assert {:ok, ^manifest} = Manifest.new(Map.to_list(Map.from_struct(manifest)))
    assert {:ok, encoded} = Manifest.encode(manifest)
    assert {:ok, ^manifest} = Manifest.decode(encoded)

    changed = canonical("parent", "after")

    assert {:error, {:definition_ref_mismatch, _expected, _actual}} =
             Manifest.verify(manifest, changed)

    assert {:error, {:invalid_definition_manifest, :other}} = Manifest.new(:invalid)
    assert {:error, {:invalid_definition_manifest_data, :list}} = Manifest.from_data([])
    assert {:error, {:invalid_definition_manifest_binary, :tuple}} = Manifest.decode({})

    attrs = Map.from_struct(manifest)

    invalid_attrs = [
      {Map.put(attrs, :unknown, true), {:unknown_definition_manifest_fields, [:unknown]}},
      {Map.put(attrs, :schema_version, 9), {:unsupported_definition_manifest_schema, 9}},
      {Map.put(attrs, :contract_version, 9), {:unsupported_definition_manifest_contract, 9}},
      {Map.put(attrs, :definition_ref, nil), {:invalid_manifest_definition_ref, nil}},
      {Map.put(attrs, :authority, %{}), {:invalid_manifest_authority, :map}},
      {Map.put(attrs, :execution_closure, []), {:invalid_manifest_execution_closure, :list}},
      {Map.put(attrs, :component_contracts, []), :incomplete_component_contract_snapshot},
      {Map.put(attrs, :component_contracts, [%{}]), :invalid_component_contract_snapshot},
      {Map.put(attrs, :parent_refs, :invalid), {:invalid_definition_parent_refs, :other}},
      {Map.put(attrs, :publisher_ref, ""), {:invalid_manifest_ref, :publisher_ref, ""}},
      {Map.put(attrs, :provenance_refs, [""]), :invalid_manifest_refs},
      {Map.put(attrs, :receipt_refs, :invalid), {:invalid_manifest_refs, :receipt_refs, :other}}
    ]

    Enum.each(invalid_attrs, fn {mutation, reason} ->
      assert {:error, ^reason} = Manifest.new(mutation)
    end)

    data = Manifest.to_data(manifest)

    assert {:error, {:invalid_component_contract_snapshot, :map}} =
             data |> Map.put("component_contracts", %{}) |> Manifest.from_data()

    assert {:error, :invalid_component_contract_snapshot} =
             data |> Map.put("component_contracts", [%{}]) |> Manifest.from_data()

    assert {:error, {:invalid_component_criticality, "kernel"}} =
             data
             |> put_in(["component_contracts", Access.at(0), "criticality"], "kernel")
             |> Manifest.from_data()

    assert {:error, {:invalid_component_contract_status, "trusted"}} =
             data
             |> put_in(["component_contracts", Access.at(0), "status"], "trusted")
             |> Manifest.from_data()

    assert {:error, {:invalid_definition_parent_refs, :map}} =
             data |> Map.put("parent_refs", %{}) |> Manifest.from_data()
  end

  defp canonical(id, text) do
    Canonical.new!(
      kind: :agent,
      id: id,
      declared_version: 1,
      origin: :runtime,
      components: [
        Component.new!(
          component_type: :metadata,
          schema_ref: "spectre.definition.metadata/1",
          criticality: :descriptive,
          payload: %{"text" => text}
        )
      ]
    )
  end

  defp closure do
    Closure.new!(%{
      stack_ref: "spectre.stack:test",
      package_refs: [],
      contract_refs: [],
      prompt_fragment_digests: [],
      projection_generators: [%{id: "spectre.projection.audit", version: 1}],
      state_schema_ref: "spectre.instance.canonical/4",
      state_codec_ref: "spectre.instance.canonical.codec/4",
      model_profile_refs: [],
      recording_refs: [],
      build_fingerprints: %{"beam:test" => @digest},
      evaluation_corpus_digest: nil,
      compatibility_mode: :native_v2
    })
  end
end
