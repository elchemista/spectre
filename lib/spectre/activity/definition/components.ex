defmodule Spectre.Activity.Definition.Components do
  @moduledoc false

  import Spectre.Activity.Definition.Fields,
    only: [exact_named_keys?: 2, get: 2, get: 3, reverse_result: 1, shape: 1]

  alias Spectre.Activity.{Applicability, PromptBudget}
  alias Spectre.Definition.{Canonical, Component}
  alias Spectre.Execution.Program
  alias Spectre.Prompt.Fragment

  @component_specs [
    {:identity, "spectre.definition.identity/1", :must_understand},
    {:metadata, "spectre.definition.metadata/1", :descriptive},
    {:applicability, "spectre.definition.applicability/1", :must_understand},
    {:routing, "spectre.definition.routing/1", :must_understand},
    {:policies, "spectre.definition.policies/1", :must_understand},
    {:prompt_fragments, "spectre.prompt.fragments/1", :must_understand},
    {:requirements, "spectre.definition.requirements/1", :must_understand},
    {:activity_mounts, "spectre.definition.activity_mounts/1", :must_understand},
    {:compiled_runtime, "spectre.definition.compiled-runtime/1", :must_understand},
    {:projection, "spectre.definition.projection/1", :advisory}
  ]

  @execution_component {:execution, "spectre.definition.execution/1", :must_understand}
  @execution_schema_ref elem(@execution_component, 1)
  @execution_criticality elem(@execution_component, 2)

  @spec build(map()) :: {:ok, [Component.t()]} | {:error, term()}
  def build(data) do
    labels = Enum.map(data.rules, &get(&1, :label))
    flow_paths = data.rules |> Enum.map(&get(&1, :flow_path, [])) |> Enum.uniq()

    payloads = %{
      identity: %{
        owner_ref: %{kind: :runtime_publisher, publisher_ref: data.publisher_ref},
        source_kind: :activity_mount,
        source_schema_version: data.version
      },
      metadata: %{description: data.description, authored: data.metadata},
      applicability: %{
        declared: Applicability.to_data(data.applicability),
        inferred: %{scope: :activity_mount, labels: labels, flow_paths: flow_paths}
      },
      routing: %{router: [], rules: data.rules},
      policies: %{declarations: %{}},
      prompt_fragments: %{
        fragments: Enum.map(data.fragments, &fragment_data/1),
        budget: PromptBudget.to_data(data.budget)
      },
      requirements: %{
        requested:
          Enum.map(data.operation_refs, fn operation ->
            %{kind: :operation, name: operation, mode: :read, opts: []}
          end),
        grants: []
      },
      activity_mounts: %{mounts: []},
      compiled_runtime: %{
        config: [],
        prompt_assets: :closed_runtime_fragments,
        protections: [],
        before_actions: [],
        after_actions: [],
        stack_ref: nil,
        stack_bindings: [],
        extensions: []
      },
      execution: %{
        schema_version: 1,
        programs: Enum.map(data.programs, &Program.to_data/1)
      },
      projection: %{
        generators: runtime_projection_generators(data.programs)
      }
    }

    component_specs(data.programs)
    |> Enum.reduce_while({:ok, []}, fn {type, schema_ref, criticality}, {:ok, components} ->
      case Component.new(
             component_type: type,
             schema_ref: schema_ref,
             criticality: criticality,
             payload: Map.fetch!(payloads, type)
           ) do
        {:ok, component} -> {:cont, {:ok, [component | components]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> reverse_result()
  end

  @spec component_specs([Program.t()]) :: [tuple()]
  defp component_specs([]), do: @component_specs
  defp component_specs(_programs), do: @component_specs ++ [@execution_component]

  @spec runtime_projection_generators([Program.t()]) :: [map()]
  defp runtime_projection_generators(programs) do
    generators = [
      %{id: "spectre.projection.audit", version: 1, contract_ref: "spectre.projection/1"},
      %{
        id: "spectre.projection.routing",
        version: 1,
        contract_ref: "spectre.projection/1"
      }
    ]

    if programs == [] do
      generators
    else
      generators ++
        [
          %{
            id: "spectre.projection.execution",
            version: 1,
            contract_ref: "spectre.projection/1"
          }
        ]
    end
  end

  @spec fragment_data(Fragment.t()) :: map()
  defp fragment_data(fragment) do
    fragment
    |> Fragment.canonical_data()
    |> Map.put(:digest, fragment.digest)
  end

  @spec validate(Canonical.t()) :: {:ok, Canonical.t()} | {:error, term()}
  def validate(%Canonical{} = canonical) do
    with {:ok, canonical} <- canonical |> Map.from_struct() |> Canonical.new(),
         {:ok, canonical} <- canonical |> Canonical.to_data() |> Canonical.from_data(),
         :ok <- require_activity_mount_canonical(canonical),
         :ok <- required_components(canonical),
         :ok <- reject_runtime_code(canonical) do
      {:ok, canonical}
    end
  end

  @spec require_activity_mount_canonical(Canonical.t()) :: :ok | {:error, term()}
  defp require_activity_mount_canonical(%Canonical{kind: :activity_mount}), do: :ok

  defp require_activity_mount_canonical(%Canonical{kind: kind}),
    do: {:error, {:canonical_definition_is_not_activity_mount, kind}}

  @spec required_components(Canonical.t()) :: :ok | {:error, term()}
  defp required_components(canonical) do
    case Enum.find(@component_specs, fn {type, _schema, _criticality} ->
           not match?({:ok, _component}, Canonical.fetch_component(canonical, type))
         end) do
      nil ->
        :ok

      {type, _schema, _criticality} ->
        {:error, {:missing_activity_mount_definition_component, type}}
    end
  end

  @spec reject_runtime_code(Canonical.t()) :: :ok | {:error, term()}
  defp reject_runtime_code(%Canonical{origin: :compiled}), do: :ok

  defp reject_runtime_code(%Canonical{origin: :runtime} = canonical) do
    case code_ref_path(Canonical.to_data(canonical), []) do
      nil -> :ok
      path -> {:error, {:runtime_activity_mount_contains_code_ref, path}}
    end
  end

  @spec code_ref_path(term(), [term()]) :: [term()] | nil
  defp code_ref_path(%{"$spectre_type" => "code_ref"}, path), do: Enum.reverse(path)

  defp code_ref_path(value, path) when is_map(value) do
    Enum.find_value(value, fn {key, item} ->
      code_ref_path(key, [{:key, key} | path]) || code_ref_path(item, [key | path])
    end)
  end

  defp code_ref_path(value, path) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.find_value(fn {item, index} -> code_ref_path(item, [index | path]) end)
  end

  defp code_ref_path(value, path) when is_tuple(value),
    do: value |> Tuple.to_list() |> code_ref_path(path)

  defp code_ref_path(_value, _path), do: nil

  @spec validate_execution(Component.t()) :: :ok | {:error, term()}
  def validate_execution(%Component{schema_ref: schema_ref})
      when schema_ref != @execution_schema_ref,
      do: {:error, {:invalid_activity_mount_execution_schema_ref, schema_ref}}

  def validate_execution(%Component{criticality: criticality})
      when criticality != @execution_criticality,
      do: {:error, {:invalid_activity_mount_execution_criticality, criticality}}

  def validate_execution(%Component{payload: payload})
      when not is_map(payload),
      do: {:error, {:invalid_activity_mount_execution_payload, shape(payload)}}

  def validate_execution(%Component{payload: payload}) do
    cond do
      not exact_named_keys?(payload, [:schema_version, :programs]) ->
        {:error, :unknown_activity_mount_execution_payload_fields}

      get(payload, :schema_version) != 1 ->
        {:error, {:unsupported_activity_mount_execution_schema, get(payload, :schema_version)}}

      not is_list(get(payload, :programs)) ->
        {:error, {:invalid_activity_mount_execution_programs, shape(get(payload, :programs))}}

      true ->
        :ok
    end
  end

  @spec payload(Canonical.t(), atom()) :: {:ok, map()} | {:error, term()}
  def payload(canonical, type) do
    with {:ok, component} <- Canonical.fetch_component(canonical, type),
         true <- is_map(component.payload) do
      {:ok, component.payload}
    else
      false -> {:error, {:invalid_activity_mount_component_payload, type}}
      {:error, _reason} = error -> error
    end
  end
end
