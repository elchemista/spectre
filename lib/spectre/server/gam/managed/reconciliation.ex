defmodule Spectre.Server.GAM.Managed.Reconciliation do
  @moduledoc false
  @behaviour ExGAM.Attempt.Observer

  alias Spectre.Server.GAM.Effect
  alias Spectre.Server.GAM.Managed.{Content, Executor, Payload}

  # This is a read of provider truth followed by a governed observation. It never
  # obtains a capability or calls execute_effect/3. Only the Root supplies refs.
  @spec run(ExGAM.Scope.t(), term(), keyword()) :: {:ok, ExGAM.Outcome.t()} | {:error, term()}
  def run(scope, ref, opts) when is_binary(ref) and byte_size(ref) > 0 do
    with {:ok, history} <- ExGAM.attempt_history(scope, ref) do
      definitive = Enum.reject(history.outcomes, &(&1.status == :ambiguous))

      case definitive do
        [] -> resolve_open(scope, ref, opts, history)
        [outcome] -> {:ok, outcome}
        _ -> {:error, :conflicting_observations}
      end
    end
  end

  def run(_, _, _), do: {:error, :invalid_attempt_ref}

  defp resolve_open(_, _, _, %{outcomes: [], duties: []}), do: {:error, :no_uncertain_attempt}

  defp resolve_open(scope, ref, opts, _) do
    with {:ok, %{outcome: outcome}} <- ExGAM.record_late_observation(scope, ref, opts),
         do: {:ok, outcome}
  end

  @impl true
  def observe(act, attempt, opts, _) do
    with {:ok, restored} <- Content.act(opts[:payload_store], act, opts[:domain_ref]),
         {:ok, effect, context} <- Executor.prepare_effect(restored, opts),
         {:ok, status, receipt} <-
           Effect.observe(effect, restored.consequence["payload"], context),
         {:ok, protected} <- protect(receipt, act, attempt, opts),
         {:ok, evidence} <-
           ExGAM.Attempt.Executor.outcome_evidence(
             act,
             attempt,
             status,
             System.system_time(:millisecond),
             payload: protected
           ) do
      {:ok, status, nil, %{evidence: [evidence], details_ref: "spectre:late:" <> attempt.ref}}
    end
  end

  defp protect(receipt, act, attempt, opts) do
    metadata =
      Map.merge(Content.context(opts[:domain_ref], :receipt), %{
        act_ref: act.ref,
        attempt_ref: attempt.ref
      })

    Payload.protect(opts[:payload_store], receipt, metadata)
  end
end
