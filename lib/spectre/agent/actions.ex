defmodule Spectre.Agent.Actions do
  @moduledoc false

  import Spectre.Agent.AST, only: [calls: 1, eval_opts: 2, eval_value: 2]

  alias Spectre.Action.Provider.Mount
  alias Spectre.Agent.Options
  alias Spectre.Operation.Spec

  @spec requirement(:action | :operation, Macro.t(), Macro.t(), Macro.Env.t()) :: Macro.t()
  def requirement(kind, name, opts, caller) do
    name = Macro.expand(name, caller)
    opts = eval_opts(opts, caller)

    requirement =
      case kind do
        :action ->
          %{name: name, mode: Keyword.get(opts, :mode, :read), opts: Keyword.drop(opts, [:mode])}

        :operation ->
          %{kind: :operation, name: name, mode: :read, opts: opts}
      end

    quote do
      @spectre_requirements unquote(Macro.escape(requirement))
    end
  end

  @spec configure(module(), keyword(), Macro.t(), Macro.Env.t()) :: Macro.t()
  def configure(module, opts, block, caller) do
    %{protections: protections, after_actions: after_actions} =
      parse_actions_config_block(block, caller)

    quote do
      @spectre_config Keyword.put(
                        @spectre_config,
                        :actions,
                        {unquote(module), unquote(Macro.escape(opts))}
                      )

      Enum.each(
        unquote(Macro.escape(protections)),
        &Module.put_attribute(__MODULE__, :spectre_protections, &1)
      )

      Enum.each(
        unquote(Macro.escape(after_actions)),
        &Module.put_attribute(__MODULE__, :spectre_after_actions, &1)
      )
    end
  end

  @spec provider(Macro.t(), Macro.t(), Macro.t(), Macro.Env.t()) :: Macro.t()
  def provider(id, module, opts, caller) do
    id = eval_value(id, caller)
    module = Macro.expand(module, caller)
    opts = eval_opts(opts, caller)
    mount = Mount.new(id, module, opts)

    quote do
      providers = Keyword.get(@spectre_config, :action_providers, [])

      @spectre_config Keyword.put(
                        @spectre_config,
                        :action_providers,
                        providers ++ [unquote(Macro.escape(mount))]
                      )
    end
  end

  @spec operation(Macro.t(), Macro.t(), Macro.t(), Macro.Env.t()) :: Macro.t()
  def operation(id, executor, opts, caller) do
    id = eval_value(id, caller)
    executor = eval_value(executor, caller)
    opts = eval_opts(opts, caller)

    spec =
      opts
      |> Map.new()
      |> Map.put(:id, id)
      |> Map.put_new(:kind, :function)
      |> Map.put(:executor, executor)
      |> Spec.new()

    quote do
      operations = Keyword.get(@spectre_config, :operations, [])

      if Enum.any?(operations, &(&1.id == unquote(Macro.escape(id)))) do
        raise ArgumentError, "duplicate Spectre operation: #{inspect(unquote(Macro.escape(id)))}"
      end

      @spectre_config Keyword.put(
                        @spectre_config,
                        :operations,
                        operations ++ [unquote(Macro.escape(spec))]
                      )
    end
  end

  @spec parse_action_block(Spectre.Action.ref(), Macro.t(), Macro.Env.t()) :: keyword()
  def parse_action_block(action, block, caller) do
    block
    |> calls()
    |> Enum.reduce([], fn
      {:reply, _meta, [prompt]}, acc ->
        Keyword.put(acc, :reply, prompt)

      {:reply, _meta, [prompt, opts]}, acc ->
        opts = eval_opts(opts, caller)
        acc |> Keyword.put(:reply, prompt) |> Keyword.merge(opts)

      {:after_action, _meta, [opts]}, acc ->
        hook = opts |> eval_opts(caller) |> then(&after_action_hook(action, &1))
        Keyword.update(acc, :hooks, [hook], &[hook | &1])

      {:after_action, _meta, [hook_action, opts]}, acc ->
        hook_action = eval_value(hook_action, caller)
        hook = opts |> eval_opts(caller) |> then(&after_action_hook(hook_action, &1))
        Keyword.update(acc, :hooks, [hook], &[hook | &1])

      other, _acc ->
        raise ArgumentError, "invalid action declaration: #{Macro.to_string(other)}"
    end)
  end

  @spec parse_actions_config_block(Macro.t(), Macro.Env.t()) :: %{
          protections: [map()],
          after_actions: [map()]
        }
  defp parse_actions_config_block(block, caller) do
    block
    |> calls()
    |> Enum.reduce(%{protections: [], after_actions: []}, fn
      {:protect, _meta, [action_or_opts]}, acc ->
        protection = protection_from_ast(action_or_opts, [], caller)
        %{acc | protections: acc.protections ++ [protection]}

      {:protect, _meta, [action_or_opts, opts]}, acc ->
        protection = protection_from_ast(action_or_opts, opts, caller)
        %{acc | protections: acc.protections ++ [protection]}

      {:after_action, _meta, [action, opts]}, acc ->
        hook = after_action_hook(eval_value(action, caller), eval_opts(opts, caller))
        %{acc | after_actions: acc.after_actions ++ [hook]}

      other, _acc ->
        raise ArgumentError, "invalid actions declaration: #{Macro.to_string(other)}"
    end)
  end

  @spec protection_from_ast(Macro.t(), Macro.t() | keyword(), Macro.Env.t()) :: map()
  def protection_from_ast(action_or_opts, opts, caller) do
    action_or_opts = eval_value(action_or_opts, caller)
    opts = eval_opts(opts, caller)
    {action, opts} = normalize_protect_args(action_or_opts, opts)
    build_protection(action, opts)
  end

  @spec build_protection(term(), keyword()) :: map()
  defp build_protection(action, opts) do
    resolver = Keyword.get(opts, :resolver, :conversation)
    protection = %{action: action, policy: Keyword.fetch!(opts, :with)}

    # Omitting the established default keeps existing compiled Definitions and
    # their canonical digests byte-for-byte stable.
    if resolver == :conversation,
      do: protection,
      else: Map.put(protection, :resolver, resolver)
  end

  @spec after_action_hook(term(), keyword()) :: map()
  def after_action_hook(action, opts) when is_list(opts) do
    %{
      action: action,
      on: Keyword.fetch!(opts, :on),
      run: Keyword.fetch!(opts, :run),
      opts: Keyword.drop(opts, [:on, :run])
    }
  end

  @spec before_action_guard(term(), keyword()) :: map()
  def before_action_guard(action, opts) when is_list(opts) do
    %{
      action: action,
      run: Keyword.fetch!(opts, :run),
      opts: Keyword.drop(opts, [:run])
    }
  end

  @spec normalize_protect_args(term(), keyword()) :: {term(), keyword()}
  defp normalize_protect_args(action_or_opts, []) when is_list(action_or_opts) do
    {with, rest} = Keyword.pop(action_or_opts, :with)
    {resolver, rest} = Keyword.pop(rest, :resolver, :conversation)

    action =
      cond do
        Keyword.has_key?(rest, :al) -> {:al, Keyword.fetch!(rest, :al)}
        Keyword.has_key?(rest, :function) -> {:function, Keyword.fetch!(rest, :function)}
        true -> rest
      end

    {action, [with: with, resolver: resolver]}
  end

  defp normalize_protect_args(action, opts), do: {action, opts}

  @spec parse_policy(atom(), Macro.t(), Macro.Env.t()) :: map()
  def parse_policy(name, block, caller) do
    base = %{
      name: name,
      request: nil,
      accepts: [],
      rejects: [],
      otherwise: nil,
      max_attempts: nil,
      then: nil
    }

    block
    |> calls()
    |> Enum.reduce(base, fn
      {:request, _meta, [prompt]}, acc ->
        %{acc | request: prompt}

      {:accept, _meta, [label, opts]}, acc ->
        %{acc | accepts: acc.accepts ++ [policy_branch(label, opts, caller)]}

      {:reject, _meta, [label, opts]}, acc ->
        %{acc | rejects: acc.rejects ++ [policy_branch(label, opts, caller)]}

      {:otherwise, _meta, [opts]}, acc ->
        opts = eval_opts(opts, caller)
        %{acc | otherwise: {:ask, Keyword.fetch!(opts, :ask)}}

      {:attempts, _meta, [max, opts]}, acc ->
        opts = eval_opts(opts, caller)
        %{acc | max_attempts: max, then: Keyword.get(opts, :then)}

      other, _acc ->
        raise ArgumentError, "invalid policy declaration: #{Macro.to_string(other)}"
    end)
  end

  @spec policy_branch(atom(), Macro.t(), Macro.Env.t()) :: map()
  defp policy_branch(label, opts_ast, caller) do
    opts = eval_opts(opts_ast, caller)
    Options.reject_training_opts!(opts)

    %{
      label: label,
      regex: List.wrap(Keyword.get(opts, :regex, []))
    }
  end
end
