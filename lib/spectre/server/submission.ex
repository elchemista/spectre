defmodule Spectre.Server.Submission do
  @moduledoc false
  alias ExGAM.Canonical.Value
  alias Spectre.Server.GAM.Managed.Idempotency
  alias Spectre.Server.{Checkpoint, Command, SubmissionIndex}

  @spec acquire(map(), pid(), term(), map(), keyword()) :: tuple()
  def acquire(state, caller, operation, arguments, opts) do
    with :ok <- authorize_submission(state, caller),
         :ok <- validate_submission(operation, arguments, opts),
         {:ok, key} <- Idempotency.key(settings(state, operation), operation, arguments, opts),
         do: acquire_submission(state, operation, arguments, opts, key)
  end

  @spec valid_limit?(keyword()) :: boolean()
  def valid_limit?(opts) do
    limit = Keyword.get(opts, :submission_capacity, 4096)
    is_integer(limit) and limit > 0 and SubmissionIndex.valid_window?(opts)
  end

  @spec capacity(map()) :: map()
  def capacity(state) do
    used = SubmissionIndex.count(state.external_submissions)
    limit = Keyword.get(state.opts, :submission_capacity, 4096)

    status =
      cond do
        used >= limit -> :full
        used * 5 >= limit * 4 -> :warning
        true -> :ok
      end

    %{used: used, limit: limit, remaining: max(0, limit - used), status: status}
  end

  @spec authorize_submission(map(), pid()) :: :ok | {:error, atom()}
  defp authorize_submission(state, caller) do
    cond do
      Keyword.has_key?(state.opts, :activity_mount) ->
        {:error, :submit_through_root_agent}

      caller != state.consumer and caller not in Keyword.get(state.opts, :submitters, []) ->
        {:error, :untrusted_submitter}

      true ->
        :ok
    end
  end

  @spec validate_submission(term(), term(), term()) :: :ok | {:error, term()}
  defp validate_submission(operation, arguments, opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- [:on_result, :confirmation, :key] == [] and
         length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) do
      command = %Command{kind: :propose, args: [operation, arguments], opts: opts}

      with :ok <- submission_key(Keyword.get(opts, :key)),
           :ok <- Command.validate(command),
           do: Checkpoint.validate_value({operation, arguments, opts})
    else
      {:error, :invalid_submission_options}
    end
  end

  defp validate_submission(_, _, _), do: {:error, :invalid_submission_options}

  @spec submission_key(term()) :: :ok | {:error, :invalid_submission_key}
  defp submission_key(nil), do: :ok
  defp submission_key(key) when is_binary(key) and byte_size(key) in 1..256, do: :ok
  defp submission_key(_), do: {:error, :invalid_submission_key}

  defp settings(state, operation) do
    case state.opts[:gam] do
      options when is_list(options) ->
        Map.get(Keyword.get(options, :operations, %{}), operation, [])

      _ ->
        []
    end
  end

  defp acquire_submission(state, _operation, _arguments, _opts, nil),
    do: prepare_submission(state, nil, nil)

  defp acquire_submission(state, operation, arguments, opts, key) do
    fingerprint =
      Value.digest!({operation, arguments, Keyword.delete(opts, :key)})

    case SubmissionIndex.lookup(state, key) do
      {:error, _} = error ->
        error

      %{id: id, fingerprint: ^fingerprint} ->
        {:existing, id}

      %{} ->
        {:error, :submission_key_conflict}

      nil ->
        prepare_submission(state, key, fingerprint)
    end
  end

  @spec prepare_submission(map(), term(), binary() | nil) :: tuple()
  defp prepare_submission(state, key, fingerprint) do
    cond do
      not is_nil(state.current) or map_size(state.outbox) >= max(1, state.queue_limit) ->
        {:error, :busy}

      not is_nil(key) and capacity(state).status == :full ->
        {:error, :submission_key_capacity_reached}

      true ->
        {:ok, key, fingerprint}
    end
  end
end
