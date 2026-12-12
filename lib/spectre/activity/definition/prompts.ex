defmodule Spectre.Activity.Definition.Prompts do
  @moduledoc false

  import Spectre.Activity.Definition.Fields,
    only: [
      atomize_known_keys: 2,
      decode_entries: 3,
      duplicate_by: 2,
      exact_keys: 3,
      get: 2,
      get: 3,
      shape: 1
    ]

  alias Spectre.Activity.Definition.Components
  alias Spectre.Activity.PromptBudget
  alias Spectre.Definition.Canonical
  alias Spectre.Prompt.Fragment

  @fragment_fields [
    :schema_version,
    :id,
    :content,
    :scope,
    :target,
    :position,
    :source,
    :trust,
    :placeholders,
    :provenance,
    :visibility,
    :requested_priority,
    :granted_priority,
    :budget_class,
    :token_cap,
    :condition_ref
  ]

  @runtime_fragment_governance [
    scope: :activity_mount,
    target: :task,
    position: :end,
    trust: :instruction,
    granted_priority: :normal
  ]

  @spec runtime_fragments(term(), String.t()) ::
          {:ok, [Fragment.t()]} | {:error, term()}
  def runtime_fragments(fragments, publisher_ref) when is_list(fragments) do
    fragments
    |> decode_entries(&runtime_fragment(&1, publisher_ref), :invalid_runtime_prompt_fragment)
    |> unique_fragments()
  end

  def runtime_fragments(value, _publisher_ref),
    do: {:error, {:invalid_runtime_prompt_fragments, shape(value)}}

  @spec runtime_fragment(term(), String.t()) :: {:ok, Fragment.t()} | {:error, term()}
  defp runtime_fragment(%Fragment{} = fragment, publisher_ref),
    do: fragment |> Fragment.canonical_data() |> runtime_fragment(publisher_ref)

  defp runtime_fragment(fragment, publisher_ref)
       when is_map(fragment) and not is_struct(fragment) do
    attrs = atomize_known_keys(fragment, @fragment_fields)

    with :ok <- exact_keys(attrs, @fragment_fields, :unknown_runtime_prompt_fragment_fields),
         {:ok, content} <- closed_content(Map.get(attrs, :content)),
         {:ok, closed, observed_placeholders} <- Fragment.close_template(content),
         attrs <-
           attrs
           |> Map.put(:content, closed)
           |> Map.put(:scope, :activity_mount)
           |> Map.put(:target, :task)
           |> Map.put(:position, :end)
           |> Map.put(:source, %{kind: :runtime_authored, publisher_ref: publisher_ref})
           |> Map.put(:trust, :instruction)
           |> Map.put(:placeholders, observed_placeholders)
           |> Map.put(:provenance, %{publisher_ref: publisher_ref})
           |> Map.put(:granted_priority, :normal),
         {:ok, attrs} <- normalize_fragment_enums(attrs) do
      Fragment.canonical(attrs)
    end
  end

  defp runtime_fragment(value, _publisher_ref),
    do: {:error, {:invalid_runtime_prompt_fragment, shape(value)}}

  @spec closed_content(term()) :: {:ok, String.t()} | {:error, term()}
  defp closed_content(content) when is_binary(content), do: {:ok, content}
  defp closed_content(_content), do: {:error, :runtime_prompt_fragment_requires_closed_content}

  @spec normalize_fragment_enums(map()) :: {:ok, map()} | {:error, term()}
  defp normalize_fragment_enums(attrs) do
    fields = [
      target: [:instructions, :context, :task],
      position: [:start, :end, :replace],
      trust: [:instruction, :data],
      visibility: [:private, :agent, :operator, :public],
      requested_priority: [:low, :normal, :high],
      granted_priority: [:low, :normal, :high],
      budget_class: [:small, :standard, :large]
    ]

    Enum.reduce_while(fields, {:ok, attrs}, fn {field, allowed}, {:ok, normalized} ->
      case normalize_enum(Map.get(normalized, field), allowed) do
        {:ok, nil} -> {:cont, {:ok, normalized}}
        {:ok, value} -> {:cont, {:ok, Map.put(normalized, field, value)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @spec runtime_budget([Fragment.t()], term()) :: {:ok, PromptBudget.t()} | {:error, term()}
  def runtime_budget(fragments, cap) when is_integer(cap) do
    PromptBudget.new(fragments, token_cap: cap, require_fragment_caps?: true)
  end

  def runtime_budget(fragments, cap) when is_map(cap) do
    token_cap = get(cap, :token_cap)
    reserved = get(cap, :reserved_tokens, 0)

    PromptBudget.new(fragments,
      token_cap: token_cap,
      reserved_tokens: reserved,
      require_fragment_caps?: true
    )
  end

  def runtime_budget(_fragments, value),
    do: {:error, {:invalid_runtime_activity_mount_prompt_budget, value}}

  @spec unique_fragments({:ok, [Fragment.t()]} | {:error, term()}) ::
          {:ok, [Fragment.t()]} | {:error, term()}
  defp unique_fragments({:error, _reason} = error), do: error

  defp unique_fragments({:ok, fragments}) do
    case duplicate_by(fragments, & &1.id) do
      nil -> {:ok, fragments}
      id -> {:error, {:duplicate_runtime_prompt_fragment, id}}
    end
  end

  @spec canonical_fragments(Canonical.t()) :: {:ok, [Fragment.t()]} | {:error, term()}
  def canonical_fragments(canonical) do
    with {:ok, payload} <- Components.payload(canonical, :prompt_fragments),
         fragments when is_list(fragments) <- get(payload, :fragments, []),
         {:ok, fragments} <- restore_fragments(fragments),
         :ok <- validate_runtime_fragment_governance(canonical, fragments) do
      {:ok, fragments}
    else
      {:error, _reason} = error -> error
      value -> {:error, {:invalid_canonical_activity_mount_prompt_fragments, value}}
    end
  end

  @spec validate_runtime_fragment_governance(Canonical.t(), [Fragment.t()]) ::
          :ok | {:error, term()}
  defp validate_runtime_fragment_governance(%Canonical{origin: :compiled}, _fragments), do: :ok

  defp validate_runtime_fragment_governance(%Canonical{origin: :runtime} = canonical, fragments) do
    with {:ok, publisher_ref} <- canonical_runtime_publisher_ref(canonical) do
      expected =
        @runtime_fragment_governance ++
          [
            source: %{kind: :runtime_authored, publisher_ref: publisher_ref},
            provenance: %{publisher_ref: publisher_ref}
          ]

      validate_runtime_fragment_values(fragments, expected)
    end
  end

  @spec validate_runtime_fragment_values([Fragment.t()], keyword()) ::
          :ok | {:error, term()}
  defp validate_runtime_fragment_values(fragments, expected) do
    fragments
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {fragment, index}, :ok ->
      violations =
        expected
        |> Enum.reject(fn {field, expected} -> Map.fetch!(fragment, field) == expected end)
        |> Map.new(fn {field, _expected} -> {field, Map.fetch!(fragment, field)} end)

      if violations == %{},
        do: {:cont, :ok},
        else:
          {:halt,
           {:error, {:runtime_activity_mount_prompt_governance_violation, index, violations}}}
    end)
  end

  @spec canonical_runtime_publisher_ref(Canonical.t()) ::
          {:ok, String.t()} | {:error, term()}
  defp canonical_runtime_publisher_ref(canonical) do
    with {:ok, identity} <- Components.payload(canonical, :identity),
         owner when is_map(owner) <- get(identity, :owner_ref, %{}),
         publisher_ref when is_binary(publisher_ref) and publisher_ref != "" <-
           get(owner, :publisher_ref) do
      {:ok, publisher_ref}
    else
      {:error, _reason} = error -> error
      value -> {:error, {:invalid_runtime_activity_mount_publisher_ref, value}}
    end
  end

  @spec restore_fragments([map()]) :: {:ok, [Fragment.t()]} | {:error, term()}
  defp restore_fragments(fragments) do
    decode_entries(
      fragments,
      &fragment_from_data/1,
      :invalid_canonical_activity_mount_prompt_fragment
    )
  end

  @spec fragment_from_data(term()) :: {:ok, Fragment.t()} | {:error, term()}
  defp fragment_from_data(data) when is_map(data) do
    data
    |> atomize_known_keys(@fragment_fields ++ [:digest])
    |> Map.take(@fragment_fields)
    |> normalize_fragment_enums()
    |> case do
      {:ok, attrs} -> Fragment.canonical(attrs)
      {:error, _reason} = error -> error
    end
  end

  defp fragment_from_data(value), do: {:error, {:invalid_prompt_fragment_data, shape(value)}}

  @spec canonical_budget(Canonical.t(), [Fragment.t()]) ::
          {:ok, PromptBudget.t()} | {:error, term()}
  def canonical_budget(canonical, fragments) do
    with {:ok, payload} <- Components.payload(canonical, :prompt_fragments) do
      case get(payload, :budget) do
        nil when canonical.origin == :compiled -> PromptBudget.new(fragments)
        nil -> {:error, :runtime_activity_mount_missing_prompt_budget}
        budget -> verify_canonical_budget(canonical.origin, fragments, budget)
      end
    end
  end

  @spec verify_canonical_budget(:compiled | :runtime, [Fragment.t()], term()) ::
          {:ok, PromptBudget.t()} | {:error, term()}
  defp verify_canonical_budget(origin, fragments, budget) do
    with {:ok, declared} <- PromptBudget.from_data(budget),
         {:ok, derived} <-
           PromptBudget.new(fragments,
             token_cap: declared.token_cap,
             reserved_tokens: declared.reserved_tokens,
             require_fragment_caps?: origin == :runtime
           ),
         :ok <- exact_canonical_budget(declared, derived) do
      {:ok, derived}
    end
  end

  @spec exact_canonical_budget(PromptBudget.t(), PromptBudget.t()) :: :ok | {:error, term()}
  defp exact_canonical_budget(budget, budget), do: :ok

  defp exact_canonical_budget(declared, derived) do
    {:error,
     {:canonical_activity_mount_prompt_budget_mismatch, PromptBudget.to_data(declared),
      PromptBudget.to_data(derived)}}
  end

  @spec normalize_enum(term(), [atom()]) :: {:ok, atom() | nil} | {:error, term()}
  defp normalize_enum(nil, _allowed), do: {:ok, nil}

  defp normalize_enum(value, allowed) when is_atom(value) do
    if value in allowed,
      do: {:ok, value},
      else: {:error, {:invalid_runtime_activity_mount_enum, value, allowed}}
  end

  defp normalize_enum(value, allowed) when is_binary(value) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> {:error, {:invalid_runtime_activity_mount_enum, value, allowed}}
      normalized -> {:ok, normalized}
    end
  end

  defp normalize_enum(value, allowed),
    do: {:error, {:invalid_runtime_activity_mount_enum, value, allowed}}
end
