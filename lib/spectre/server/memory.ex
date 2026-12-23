defmodule Spectre.Server.Memory do
  @moduledoc false
  alias Spectre.Provider.Call

  def recall(agent, input, context, opts) do
    resolved = options(agent, context, opts) |> Keyword.delete(:memory)
    explicit = Keyword.merge(Map.get(context, :options, []), opts)

    resolved =
      case Keyword.fetch(explicit, :memory) do
        {:ok, injected} -> Keyword.put(resolved, :memory, injected)
        :error -> resolved
      end

    load_memory(agent, input, state(context), resolved)
  end

  def remember(agent, input, text, context, opts) do
    opts = options(agent, context, opts)
    module = Keyword.get(agent.__spectre_config__(), :memory)
    result = %Spectre.Result{input: input, state: state(context), reply_text: text}

    payload = %{
      agent: agent,
      input: input,
      reply_text: text,
      route: result.route,
      state: result.state,
      effects: [],
      awaitables: [],
      events: []
    }

    cond do
      is_nil(module) ->
        :ok

      :erlang.external_size(payload) > Keyword.get(opts, :memory_persist_max_bytes, 2_000_000) ->
        {:error, :memory_persist_payload_too_large}

      not Code.ensure_loaded?(module) ->
        {:error, {:memory_adapter_unavailable, module}}

      true ->
        persist(module, input, result, payload, agent, opts)
    end
  end

  defp persist(module, input, result, payload, agent, opts) do
    case Call.run(
           :memory,
           fn ->
             module
             |> invoke_persistence(input, result, payload, agent, opts)
             |> normalize_persistence()
           end,
           Keyword.put(opts, :purpose, :memory_persist)
         ) do
      {:ok, :persisted} -> :ok
      {:error, _} = error -> error
    end
  end

  defp invoke_persistence(module, input, result, payload, agent, opts) do
    cond do
      function_exported?(module, :remember, 4) -> module.remember(input, result, agent, opts)
      function_exported?(module, :persist, 4) -> module.persist(input, result, agent, opts)
      function_exported?(module, :remember, 2) -> module.remember(payload, opts)
      function_exported?(module, :persist, 2) -> module.persist(payload, opts)
      true -> :ok
    end
  end

  defp normalize_persistence(:ok), do: {:ok, :persisted}
  defp normalize_persistence({:ok, _}), do: {:ok, :persisted}
  defp normalize_persistence({:error, _} = error), do: error
  defp normalize_persistence(_), do: {:error, :invalid_memory_persist_reply}

  defp options(agent, context, opts) do
    agent.__spectre_config__()
    |> Keyword.merge(Map.get(context, :options, []))
    |> Keyword.merge(opts)
    |> Keyword.put(:agent, agent)
    |> Keyword.put(:spectre_server, true)
    |> Keyword.put(:identity, Map.get(context, :identity, %{}))
  end

  defp state(context) do
    %Spectre.State{
      current_flow: Map.get(context, :current_flow),
      current_scope: Map.get(context, :current_scope),
      data: %{chat_history: Map.get(context, :history, []), chat_summary: context[:chat_summary]}
    }
  end

  defp load_memory(agent, input, state, opts) do
    memory_module = Spectre.Definition.fetch!(agent).config[:memory]

    result =
      cond do
        Keyword.has_key?(opts, :memory) ->
          # Memory can be injected for tests or for host applications that have
          # already performed retrieval before calling Spectre.
          {:ok, Keyword.get(opts, :memory)}

        is_nil(memory_module) ->
          {:ok, nil}

        not is_atom(memory_module) ->
          {:error, {:invalid_memory_adapter, memory_module}}

        not Code.ensure_loaded?(memory_module) ->
          {:error, {:memory_adapter_unavailable, memory_module}}

        function_exported?(memory_module, :recall, 2) ->
          memory_opts =
            opts
            |> Keyword.put(:state, state)
            |> Keyword.put(:input, input)
            |> Keyword.put(:agent, agent)

          Call.run(
            :memory,
            fn ->
              normalize_provider_reply(memory_module.recall(input.text, memory_opts))
            end,
            Keyword.put(opts, :purpose, :memory_recall)
          )

        true ->
          {:ok, nil}
      end

    with {:ok, memory} <- result,
         :ok <- validate_term_size(memory, :memory_recall, opts, :memory_max_bytes, 1_000_000) do
      {:ok, memory}
    end
  end

  defp normalize_provider_reply({:ok, value}), do: {:ok, value}
  defp normalize_provider_reply({:error, reason}), do: {:error, reason}
  defp normalize_provider_reply(value), do: {:ok, value}

  @spec validate_term_size(term(), atom(), keyword(), atom(), pos_integer()) ::
          :ok | {:error, term()}
  defp validate_term_size(value, boundary, opts, key, default) do
    max_bytes = Keyword.get(opts, key, default)
    bytes = :erlang.external_size(value)

    if is_integer(max_bytes) and max_bytes > 0 and bytes <= max_bytes do
      :ok
    else
      {:error, {:payload_too_large, boundary, bytes, max_bytes}}
    end
  rescue
    exception -> {:error, {:payload_size_failed, boundary, exception.__struct__}}
  end
end
