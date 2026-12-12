defmodule Spectre.Activity.Definition do
  @moduledoc """
  Unified view of compiled and runtime Activity Definitions.

  Both origins are backed by `Spectre.Definition.Canonical`. Runtime input is
  data-only: it may declare closed prompt fragments, exact Flow routes and
  registered operation references, but never callbacks, modules or AST.
  """

  import Spectre.Activity.Definition.Fields,
    only: [
      atomize_known_keys: 2,
      decode_entries: 3,
      duplicate_by: 2,
      exact_keys: 3,
      get: 2,
      get: 3,
      required: 2,
      same_name?: 2,
      shape: 1
    ]

  alias Spectre.Activity.{Applicability, PromptBudget}
  alias Spectre.Activity.Definition.{Components, Prompts, Routing}
  alias Spectre.Canonical.Value
  alias Spectre.Definition
  alias Spectre.Definition.Canonical
  alias Spectre.Definition.Component
  alias Spectre.Definition.Ref
  alias Spectre.Execution.Program
  alias Spectre.Input
  alias Spectre.Prompt.Fragment

  @runtime_fields [
    :id,
    :declared_version,
    :version,
    :publisher_ref,
    :description,
    :metadata,
    :applicability,
    :flows,
    :works,
    :prompt_fragments,
    :operation_refs,
    :prompt_budget
  ]

  @enforce_keys [:canonical, :ref]
  defstruct [:canonical, :ref]

  @type t :: %__MODULE__{canonical: Canonical.t(), ref: Ref.t()}

  @doc "Lowers a compiled Activity module into the unified Definition view."
  @spec from_compiled(module() | Definition.t(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def from_compiled(source, opts \\ []) do
    with {:ok, canonical} <- Canonical.lower(source, opts), do: from_canonical(canonical)
  end

  @doc "Builds a strictly declarative runtime Activity."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_list(attrs) do
    if Keyword.keyword?(attrs),
      do: attrs |> Map.new() |> new(),
      else: {:error, {:invalid_runtime_activity_mount, :list}}
  end

  def new(attrs) when is_map(attrs) and not is_struct(attrs) do
    attrs = atomize_known_keys(attrs, @runtime_fields)

    with :ok <- exact_keys(attrs, @runtime_fields, :unknown_runtime_activity_mount_fields),
         {:ok, id} <- required(attrs, :id),
         {:ok, version} <- declared_version(attrs),
         {:ok, publisher_ref} <- publisher_ref(attrs),
         {:ok, description} <- description(attrs),
         {:ok, metadata} <- metadata(attrs),
         {:ok, applicability} <-
           attrs |> Map.get(:applicability, %{}) |> Applicability.new(),
         {:ok, fragments} <-
           Prompts.runtime_fragments(Map.get(attrs, :prompt_fragments, []), publisher_ref),
         {:ok, budget} <- Prompts.runtime_budget(fragments, Map.get(attrs, :prompt_budget, 512)),
         {:ok, programs} <- runtime_programs(Map.get(attrs, :works, [])),
         :ok <- validate_runtime_profile_pinning(:runtime, programs),
         :ok <- validate_program_prompt_refs(programs, fragments),
         {:ok, authored_operation_refs} <-
           normalize_operation_refs(Map.get(attrs, :operation_refs, [])),
         {:ok, operation_refs} <- merge_program_operation_refs(authored_operation_refs, programs),
         {:ok, rules} <-
           Routing.runtime_flows(Map.get(attrs, :flows, []), fragments, operation_refs, programs),
         :ok <- Routing.unique_selectors(rules),
         {:ok, components} <-
           Components.build(%{
             id: id,
             version: version,
             publisher_ref: publisher_ref,
             description: description,
             metadata: metadata,
             applicability: applicability,
             fragments: fragments,
             budget: budget,
             programs: programs,
             operation_refs: operation_refs,
             rules: rules
           }),
         {:ok, canonical} <-
           Canonical.new(
             kind: :activity_mount,
             id: id,
             declared_version: version,
             origin: :runtime,
             components: components
           ) do
      from_canonical(canonical)
    end
  end

  def new(value), do: {:error, {:invalid_runtime_activity_mount, shape(value)}}

  @doc "Alias that makes runtime construction explicit at call sites."
  @spec runtime(map() | keyword()) :: {:ok, t()} | {:error, term()}
  def runtime(attrs), do: new(attrs)

  @doc "Builds a runtime Activity or raises with its stable validation reason."
  @spec new!(map() | keyword()) :: t()
  def new!(attrs) do
    case new(attrs) do
      {:ok, definition} -> definition
      {:error, reason} -> raise ArgumentError, "invalid runtime Activity: #{inspect(reason)}"
    end
  end

  @doc "Validates and wraps an existing canonical Activity Definition."
  @spec from_canonical(Canonical.t()) :: {:ok, t()} | {:error, term()}
  def from_canonical(%Canonical{} = canonical) do
    with {:ok, canonical} <- Components.validate(canonical),
         {:ok, _applicability} <- canonical_applicability(canonical),
         {:ok, fragments} <- Prompts.canonical_fragments(canonical),
         {:ok, _budget} <- Prompts.canonical_budget(canonical, fragments),
         {:ok, programs} <- canonical_programs(canonical),
         :ok <- validate_runtime_profile_pinning(canonical.origin, programs),
         :ok <- validate_program_prompt_refs(programs, fragments),
         {:ok, operation_refs} <- canonical_operation_refs(canonical),
         :ok <- validate_program_operation_refs(programs, operation_refs),
         {:ok, rules} <- canonical_routes(canonical),
         :ok <-
           Routing.validate_handlers(rules, fragments, operation_refs, programs, canonical.origin),
         :ok <- Routing.unique_selectors(rules) do
      {:ok, %__MODULE__{canonical: canonical, ref: Canonical.ref(canonical)}}
    else
      {:error, _reason} = error -> error
    end
  end

  def from_canonical(value), do: {:error, {:invalid_canonical_activity_mount, shape(value)}}

  @doc "Returns the shared canonical Definition envelope."
  @spec canonical(t()) :: Canonical.t()
  def canonical(%__MODULE__{canonical: canonical}), do: canonical

  @doc "Returns the content-addressed exact Definition Ref."
  @spec ref(t()) :: Ref.t()
  def ref(%__MODULE__{ref: ref}), do: ref

  @doc "Returns whether the Definition was compiled or supplied as runtime data."
  @spec origin(t()) :: :compiled | :runtime
  def origin(%__MODULE__{canonical: canonical}), do: canonical.origin

  @doc "Returns normalized structured applicability."
  @spec applicability(t()) :: Applicability.t()
  def applicability(%__MODULE__{canonical: canonical}) do
    {:ok, applicability} = canonical_applicability(canonical)
    applicability
  end

  @doc "Returns canonical routing rules."
  @spec routes(t()) :: [map()]
  def routes(%__MODULE__{canonical: canonical}) do
    {:ok, routes} = canonical_routes(canonical)
    routes
  end

  @doc "Returns canonical closed prompt fragments."
  @spec prompt_fragments(t()) :: [Fragment.t()]
  def prompt_fragments(%__MODULE__{canonical: canonical}) do
    {:ok, fragments} = Prompts.canonical_fragments(canonical)
    fragments
  end

  @doc "Returns the Definition's immutable prompt budget."
  @spec prompt_budget(t()) :: PromptBudget.t()
  def prompt_budget(%__MODULE__{canonical: canonical}) do
    {:ok, fragments} = Prompts.canonical_fragments(canonical)
    {:ok, budget} = Prompts.canonical_budget(canonical, fragments)
    budget
  end

  @doc "Returns the registered operation identifiers requested by the Activity."
  @spec operation_refs(t()) :: [term()]
  def operation_refs(%__MODULE__{canonical: canonical}) do
    {:ok, refs} = canonical_operation_refs(canonical)
    refs
  end

  @doc "Returns the immutable data-driven Work programs declared by the Activity."
  @spec works(t()) :: [Program.t()]
  def works(%__MODULE__{canonical: canonical}) do
    {:ok, programs} = canonical_programs(canonical)
    programs
  end

  @doc "Fetches one data-driven Work by stable id."
  @spec work(t(), term()) :: {:ok, Program.t()} | {:error, term()}
  def work(%__MODULE__{} = definition, id) do
    case Enum.find(works(definition), &same_name?(&1.id, id)) do
      %Program{} = program -> {:ok, program}
      nil -> {:error, {:unknown_activity_mount_work, id}}
    end
  end

  @doc "Returns origin-neutral semantic IR for equivalence and fixtures."
  @spec semantic_ir(t()) :: map()
  def semantic_ir(%__MODULE__{} = definition) do
    canonical = definition.canonical

    base = %{
      schema_version: 1,
      id: canonical.id,
      declared_version: canonical.declared_version,
      applicability: definition |> applicability() |> Applicability.to_data(),
      routes: definition |> routes() |> Enum.map(&semantic_route/1),
      prompt_fragments: definition |> prompt_fragments() |> Enum.map(&semantic_fragment/1),
      prompt_budget: definition |> prompt_budget() |> PromptBudget.to_data(),
      operation_refs: operation_refs(definition)
    }

    case works(definition) do
      [] ->
        base

      programs ->
        Map.merge(base, %{schema_version: 2, works: Enum.map(programs, &Program.to_data/1)})
    end
  end

  @doc "Returns true when compiled and runtime sources declare equal behavior."
  @spec equivalent?(t(), t()) :: boolean()
  def equivalent?(%__MODULE__{} = left, %__MODULE__{} = right),
    do: semantic_ir(left) == semantic_ir(right)

  @doc "Routes an input inside one Activity and fails closed on ambiguity."
  @spec route(t(), Input.t() | String.t() | map() | term()) ::
          {:ok, map()} | {:error, term()}
  def route(%__MODULE__{} = definition, input) do
    with {:ok, input} <- normalize_input(input) do
      matches = Enum.filter(routes(definition), &route_matches?(&1, input))

      case matches do
        [rule] -> {:ok, rule}
        [] -> {:error, :activity_mount_route_not_found}
        rules -> {:error, {:ambiguous_activity_mount_route, Enum.map(rules, &get(&1, :label))}}
      end
    end
  end

  @doc "Runs positive/negative applicability examples as an anti-hijack corpus."
  @spec anti_hijack(t()) :: {:ok, map()} | {:error, term()}
  def anti_hijack(%__MODULE__{} = definition) do
    applicability = applicability(definition)

    positive_failures =
      Enum.reject(applicability.positive, &match?({:ok, _rule}, route(definition, &1)))

    negative_failures =
      Enum.filter(applicability.negative, &negative_example_matches?(definition, &1))

    if positive_failures == [] and negative_failures == [] do
      {:ok,
       %{
         schema_version: 1,
         positive: length(applicability.positive),
         negative: length(applicability.negative),
         definition_ref: Ref.to_string(definition.ref)
       }}
    else
      {:error,
       {:activity_mount_anti_hijack_failed,
        %{positive_unmatched: positive_failures, negative_matched: negative_failures}}}
    end
  end

  @spec runtime_programs(term()) :: {:ok, [Program.t()]} | {:error, term()}
  defp runtime_programs(programs) when is_list(programs) do
    programs
    |> decode_entries(&Program.new/1, :invalid_runtime_work)
    |> unique_programs()
  end

  defp runtime_programs(value), do: {:error, {:invalid_runtime_works, shape(value)}}

  @spec unique_programs({:ok, [Program.t()]} | {:error, term()}) ::
          {:ok, [Program.t()]} | {:error, term()}
  defp unique_programs({:error, _reason} = error), do: error

  defp unique_programs({:ok, programs}) do
    case duplicate_by(programs, & &1.id) do
      nil -> {:ok, Enum.sort_by(programs, & &1.id)}
      id -> {:error, {:duplicate_runtime_work, id}}
    end
  end

  @spec validate_runtime_profile_pinning(:compiled | :runtime, [Program.t()]) ::
          :ok | {:error, term()}
  defp validate_runtime_profile_pinning(:compiled, _programs), do: :ok

  defp validate_runtime_profile_pinning(:runtime, programs) do
    Enum.reduce_while(programs, :ok, fn program, :ok ->
      case Program.validate_profile_pinning(program) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @spec merge_program_operation_refs([term()], [Program.t()]) ::
          {:ok, [term()]} | {:error, term()}
  defp merge_program_operation_refs(authored, programs) do
    refs = Enum.flat_map(programs, &Program.operation_refs/1)

    merged =
      Enum.reduce(refs, authored, fn ref, acc ->
        if Enum.any?(acc, &same_name?(&1, ref)), do: acc, else: [ref | acc]
      end)

    normalize_operation_refs(merged)
  end

  @spec validate_program_prompt_refs([Program.t()], [Fragment.t()]) ::
          :ok | {:error, term()}
  defp validate_program_prompt_refs(programs, fragments) do
    prompt_ids = Enum.map(fragments, & &1.id)

    Enum.reduce_while(programs, :ok, fn program, :ok ->
      case missing_program_ref(Program.prompt_refs(program), prompt_ids) do
        nil -> {:cont, :ok}
        ref -> {:halt, {:error, {:unknown_execution_prompt_ref, program.id, ref}}}
      end
    end)
  end

  @spec validate_program_operation_refs([Program.t()], [term()]) ::
          :ok | {:error, term()}
  defp validate_program_operation_refs(programs, operation_refs) do
    Enum.reduce_while(programs, :ok, fn program, :ok ->
      case missing_program_ref(Program.operation_refs(program), operation_refs) do
        nil -> {:cont, :ok}
        ref -> {:halt, {:error, {:undeclared_execution_operation_ref, program.id, ref}}}
      end
    end)
  end

  @spec missing_program_ref([term()], [term()]) :: term() | nil
  defp missing_program_ref(refs, declared) do
    Enum.find(refs, fn ref -> not Enum.any?(declared, &same_name?(&1, ref)) end)
  end

  @spec normalize_operation_refs(term()) :: {:ok, [term()]} | {:error, term()}
  defp normalize_operation_refs(refs) when is_list(refs) do
    refs
    |> Enum.reduce_while({:ok, %{}}, fn ref, {:ok, unique} ->
      case add_operation_ref(unique, ref) do
        {:ok, unique} -> {:cont, {:ok, unique}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, unique} -> {:ok, unique |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))}
      {:error, _reason} = error -> error
    end
  end

  defp normalize_operation_refs(value),
    do: {:error, {:invalid_runtime_operation_refs, shape(value)}}

  @spec add_operation_ref(map(), term()) :: {:ok, map()} | {:error, term()}
  defp add_operation_ref(unique, ref) do
    with true <- valid_ref?(ref),
         {:ok, encoded} <- Value.encode(ref) do
      {:ok, Map.put(unique, encoded, ref)}
    else
      false -> {:error, {:invalid_runtime_operation_ref, ref}}
      {:error, reason} -> {:error, {:invalid_runtime_operation_ref, reason}}
    end
  end

  @spec valid_ref?(term()) :: boolean()
  defp valid_ref?(value),
    do: (is_atom(value) and not is_nil(value)) or (is_binary(value) and value != "")

  @spec canonical_applicability(Canonical.t()) ::
          {:ok, Applicability.t()} | {:error, term()}
  defp canonical_applicability(canonical) do
    with {:ok, payload} <- Components.payload(canonical, :applicability),
         declared when is_map(declared) <- get(payload, :declared, %{}) do
      Applicability.new(declared)
    else
      {:error, _reason} = error -> error
      value -> {:error, {:invalid_canonical_activity_mount_applicability, value}}
    end
  end

  @spec canonical_programs(Canonical.t()) :: {:ok, [Program.t()]} | {:error, term()}
  defp canonical_programs(%Canonical{} = canonical) do
    case Canonical.fetch_component(canonical, :execution) do
      {:ok, %Component{} = component} -> canonical_program_component(component)
      {:error, {:unknown_definition_component, :execution}} -> {:ok, []}
    end
  end

  @spec canonical_program_component(Component.t()) ::
          {:ok, [Program.t()]} | {:error, term()}
  defp canonical_program_component(%Component{} = component) do
    with :ok <- Components.validate_execution(component),
         {:ok, programs} <- decode_canonical_programs(get(component.payload, :programs)) do
      unique_programs({:ok, programs})
    end
  end

  @spec decode_canonical_programs([term()]) :: {:ok, [Program.t()]} | {:error, term()}
  defp decode_canonical_programs(programs) do
    decode_entries(programs, &Program.from_data/1, :invalid_canonical_activity_mount_work)
  end

  @spec canonical_operation_refs(Canonical.t()) :: {:ok, [term()]} | {:error, term()}
  defp canonical_operation_refs(canonical) do
    with {:ok, payload} <- Components.payload(canonical, :requirements),
         requested when is_list(requested) <- get(payload, :requested, []),
         :ok <- validate_canonical_entries(requested, :requirement) do
      requested
      |> Enum.filter(&(get(&1, :kind) in [:operation, "operation"]))
      |> Enum.map(&get(&1, :name))
      |> normalize_operation_refs()
    else
      {:error, _reason} = error -> error
      value -> {:error, {:invalid_canonical_activity_mount_requirements, value}}
    end
  end

  @spec canonical_routes(Canonical.t()) :: {:ok, [map()]} | {:error, term()}
  defp canonical_routes(canonical) do
    with {:ok, payload} <- Components.payload(canonical, :routing),
         routes when is_list(routes) <- get(payload, :rules, []),
         :ok <- validate_canonical_entries(routes, :route) do
      {:ok, routes}
    else
      {:error, _reason} = error -> error
      value -> {:error, {:invalid_canonical_activity_mount_routing, value}}
    end
  end

  @spec validate_canonical_entries([term()], :requirement | :route) :: :ok | {:error, term()}
  defp validate_canonical_entries(entries, type) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn
      {entry, _index}, :ok when is_map(entry) ->
        {:cont, :ok}

      {entry, index}, :ok ->
        {:halt, {:error, {canonical_entry_error(type), index, shape(entry)}}}
    end)
  end

  defp canonical_entry_error(:requirement), do: :invalid_canonical_activity_mount_requirement
  defp canonical_entry_error(:route), do: :invalid_canonical_activity_mount_route

  @spec semantic_route(map()) :: map()
  defp semantic_route(rule) do
    %{
      label: get(rule, :label),
      flow_path: get(rule, :flow_path, []),
      checks: get(rule, :checks, []),
      regex: get(rule, :regex, []),
      bag: get(rule, :bag, []),
      jaro: get(rule, :jaro, []),
      embedding: get(rule, :embedding, []),
      handler: semantic_handler(get(rule, :handler, %{}))
    }
  end

  @spec semantic_handler(map()) :: map()
  defp semantic_handler(handler) do
    case get(handler, :kind) do
      :operation ->
        %{
          kind: :operation,
          operation_ref: get(handler, :operation_ref),
          input: get(handler, :input, :input)
        }

      :reply ->
        %{kind: :reply, prompt: get(handler, :prompt)}

      :work ->
        %{
          kind: :work,
          work_ref: get(handler, :work_ref),
          input: get(handler, :input, :input)
        }

      kind ->
        %{kind: kind}
    end
  end

  @spec semantic_fragment(Fragment.t()) :: map()
  defp semantic_fragment(fragment) do
    fragment
    |> Fragment.canonical_data()
    |> Map.drop([:source, :provenance])
  end

  @spec route_matches?(map(), Input.t()) :: boolean()
  defp route_matches?(rule, input) do
    checks = get(rule, :checks, [])
    checks != [] and Enum.all?(checks, &check_matches?(&1, input))
  end

  @spec check_matches?(term(), Input.t()) :: boolean()
  defp check_matches?({field, expected}, input) when field in [:text, "text"],
    do: input.text == expected

  defp check_matches?([field, expected], input) when field in [:text, "text"],
    do: input.text == expected

  defp check_matches?(_check, _input), do: false

  @spec negative_example_matches?(t(), String.t()) :: boolean()
  defp negative_example_matches?(definition, example) do
    case route(definition, example) do
      {:ok, _rule} -> true
      {:error, {:ambiguous_activity_mount_route, _labels}} -> true
      {:error, _reason} -> false
    end
  end

  @spec normalize_input(term()) :: {:ok, Input.t()} | {:error, term()}
  defp normalize_input(input) do
    {:ok, Input.new(input)}
  rescue
    _error in [ArgumentError, Protocol.UndefinedError] ->
      {:error, {:invalid_activity_mount_input, shape(input)}}
  end

  @spec declared_version(map()) :: {:ok, pos_integer()} | {:error, term()}
  defp declared_version(attrs) do
    version = Map.get(attrs, :declared_version, Map.get(attrs, :version, 1))

    if is_integer(version) and version > 0,
      do: {:ok, version},
      else: {:error, {:invalid_runtime_activity_mount_version, version}}
  end

  @spec publisher_ref(map()) :: {:ok, String.t()} | {:error, term()}
  defp publisher_ref(attrs) do
    case Map.get(attrs, :publisher_ref) do
      value when is_binary(value) and value != "" -> {:ok, value}
      value -> {:error, {:invalid_runtime_activity_mount_publisher_ref, value}}
    end
  end

  @spec description(map()) :: {:ok, String.t() | nil} | {:error, term()}
  defp description(attrs) do
    case Map.get(attrs, :description) do
      value when is_nil(value) or is_binary(value) -> {:ok, value}
      value -> {:error, {:invalid_runtime_activity_mount_description, value}}
    end
  end

  @spec metadata(map()) :: {:ok, map()} | {:error, term()}
  defp metadata(attrs) do
    value = Map.get(attrs, :metadata, %{})

    with true <- is_map(value) and not is_struct(value),
         :ok <- Value.validate(value) do
      {:ok, value}
    else
      false -> {:error, {:invalid_runtime_activity_mount_metadata, shape(value)}}
      {:error, reason} -> {:error, {:nonportable_runtime_activity_mount_metadata, reason}}
    end
  end
end
