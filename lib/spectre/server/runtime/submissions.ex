defmodule Spectre.Server.Runtime.Submissions do
  @moduledoc false

  # Stages external proposals and validates approval inbox callbacks before commit.
  alias Spectre.Server.{Context, Failure, Tool}
  alias Spectre.Server.Runtime.{Callbacks, Turn, Workers}

  @spec commit(map(), pid(), term(), map(), keyword(), term(), binary() | nil) ::
          tuple()
  def commit(state, caller, operation, arguments, opts, key, fingerprint) do
    {ctx, dispatch} = Callbacks.context(state, nil)

    provenance = %{
      source: :external_actor,
      submitter_ref: ExGAM.Canonical.Value.digest!({state.submission_epoch, inspect(caller)})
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

        entry = %{entry | command: command}
        next = %{next | outbox: Map.put(next.outbox, id, entry)}

        case Spectre.Server.SubmissionIndex.remember(next, key, fingerprint, id) do
          {:ok, submissions} ->
            prepared =
              {:prepared, %{next | external_submissions: submissions}, [{id, entry} | remaining]}

            {:reply, {:ok, id}, prepared |> Callbacks.commit_acquisition() |> Turn.finish()}

          {:error, _} = error ->
            {:reply, error, state}
        end

      {:error, reason} ->
        {:reply, {:error, {:submission_rejected, Tool.bounded(reason)}}, state}
    end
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
