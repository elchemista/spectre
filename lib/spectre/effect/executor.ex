defmodule Spectre.Effect.Executor do
  @moduledoc """
  Callback contract for executor descriptors contributed by Stack extensions.
  AgentServer executes governed effects through `Spectre.Server.GAM.EffectAdapter`.
  """

  alias Spectre.Effect
  @type result :: {:ok, term()} | {:error, term()}

  @doc """
  Executes the effect using the supplied context and adapter options. Return
  `{:ok, value}` or a plain value for success and `{:error, reason}` for
  failure. Options include `:effect_id`, `:idempotency_key`,
  `:effect_owner`, `:effect_scope`, and `:effect_kind`.
  """
  @callback execute(Effect.t(), Spectre.Context.t(), keyword()) :: result() | term()
end
