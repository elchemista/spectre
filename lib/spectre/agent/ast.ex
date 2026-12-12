defmodule Spectre.Agent.AST do
  @moduledoc false

  @spec calls(Macro.t()) :: [Macro.t()]
  def calls({:__block__, _meta, calls}), do: calls
  def calls(one), do: [one]

  @spec eval_value(term(), Macro.Env.t()) :: term()
  def eval_value(arg, caller) do
    expanded = Macro.prewalk(arg, &Macro.expand(&1, caller))
    {value, _binding} = Code.eval_quoted(expanded, [], caller)
    value
  end

  @spec eval_opts(term(), Macro.Env.t()) :: term()
  def eval_opts(opts, caller) when is_list(opts), do: eval_value(opts, caller)
  def eval_opts(opts, caller), do: Macro.expand(opts, caller)
end
