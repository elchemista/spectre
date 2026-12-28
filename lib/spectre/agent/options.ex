defmodule Spectre.Agent.Options do
  @moduledoc false

  @default_shutdown :timer.minutes(10)
  @default_history 50
  @default_fail {:agent_failure_reply, []}
  @default_arbitrator {Spectre.Router.Arbitrators.Default,
                       [
                         classifier_accept: 0.93,
                         classifier_margin: 0.08,
                         embedding_accept: 0.84,
                         bag_accept: 0.72,
                         conflict: :llm,
                         no_decision: :llm
                       ]}

  @spec default_config(keyword(), :agent | :activity_mount) :: keyword()
  def default_config(opts, :agent) do
    opts
    |> Keyword.drop([:arbitrator, :id, :version, :__spectre_kind__])
    |> Keyword.put_new(:shutdown, @default_shutdown)
    |> Keyword.put_new(:history, @default_history)
    |> Keyword.update(:fail, @default_fail, &normalize_fail/1)
  end

  def default_config(opts, :activity_mount) do
    Keyword.drop(opts, [:arbitrator, :id, :version, :__spectre_kind__])
  end

  @spec default_router(keyword(), :agent | :activity_mount) :: keyword()
  def default_router(opts, :agent) do
    []
    |> Keyword.put(
      :arbitrator,
      normalize_arbitrator(Keyword.get(opts, :arbitrator, @default_arbitrator))
    )
  end

  def default_router(_opts, :activity_mount), do: []

  @spec normalize_fail(term()) :: {term(), keyword()}
  defp normalize_fail({prompt, fail_opts}) when is_list(fail_opts), do: {prompt, fail_opts}
  defp normalize_fail(prompt), do: {prompt, []}

  @spec normalize_arbitrator(module() | {module(), keyword()}) :: {module(), keyword()}
  defp normalize_arbitrator({module, arbitrator_opts})
       when is_atom(module) and is_list(arbitrator_opts) do
    {module, arbitration(arbitrator_opts)}
  end

  defp normalize_arbitrator(module) when is_atom(module), do: {module, []}

  @classifier_config_keys [
    :function,
    :with,
    :prompt,
    :llm_opts,
    :context,
    :label_examples,
    :local,
    :classify,
    :artifact_dir,
    :local_accept_threshold,
    :local_margin_threshold,
    :local_high_confidence_threshold,
    :local_classifier_timeout,
    :classifier_timeout
  ]

  @local_classifier_keys [
    :artifact_dir,
    :local_accept_threshold,
    :local_margin_threshold,
    :local_high_confidence_threshold,
    :local_classifier_timeout,
    :classifier_timeout
  ]

  @spec classifier(module(), keyword()) :: keyword()
  def classifier(adapter, opts) do
    function = Keyword.get(opts, :function, Keyword.get(opts, :with, :complete))

    [
      adapter: {adapter, function, Keyword.drop(opts, @classifier_config_keys)}
    ]
    |> maybe_put_classifier_option(:prompt, Keyword.get(opts, :prompt))
    |> maybe_put_classifier_option(:llm_opts, Keyword.get(opts, :llm_opts))
    |> maybe_put_classifier_option(:context, Keyword.get(opts, :context))
    |> maybe_put_classifier_option(:label_examples, Keyword.get(opts, :label_examples))
    |> maybe_put_classifier_option(:local, Keyword.get(opts, :local))
    |> maybe_put_classifier_option(:local_opts, Keyword.take(opts, @local_classifier_keys))
  end

  @spec maybe_put_classifier_option(keyword(), atom(), term()) :: keyword()
  defp maybe_put_classifier_option(opts, _key, nil), do: opts
  defp maybe_put_classifier_option(opts, :local_opts, []), do: opts
  defp maybe_put_classifier_option(opts, key, value), do: Keyword.put(opts, key, value)

  @spec named_classifier(:local | :llm, module(), keyword()) :: keyword()
  def named_classifier(:local, adapter, opts) do
    function = Keyword.get(opts, :function, Keyword.get(opts, :with))
    local = if function, do: {adapter, function}, else: adapter

    local_opts =
      opts
      |> Keyword.drop([:function, :with, :adapter_options])
      |> Keyword.merge(Keyword.get(opts, :adapter_options, []))
      |> rename_option(:timeout, :local_classifier_timeout)

    [local: local, local_opts: local_opts]
  end

  def named_classifier(:llm, adapter, opts) do
    timeout = Keyword.get(opts, :timeout)
    adapter_opts = Keyword.get(opts, :adapter_options, [])
    opts = Keyword.drop(opts, [:timeout, :adapter_options])
    opts = Keyword.merge(opts, adapter_opts)

    opts =
      if timeout,
        do:
          Keyword.update(
            opts,
            :llm_opts,
            [llm_timeout: timeout],
            &Keyword.put(&1, :llm_timeout, timeout)
          ),
        else: opts

    classifier(adapter, opts)
  end

  @spec rule(keyword()) :: keyword()
  def rule(opts) do
    Spectre.Agent.EntryPolicy.validate!(opts)
    reject_training_opts!(opts)

    opts
    |> rename_option(:semantic_examples, :embedding)
    |> rename_option(:collect_intent, :learn)
    |> normalize_dataset_lookup()
    |> rename_option(:match_with, :via)
    |> Keyword.update(:via, [], &normalize_strategies/1)
    |> validate_boolean_option!(:learn)
    |> validate_boolean_option!(:protected)
  end

  defp normalize_dataset_lookup(opts) do
    case Keyword.fetch(opts, :dataset_lookup) do
      {:ok, enabled?} ->
        # Legacy cache: false excludes built-in examples but still accepts a
        # custom adapter's label. Keep the explicit lookup opt-out distinct.
        opts
        |> rename_option(:dataset_lookup, :cache)
        |> Keyword.put(:dataset_lookup, enabled?)

      :error ->
        opts
    end
  end

  @spec router(keyword()) :: keyword()
  def router(opts) do
    opts
    |> rename_option(:strategies, :via)
    |> normalize_router_strategies()
    |> rename_option(:log_decisions, :classification_log?)
    |> rename_option(:hard_short_circuit, :hard_short_circuit?)
    |> flatten_option_group(:terminal,
      intents: :terminal_labels,
      min_confidence: :high_confidence_threshold
    )
    |> arbitration()
    |> normalize_router_arbitrator()
  end

  defp normalize_router_strategies(opts) do
    case Keyword.fetch(opts, :via) do
      {:ok, strategies} -> Keyword.put(opts, :via, normalize_strategies(strategies))
      :error -> opts
    end
  end

  defp normalize_router_arbitrator(opts) do
    case Keyword.fetch(opts, :arbitrator) do
      {:ok, arbitrator} -> Keyword.put(opts, :arbitrator, normalize_arbitrator(arbitrator))
      :error -> opts
    end
  end

  @spec arbitration(keyword()) :: keyword()
  def arbitration(opts) do
    opts
    |> rename_option(:on_conflict, :conflict)
    |> rename_option(:on_no_decision, :no_decision)
    |> flatten_option_group(:local_classifier,
      min_score: :classifier_accept,
      min_margin: :classifier_margin
    )
    |> flatten_option_group(:embedding,
      min_score: :embedding_accept,
      min_margin: :embedding_margin
    )
    |> flatten_option_group(:bag, min_score: :bag_accept)
    |> flatten_option_group(:jaro, min_score: :jaro_accept)
  end

  defp flatten_option_group(opts, group, fields) do
    case Keyword.pop(opts, group) do
      {nil, opts} -> opts
      {values, opts} when is_list(values) -> flatten_group_values(opts, group, fields, values)
      {invalid, _opts} -> raise ArgumentError, "invalid #{group} options: #{inspect(invalid)}"
    end
  end

  defp flatten_group_values(opts, group, fields, values) do
    unless Keyword.keyword?(values), do: raise(ArgumentError, "#{group} options must be keywords")

    Enum.reduce(values, opts, fn {key, value}, acc ->
      case Keyword.fetch(fields, key) do
        {:ok, legacy} -> rename_option([{key, value} | acc], key, legacy)
        :error -> raise ArgumentError, "unknown #{group} option: #{inspect(key)}"
      end
    end)
  end

  defp normalize_strategies(strategies) do
    strategies
    |> List.wrap()
    |> Enum.map(fn
      :intent_dataset -> :semantic_cache
      :local_classifier -> :classifier
      strategy -> strategy
    end)
  end

  defp rename_option(opts, name, legacy) do
    case Keyword.fetch(opts, name) do
      {:ok, value} ->
        if Keyword.has_key?(opts, legacy) and Keyword.fetch!(opts, legacy) != value do
          raise ArgumentError, "conflicting options #{inspect(name)} and #{inspect(legacy)}"
        end

        opts |> Keyword.delete(name) |> Keyword.put(legacy, value)

      :error ->
        opts
    end
  end

  defp validate_boolean_option!(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, value} when not is_boolean(value) ->
        raise ArgumentError, "#{key}: accepts only true or false, got: #{inspect(value)}"

      _ ->
        opts
    end
  end

  @spec reject_training_opts!(keyword()) :: :ok
  def reject_training_opts!(opts) do
    cond do
      Keyword.has_key?(opts, :train) ->
        raise ArgumentError, "train: is not supported; keep examples in labeled dataset files"

      Keyword.has_key?(opts, :training) ->
        raise ArgumentError, "training: is not supported; keep examples in labeled dataset files"

      true ->
        :ok
    end
  end
end
