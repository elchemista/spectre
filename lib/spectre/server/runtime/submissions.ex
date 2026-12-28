defmodule Spectre.Server.Runtime.Submissions do
  @moduledoc false

  # Stages external proposals and validates approval inbox callbacks before commit.
  alias ExGAM.Canonical.Value
  alias Spectre.Server.{Checkpoint, Context, Failure, SubmissionIndex, Tool}
  alias Spectre.Server.GAM.Managed.Idempotency
  alias Spectre.Server.Runtime.{Callbacks, Commands, Turn, Workers}

  @spec commit(map(), pid(), term(), map(), keyword(), term(), binary() | nil) ::
          tuple()
  def commit(state, caller, operation, arguments, opts, key, fingerprint) do
    {ctx, dispatch} = Callbacks.context(state, nil)

    provenance = %{
      source: :external_actor,
      submitter_ref: Value.digest!({state.submission_epoch, inspect(caller)})
    }

    opts =
      opts
      |> Keyword.delete(:key)
      |> Keyword.put_new(:on_result, :submission)

    returned = Spectre.Server.propose(ctx, operation, arguments, opts)

    case Failure.capture(fn -> Callbacks.prepare_acquisition(state, returned, dispatch) end) do
      {:ok, {:prepared, next, [{id, entry} | remaining]}} ->
        command = %{
          entry.command
          | opts: Keyword.put(entry.command.opts, :external_submission, provenance)
        }

        case SubmissionIndex.remember(next, key, fingerprint, id) do
          {:ok, submissions} ->
            entry = stage(%{entry | command: command}, key)

            next = %{
              next
              | outbox: Map.put(next.outbox, id, entry),
                external_submissions: submissions
            }

            {reply, next} = dispatch(Checkpoint.save(next), id, entry, remaining)
            {:reply, reply, Turn.finish(next)}

          {:error, _} = error ->
            {:reply, error, state}
        end

      {:error, reason} ->
        {:reply, {:error, {:submission_rejected, Tool.bounded(reason)}}, state}
    end
  end

  # Persist the unstarted command before reserving its ID in the shared store.
  # A crash on either side of put_new resumes the same claim. No worker starts
  # and no ID escapes to submit/4 until the Domain has chosen a single winner.
  defp stage(entry, {:operation, _} = key), do: Map.put(entry, :submission_key, key)
  defp stage(entry, _), do: entry

  def dispatch(state, id, %{submission_key: key} = entry, remaining) do
    [operation, args] = entry.command.args

    case Idempotency.claim_external(state, key, operation, args, id) do
      :ok ->
        dispatch(state, id, Map.delete(entry, :submission_key), remaining)

      {:error, {:duplicate_submission, original}} ->
        {{:ok, original}, discard(state, key, id)}

      {:error, _} = error ->
        {error, discard(state, key, id)}
    end
  end

  def dispatch(state, id, entry, remaining),
    do: {{:ok, id}, Commands.execute_entries(state, [{id, entry} | remaining])}

  defp discard(state, key, id) do
    index = SubmissionIndex.discard(state.external_submissions, key, id)
    Checkpoint.save(%{state | outbox: Map.delete(state.outbox, id), external_submissions: index})
  end

  def approval_event(state, event) do
    {ctx, dispatch} = Callbacks.context(state, nil)

    returned =
      if function_exported?(state.server, :handle_approval_inbox, 2),
        do: state.server.handle_approval_inbox(event, ctx),
        else: :default

    case returned do
      :default ->
        :default

      %Context{} = returned ->
        Callbacks.validate_context!(returned, dispatch)
        validate_approval_policy!(event, returned, state)

        if returned.commands == [] and returned.assigns == state.assigns,
          do: {:private, returned.private},
          else: Callbacks.prepare_acquisition(state, returned, dispatch)

      _ ->
        raise ArgumentError, "invalid handle_approval_inbox return"
    end
  end

  defp validate_approval_policy!(%{event: :storage_error}, returned, state) do
    if returned.commands != [] or returned.assigns != state.assigns,
      do: raise(ArgumentError, "storage error policy may update private state only")
  end

  defp validate_approval_policy!(_, _, _), do: :ok

  def approval_io(state, operation, from) do
    case Workers.managed_call(state, :approval_io, [operation, from]) do
      :ok -> {:noreply, state}
      error -> {:reply, error, state}
    end
  end
end
