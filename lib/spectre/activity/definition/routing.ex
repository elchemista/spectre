defmodule Spectre.Activity.Definition.Routing do
  @moduledoc false

  import Spectre.Activity.Definition.Fields,
    only: [
      atomize_known_keys: 2,
      decode_entries: 3,
      exact_keys: 3,
      exact_named_keys?: 2,
      get: 2,
      get: 3,
      required: 2,
      same_name?: 2,
      shape: 1
    ]

  alias Spectre.Canonical.Value
  alias Spectre.Execution.Program
  alias Spectre.Prompt.Fragment

  @spec runtime_flows(term(), [Fragment.t()], [term()], [Program.t()]) ::
          {:ok, [map()]} | {:error, term()}
  def runtime_flows(flows, fragments, operation_refs, programs) when is_list(flows) do
    prompt_ids = Enum.map(fragments, & &1.id)
    work_ids = Enum.map(programs, & &1.id)

    with {:ok, rules} <-
           decode_entries(
             flows,
             &runtime_flow(&1, prompt_ids, operation_refs, work_ids),
             :invalid_runtime_flow
           ) do
      {:ok, Enum.concat(rules)}
    end
  end

  def runtime_flows(value, _fragments, _operation_refs, _programs),
    do: {:error, {:invalid_runtime_flows, shape(value)}}

  @spec runtime_flow(term(), [term()], [term()], [String.t()]) ::
          {:ok, [map()]} | {:error, term()}
  defp runtime_flow(flow, prompt_ids, operation_refs, work_ids) when is_map(flow) do
    flow = atomize_known_keys(flow, [:id, :routes])

    with :ok <- exact_keys(flow, [:id, :routes], :unknown_runtime_flow_fields),
         {:ok, id} <- required(flow, :id),
         routes when is_list(routes) <- Map.get(flow, :routes),
         {:ok, rules} <- runtime_rules(routes, id, prompt_ids, operation_refs, work_ids) do
      {:ok, rules}
    else
      {:error, _reason} = error -> error
      value -> {:error, {:invalid_runtime_flow_routes, shape(value)}}
    end
  end

  defp runtime_flow(value, _prompt_ids, _operation_refs, _work_ids),
    do: {:error, {:invalid_runtime_flow, shape(value)}}

  @spec runtime_rules([term()], term(), [term()], [term()], [String.t()]) ::
          {:ok, [map()]} | {:error, term()}
  defp runtime_rules(routes, flow, prompt_ids, operation_refs, work_ids) do
    decode_entries(
      routes,
      &runtime_rule(&1, flow, prompt_ids, operation_refs, work_ids),
      :invalid_runtime_route
    )
  end

  @spec runtime_rule(term(), term(), [term()], [term()], [String.t()]) ::
          {:ok, map()} | {:error, term()}
  defp runtime_rule(route, flow, prompt_ids, operation_refs, work_ids) when is_map(route) do
    fields = [:label, :match, :check, :handler, :input]
    route = atomize_known_keys(route, fields)

    with :ok <- exact_keys(route, fields, :unknown_runtime_route_fields),
         {:ok, label} <- required(route, :label),
         {:ok, check} <- exact_match(Map.get(route, :match, Map.get(route, :check))),
         {:ok, handler} <-
           runtime_handler(
             Map.get(route, :handler),
             Map.get(route, :input),
             prompt_ids,
             operation_refs,
             work_ids
           ) do
      {:ok,
       %{
         label: label,
         flow: flow,
         flow_path: [flow],
         handler: handler,
         regex: [],
         bag: [],
         jaro: [],
         embedding: [],
         cache: true,
         learn: false,
         checks: [check],
         via: [],
         constraints: [],
         global?: false,
         opts: [],
         prompt_fragment_scopes: []
       }}
    end
  end

  defp runtime_rule(value, _flow, _prompt_ids, _operation_refs, _work_ids),
    do: {:error, {:invalid_runtime_route, shape(value)}}

  @spec exact_match(term()) :: {:ok, {:text, String.t()}} | {:error, term()}
  defp exact_match({kind, text}) when kind in [:exact, :text] and is_binary(text) and text != "",
    do: {:ok, {:text, text}}

  defp exact_match(match) when is_map(match) do
    kind = get(match, :kind)
    value = get(match, :value)

    if kind in [:exact, :text, "exact", "text"] and is_binary(value) and value != "",
      do: {:ok, {:text, value}},
      else: {:error, {:invalid_runtime_exact_match, match}}
  end

  defp exact_match(value), do: {:error, {:invalid_runtime_exact_match, value}}

  @spec runtime_handler(term(), term(), [term()], [term()], [String.t()]) ::
          {:ok, map()} | {:error, term()}
  defp runtime_handler({:operation, operation}, input, _prompt_ids, operation_refs, _work_ids),
    do: operation_handler(operation, input || :input, operation_refs)

  defp runtime_handler(
         {:operation, operation, opts},
         input,
         _prompt_ids,
         operation_refs,
         _work_ids
       )
       when is_list(opts) do
    operation_handler(operation, input || Keyword.get(opts, :input, :input), operation_refs)
  end

  defp runtime_handler({:reply, prompt}, _input, prompt_ids, _operation_refs, _work_ids),
    do: reply_handler(prompt, prompt_ids)

  defp runtime_handler({:work, work}, input, _prompt_ids, _operation_refs, work_ids),
    do: work_handler(work, input || :input, work_ids)

  defp runtime_handler({:work, work, opts}, input, _prompt_ids, _operation_refs, work_ids)
       when is_list(opts),
       do: work_handler(work, input || Keyword.get(opts, :input, :input), work_ids)

  defp runtime_handler(handler, route_input, prompt_ids, operation_refs, work_ids)
       when is_map(handler) do
    kind = get(handler, :kind)

    case kind do
      value when value in [:operation, "operation"] ->
        operation = get(handler, :operation_ref, get(handler, :operation))
        input = route_input || get(handler, :input, :input)
        operation_handler(operation, input, operation_refs)

      value when value in [:reply, "reply"] ->
        reply_handler(get(handler, :prompt), prompt_ids)

      value when value in [:work, "work"] ->
        work = get(handler, :work_ref, get(handler, :work))
        input = route_input || get(handler, :input, :input)
        work_handler(work, input, work_ids)

      _other ->
        {:error, {:unsupported_runtime_activity_mount_handler, kind}}
    end
  end

  defp runtime_handler(value, _input, _prompt_ids, _operation_refs, _work_ids),
    do: {:error, {:unsupported_runtime_activity_mount_handler, value}}

  @spec operation_handler(term(), term(), [term()]) :: {:ok, map()} | {:error, term()}
  defp operation_handler(operation, input, operation_refs) do
    with true <- member?(operation_refs, operation),
         {:ok, input} <- normalize_operation_input(input) do
      {:ok, %{kind: :operation, operation_ref: operation, input: input, opts: []}}
    else
      false -> {:error, {:undeclared_runtime_activity_mount_operation, operation}}
      {:error, _reason} = error -> error
    end
  end

  @spec reply_handler(term(), [term()]) :: {:ok, map()} | {:error, term()}
  defp reply_handler(prompt, prompt_ids) do
    if member?(prompt_ids, prompt),
      do: {:ok, %{kind: :reply, prompt: prompt, opts: []}},
      else: {:error, {:unknown_runtime_activity_mount_prompt, prompt}}
  end

  @spec work_handler(term(), term(), [String.t()]) :: {:ok, map()} | {:error, term()}
  defp work_handler(work, input, work_ids) do
    with {:ok, work_ref} <- stable_runtime_name(work, :work_ref),
         true <- work_ref in work_ids,
         {:ok, input} <- normalize_operation_input(input) do
      {:ok, %{kind: :work, work_ref: work_ref, input: input, opts: []}}
    else
      false -> {:error, {:unknown_runtime_activity_mount_work, work}}
      {:error, _reason} = error -> error
    end
  end

  @spec stable_runtime_name(term(), atom()) :: {:ok, String.t()} | {:error, term()}
  defp stable_runtime_name(value, field) when is_atom(value) and not is_nil(value) do
    name = Atom.to_string(value)

    if String.starts_with?(name, "Elixir."),
      do: {:error, {:runtime_activity_mount_code_reference_forbidden, field}},
      else: {:ok, name}
  end

  defp stable_runtime_name(value, _field) when is_binary(value) and value != "",
    do: {:ok, value}

  defp stable_runtime_name(value, field),
    do: {:error, {:invalid_runtime_activity_mount_name, field, value}}

  @spec normalize_operation_input(term()) :: {:ok, term()} | {:error, term()}
  defp normalize_operation_input(value) when value in [:text, "text"], do: {:ok, :text}
  defp normalize_operation_input(value) when value in [:input, "input"], do: {:ok, :input}

  defp normalize_operation_input({:fixed, value}) do
    case Value.validate(value) do
      :ok -> {:ok, {:fixed, value}}
      {:error, reason} -> {:error, {:nonportable_runtime_operation_input, reason}}
    end
  end

  defp normalize_operation_input(%{"kind" => "fixed", "value" => value}),
    do: normalize_operation_input({:fixed, value})

  defp normalize_operation_input(%{kind: :fixed, value: value}),
    do: normalize_operation_input({:fixed, value})

  defp normalize_operation_input(value),
    do: {:error, {:invalid_runtime_operation_input, value}}

  @spec validate_handlers(
          [map()],
          [Fragment.t()],
          [term()],
          [Program.t()],
          :compiled | :runtime
        ) ::
          :ok | {:error, term()}
  def validate_handlers(rules, fragments, operation_refs, programs, origin) do
    prompt_ids = Enum.map(fragments, & &1.id)
    work_ids = Enum.map(programs, & &1.id)

    rules
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {rule, index}, :ok ->
      handler = get(rule, :handler)

      case validate_handler(handler, prompt_ids, operation_refs, work_ids, origin) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:invalid_activity_mount_handler, index, reason}}}
      end
    end)
  end

  @spec validate_handler(term(), [term()], [term()], [String.t()], :compiled | :runtime) ::
          :ok | {:error, term()}
  defp validate_handler(handler, prompt_ids, operation_refs, work_ids, origin)
       when is_map(handler) do
    kind = get(handler, :kind)

    with :ok <- validate_runtime_handler_shape(handler, kind, origin) do
      validate_handler_reference(handler, kind, prompt_ids, operation_refs, work_ids, origin)
    end
  end

  defp validate_handler(handler, _prompt_ids, _operation_refs, _work_ids, _origin),
    do: {:error, {:invalid_canonical_activity_mount_handler, handler}}

  @spec validate_handler_reference(map(), term(), [term()], [term()], [String.t()], atom()) ::
          :ok | {:error, term()}
  defp validate_handler_reference(
         handler,
         kind,
         _prompt_ids,
         operation_refs,
         _work_ids,
         _origin
       )
       when kind in [:operation, "operation"] do
    operation_ref = get(handler, :operation_ref)

    if member?(operation_refs, operation_ref),
      do: :ok,
      else: {:error, {:undeclared_activity_mount_operation, operation_ref}}
  end

  defp validate_handler_reference(handler, kind, prompt_ids, _operation_refs, _work_ids, _origin)
       when kind in [:reply, "reply"] do
    prompt_ref = get(handler, :prompt)

    if member?(prompt_ids, prompt_ref),
      do: :ok,
      else: {:error, {:unknown_activity_mount_prompt, prompt_ref}}
  end

  defp validate_handler_reference(handler, kind, _prompt_ids, _operation_refs, work_ids, _origin)
       when kind in [:work, "work"] do
    work_ref = get(handler, :work_ref)

    if Enum.any?(work_ids, &same_name?(&1, work_ref)),
      do: :ok,
      else: {:error, {:unknown_activity_mount_work, work_ref}}
  end

  defp validate_handler_reference(_handler, kind, _prompts, _operations, _works, :runtime),
    do: {:error, {:unsupported_runtime_activity_mount_handler, kind}}

  defp validate_handler_reference(_handler, _kind, _prompts, _operations, _works, :compiled),
    do: :ok

  @spec validate_runtime_handler_shape(map(), term(), :compiled | :runtime) ::
          :ok | {:error, term()}
  defp validate_runtime_handler_shape(_handler, _kind, :compiled), do: :ok

  defp validate_runtime_handler_shape(handler, kind, :runtime) do
    allowed =
      case kind do
        value when value in [:operation, "operation"] ->
          [:kind, :operation_ref, :input, :opts]

        value when value in [:reply, "reply"] ->
          [:kind, :prompt, :opts]

        value when value in [:work, "work"] ->
          [:kind, :work_ref, :input, :opts]

        _other ->
          [:kind]
      end

    cond do
      not exact_named_keys?(handler, allowed) ->
        {:error, :unknown_runtime_activity_mount_handler_fields}

      :opts in allowed and get(handler, :opts) != [] ->
        {:error, :runtime_activity_mount_handler_options_must_be_empty}

      true ->
        :ok
    end
  end

  @spec unique_selectors([map()]) :: :ok | {:error, term()}
  def unique_selectors(rules) do
    rules
    |> Enum.reduce_while({:ok, %{}}, fn rule, {:ok, seen} ->
      selector =
        Value.encode!({
          get(rule, :flow_path, []),
          get(rule, :checks, []),
          get(rule, :regex, []),
          get(rule, :bag, []),
          get(rule, :jaro, []),
          get(rule, :embedding, [])
        })

      case Map.fetch(seen, selector) do
        {:ok, label} ->
          {:halt, {:error, {:conflicting_activity_mount_route, label, get(rule, :label)}}}

        :error ->
          {:cont, {:ok, Map.put(seen, selector, get(rule, :label))}}
      end
    end)
    |> case do
      {:ok, _seen} -> :ok
      {:error, _reason} = error -> error
    end
  rescue
    ArgumentError -> {:error, :nonportable_activity_mount_route_selector}
  end

  @spec member?([term()], term()) :: boolean()
  defp member?(values, value) do
    encoded = Value.encode!(value)
    Enum.any?(values, &(Value.encode!(&1) == encoded))
  rescue
    ArgumentError -> false
  end
end
