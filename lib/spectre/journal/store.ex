defmodule Spectre.Journal.Store do
  @moduledoc """
  Storage boundary for structured Spectre journal records.

  A runtime store only needs to append records. Querying, retention, indexing,
  and transactional outboxes remain application concerns.
  """

  @type config :: module() | {module(), keyword()} | keyword() | false | nil
  @type normalized :: nil | {module(), keyword()}

  @doc "Appends one structured journal record using the configured adapter options."
  @callback append(Spectre.Journal.Record.t(), keyword()) ::
              :ok | {:ok, term()} | {:error, term()}

  @doc "Normalizes the journal configurations accepted by the runtime."
  @spec normalize(config()) :: {:ok, normalized()} | {:error, term()}
  def normalize(value) when value in [nil, false], do: {:ok, nil}
  def normalize(module) when is_atom(module) and not is_boolean(module), do: {:ok, {module, []}}

  def normalize({module, opts})
      when is_atom(module) and not is_nil(module) and not is_boolean(module) and is_list(opts) do
    if Keyword.keyword?(opts),
      do: {:ok, {module, opts}},
      else: {:error, {:invalid_journal_store, :options}}
  end

  def normalize(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.pop(opts, :store) do
        {module, store_opts}
        when is_atom(module) and not is_nil(module) and not is_boolean(module) ->
          {:ok, {module, store_opts}}

        _invalid ->
          {:error, :invalid_journal_store}
      end
    else
      {:error, {:invalid_journal_store, :options}}
    end
  end

  def normalize(_value), do: {:error, :invalid_journal_store}
end
