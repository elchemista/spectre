defmodule Spectre.Server.ReplyRenderer do
  @moduledoc false

  alias Spectre.Prompt
  alias Spectre.Provider.Call
  alias Spectre.Provider.Failure

  def render(prompt, ctx, opts) do
    opts = merge_prompt_opts(ctx.opts, opts)
    render_reply(prompt, ctx.input, %{ctx | opts: opts}, opts)
  end

  @spec render_reply(atom() | String.t(), Spectre.Input.t(), Spectre.Context.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp render_reply(prompt, input, ctx, opts) do
    case Keyword.get(opts, :renderer) do
      nil ->
        protected_renderer(fn -> Prompt.render_asset(ctx.agent, prompt, ctx, opts) end, opts)

      {module, function} when is_atom(module) and is_atom(function) ->
        protected_renderer(
          fn -> call_reply_renderer(module, function, prompt, input, ctx, opts) end,
          opts
        )

      function when is_function(function, 3) ->
        protected_renderer(fn -> function.(prompt, input, ctx) end, opts)

      function when is_function(function, 2) ->
        protected_renderer(fn -> function.(prompt, reply_assigns(ctx, opts)) end, opts)

      function when is_function(function, 1) ->
        protected_renderer(fn -> function.(reply_assigns(ctx, opts)) end, opts)

      other ->
        {:error, {:invalid_reply_renderer, reply_shape(other)}}
    end
  end

  @spec protected_renderer((-> term()), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp protected_renderer(callback, opts) do
    Call.run(
      :renderer,
      fn -> callback.() |> normalize_reply_text() end,
      opts |> Call.adapter_opts() |> Keyword.put(:purpose, :reply_renderer)
    )
  end

  @spec call_reply_renderer(
          module(),
          atom(),
          term(),
          Spectre.Input.t(),
          Spectre.Context.t(),
          keyword()
        ) ::
          {:ok, String.t()} | {:error, term()}
  defp call_reply_renderer(module, function, prompt, input, ctx, opts) do
    Code.ensure_loaded(module)

    cond do
      function_exported?(module, function, 3) ->
        apply(module, function, [prompt, input, ctx])

      function_exported?(module, function, 2) ->
        apply(module, function, [prompt, reply_assigns(ctx, opts)])

      function_exported?(module, function, 1) ->
        apply(module, function, [reply_assigns(ctx, opts)])

      true ->
        {:error, {:undefined_reply_renderer, module, function}}
    end
  end

  @spec reply_assigns(Spectre.Context.t(), keyword()) :: map()
  defp reply_assigns(ctx, opts) do
    ctx
    |> Map.get(:assigns, %{})
    |> Map.merge(%{
      input: ctx.input,
      state: ctx.state,
      route: ctx.route,
      ctx: ctx,
      key: Keyword.get(opts, :key)
    })
    |> Map.merge(Map.new(Keyword.get(opts, :assigns, [])))
  end

  @spec normalize_reply_text(term()) :: {:ok, String.t()} | {:error, term()}
  defp normalize_reply_text({:ok, text}) when is_binary(text), do: {:ok, text}
  defp normalize_reply_text(text) when is_binary(text), do: {:ok, text}
  defp normalize_reply_text({:error, reason}), do: {:error, reason}
  defp normalize_reply_text(other), do: {:error, Failure.invalid_reply(:renderer, other)}

  @spec reply_shape(term()) :: term()
  defp reply_shape(value) when is_atom(value), do: :atom
  defp reply_shape(value) when is_binary(value), do: :binary
  defp reply_shape(value) when is_list(value), do: :list
  defp reply_shape(value) when is_map(value), do: :map
  defp reply_shape(value) when is_tuple(value), do: {:tuple, tuple_size(value)}
  defp reply_shape(value) when is_function(value), do: :function
  defp reply_shape(_value), do: :other

  @spec merge_prompt_opts(keyword(), keyword()) :: keyword()
  defp merge_prompt_opts(base, override) do
    base_inject = Keyword.get(base, :runtime_inject, Keyword.get(base, :inject))
    handler_inject = Keyword.get(override, :handler_inject, Keyword.get(override, :inject))

    base
    |> Keyword.delete(:inject)
    |> Keyword.merge(Keyword.delete(override, :inject))
    |> maybe_put_prompt_inject(:runtime_inject, base_inject)
    |> maybe_put_prompt_inject(:handler_inject, handler_inject)
  end

  @spec maybe_put_prompt_inject(keyword(), atom(), term()) :: keyword()
  defp maybe_put_prompt_inject(opts, _key, nil), do: opts
  defp maybe_put_prompt_inject(opts, key, inject), do: Keyword.put(opts, key, inject)
end
