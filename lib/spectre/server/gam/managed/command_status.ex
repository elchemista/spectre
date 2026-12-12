defmodule Spectre.Server.GAM.Managed.CommandStatus do
  @moduledoc false

  alias ExGAM.Facade.Access

  # Capture volatile state in the Runtime before handing the ledger read to a
  # bounded diagnostic worker. Never return the candidate, arguments or proof.
  def pending(state, id) do
    wait =
      Enum.find_value(state.pending, fn {_, wait} ->
        if wait[:command_id] == id, do: wait.status
      end)

    case wait do
      nil -> if Map.has_key?(state.outbox, id), do: :pending
      :foreground -> :awaiting_confirmation
      status -> status
    end
  end

  # A successful display has its own Act and is never the requested effect.
  def read(_, "show:" <> _, _), do: {:error, :unknown_command}

  def read(scope, id, pending) do
    key = "spectre:managed:" <> id

    with {:ok, view} <-
           Access.scoped_query(scope, {:selected_view, %{candidate_identity_key: key}}) do
      case Enum.filter(view.acts, &(&1.candidate_identity_key == key)) do
        [] -> decision(scope, view, key, id, pending)
        [act] -> effect(view, act, id)
        _ -> {:error, :ambiguous_command}
      end
    end
  end

  defp decision(scope, view, key, id, pending) do
    case Enum.find(view.decisions, &(&1.candidate_identity_key == key)) do
      nil when is_nil(pending) -> rejection(scope, id)
      nil -> summary(id, pending, nil, nil, [])
      decision -> summary(id, decision.outcome, nil, nil, [])
    end
  end

  defp rejection(scope, id) do
    case Access.scoped_query(
           scope,
           {:evidence_proposition, {:spectre_action_preparation_rejected, id}}
         ) do
      {:ok, []} -> consent_rejection(scope, id)
      {:ok, [_ | _]} -> summary(id, :rejected, nil, nil, [])
      error -> error
    end
  end

  # A declined presentation already has authenticated response Evidence.
  # Read it without recording a synthetic decision or another ledger entry.
  defp consent_rejection(scope, id) do
    key = "spectre:managed:show:" <> id

    with {:ok, view} <-
           Access.scoped_query(scope, {:selected_view, %{candidate_identity_key: key}}),
         [show] <- Enum.filter(view.acts, &(&1.candidate_identity_key == key)),
         {:ok, ref} <- ExGAM.Presentation.show_presentation_ref(show.consequence),
         proposition = ExGAM.Presentation.approval_proposition(ref, show.ref),
         {:ok, responses} <- Access.scoped_query(scope, {:evidence_proposition, proposition}),
         [:contradicts] <- Enum.uniq(Enum.map(responses, & &1.stance)) do
      summary(id, :rejected, nil, nil, [])
    else
      {:error, _} = error -> error
      _ -> {:error, :unknown_command}
    end
  end

  defp effect(view, act, id) do
    duties = for d <- view.duties, d.act_ref == act.ref, d.status == :open, do: d.ref

    case Enum.filter(view.attempts, &(&1.act_ref == act.ref)) do
      [] ->
        summary(id, :admitted, act.ref, nil, duties)

      [attempt] ->
        outcomes = for o <- view.outcomes, o.attempt_ref == attempt.ref, do: o.status

        with {:ok, status} <- definitive(outcomes, duties),
             do: summary(id, status, act.ref, attempt.ref, duties)

      _ ->
        {:error, :multiple_attempts}
    end
  end

  defp definitive([], []), do: {:ok, :pending}

  defp definitive(results, _) do
    case Enum.reject(results, &(&1 == :ambiguous)) do
      [] -> {:ok, :uncertain}
      [status] -> {:ok, status}
      _ -> {:error, :conflicting_observations}
    end
  end

  defp summary(id, status, act_ref, attempt_ref, duties) do
    {:ok,
     %{
       command_id: id,
       status: status,
       act_ref: act_ref,
       attempt_ref: attempt_ref,
       open_duties: Enum.sort(duties),
       requires_review: duties != [],
       next_action: next_action(status, duties, attempt_ref)
     }}
  end

  defp next_action(:uncertain, _, nil), do: :wait
  defp next_action(:uncertain, _, _), do: :reconcile
  defp next_action(_, [_ | _], _), do: :review
  defp next_action(:awaiting_confirmation, _, _), do: :decide
  defp next_action(:suspended, _, _), do: :resume
  defp next_action(status, _, _) when status in [:pending, :admitted, :resolving], do: :wait
  defp next_action(_, _, _), do: :none
end
