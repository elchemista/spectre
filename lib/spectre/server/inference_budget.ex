defmodule Spectre.Server.InferenceBudget do
  @moduledoc false

  alias Spectre.Inference.Usage

  # Provider processes get a separate token, never the worker result reference.
  # Only the owning Runtime mutates counters.
  def bind(owner, ref), do: Process.put(__MODULE__, {owner, ref})

  # Provider boundaries run callbacks in a separate process. They carry the
  # binding along so nested inference stays on the original worker's account.
  def binding, do: Process.get(__MODULE__)

  def inherit(nil), do: :ok

  def inherit({owner, ref}) do
    bind(owner, ref)
    :ok
  end

  def limits(opts) do
    limits = Keyword.get(opts, :inference_budget, [])

    unless Keyword.keyword?(limits) and Enum.all?(limits, &valid_limit?/1) and
             Keyword.keys(limits) == Enum.uniq(Keyword.keys(limits)) do
      raise ArgumentError, "inference_budget expects nonnegative max_tokens and/or max_cost"
    end

    Map.new(limits)
  end

  defp valid_limit?({:max_tokens, n}), do: is_integer(n) and n >= 0
  defp valid_limit?({:max_cost, n}), do: is_number(n) and n >= 0
  defp valid_limit?(_), do: false

  def empty, do: %{total_tokens: 0, cost: 0, unavailable: false}

  def validate!(%{total_tokens: n, cost: c, unavailable: u} = usage)
      when is_integer(n) and n >= 0 and is_number(c) and c >= 0 and is_boolean(u) and
             map_size(usage) == 3,
      do: usage

  def validate!(_), do: raise(ArgumentError, "invalid checkpoint inference usage")

  def run(fun) do
    case Process.get(__MODULE__) do
      nil -> fun.()
      binding -> run_metered(binding, fun)
    end
  end

  defp run_metered(binding, fun) do
    with :ok <- call(binding, :begin) do
      try do
        finish(binding, fun.())
      catch
        kind, reason ->
          call(binding, :release)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end
  end

  defp finish(binding, {:ok, response} = result) do
    with :ok <- call(binding, {:finish, response.usage, response.metadata[:usage_quality]}),
         do: result
  end

  defp finish(binding, error) do
    call(binding, :release)
    error
  end

  def stream_capabilities(caps) do
    case Process.get(__MODULE__) do
      nil -> :ok
      binding -> call(binding, {:capabilities, MapSet.member?(caps, :cost_usage)})
    end
  end

  def progress(usage) do
    case Process.get(__MODULE__) do
      nil -> :ok
      binding -> call(binding, {:progress, usage, nil})
    end
  end

  defp call({owner, ref}, operation),
    do: GenServer.call(owner, {__MODULE__, ref, operation}, :infinity)

  # A provider may start a call for its worker, but only that caller can
  # report progress or release the meter. Completed workers lose their token.
  def handle(state, token, pid, operation) when is_reference(token) do
    case Enum.find(state.workers, fn {_, w} -> w[:budget_token] == token end) do
      nil -> {:reply, {:error, :stale_inference_worker}, state}
      {ref, worker} -> apply_operation(state, ref, worker, pid, operation)
    end
  end

  def handle(state, _, _, _), do: {:reply, {:error, :stale_inference_worker}, state}

  defp apply_operation(state, ref, worker, pid, :begin) do
    # A timeout can kill a provider before it releases the meter. A retry
    # may replace that dead caller, never an inference still in progress.
    busy =
      Enum.any?(state.workers, fn
        {_, %{meter: {caller, _}}} -> Process.alive?(caller)
        _ -> false
      end)

    case check(state, :admission) do
      :ok when busy ->
        {:reply, {:error, :inference_budget_busy}, state}

      :ok ->
        {:reply, :ok, put_in(state.workers[ref], Map.put(worker, :meter, {pid, %Usage{}}))}

      error ->
        {:reply, error, state}
    end
  end

  defp apply_operation(state, ref, %{meter: {pid, _}} = worker, pid, op),
    do: update_meter(state, ref, worker, op)

  defp apply_operation(state, _, _, _, _), do: {:reply, {:error, :invalid_inference_meter}, state}

  defp update_meter(state, ref, worker, :release),
    do: {:reply, :ok, put_in(state.workers[ref], Map.delete(worker, :meter))}

  defp update_meter(state, _, _, {:capabilities, cost?}) do
    if not cost? and Map.has_key?(state.inference_limits, :max_cost),
      do: {:reply, {:error, :cost_usage_required}, state},
      else: {:reply, :ok, state}
  end

  defp update_meter(state, ref, %{meter: {pid, previous}} = worker, {kind, counters, quality})
       when kind in [:progress, :finish] do
    usage = Usage.merge(previous, counters)
    totals = state.inference_usage

    missing =
      kind == :finish and
        (quality == :unavailable or missing?(state.inference_limits, counters) or
           (quality == :estimated and Map.has_key?(state.inference_limits, :max_cost)))

    totals = %{
      totals
      | total_tokens: totals.total_tokens + (tokens(usage) - tokens(previous)),
        cost: totals.cost + (usage.cost - previous.cost),
        unavailable: totals.unavailable or missing
    }

    worker =
      if kind == :finish, do: Map.delete(worker, :meter), else: %{worker | meter: {pid, usage}}

    state = put_in(state.workers[ref], worker)
    state = %{state | inference_usage: totals}
    {:reply, check(state, :consumption), state}
  end

  defp update_meter(state, _, _, _), do: {:reply, {:error, :invalid_inference_meter}, state}

  defp tokens(u), do: max(u.total_tokens, u.input_tokens + u.output_tokens)

  defp missing?(limits, raw) do
    present = fn key -> Map.has_key?(raw, key) or Map.has_key?(raw, Atom.to_string(key)) end

    (Map.has_key?(limits, :max_cost) and not present.(:cost)) or
      (Map.has_key?(limits, :max_tokens) and
         not (present.(:total_tokens) or
                (present.(:input_tokens) and present.(:output_tokens))))
  end

  defp check(state, phase) do
    usage = state.inference_usage
    limits = state.inference_limits

    cond do
      usage.unavailable ->
        {:error, :inference_usage_unavailable}

      reached?(usage.total_tokens, limits[:max_tokens], phase) ->
        {:error, {:inference_budget_exceeded, :tokens}}

      reached?(usage.cost, limits[:max_cost], phase) ->
        {:error, {:inference_budget_exceeded, :cost}}

      true ->
        :ok
    end
  end

  defp reached?(_, nil, _), do: false
  defp reached?(value, limit, :admission), do: value >= limit
  defp reached?(value, limit, :consumption), do: value > limit
end
