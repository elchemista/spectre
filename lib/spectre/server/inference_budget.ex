defmodule Spectre.Server.InferenceBudget do
  @moduledoc false

  alias Spectre.Inference.Usage

  # Only the owning Runtime mutates counters. The worker reference never enters
  # adapter options, an outbox command or a checkpoint.
  def bind(owner, ref), do: Process.put(__MODULE__, {owner, ref})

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
      finish(binding, fun.())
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

  def handle(state, ref, pid, operation) do
    case Map.get(state.workers, ref) do
      %{pid: ^pid} = worker -> apply_operation(state, ref, worker, operation)
      _ -> {:reply, {:error, :stale_inference_worker}, state}
    end
  end

  defp apply_operation(state, ref, worker, :begin) do
    # Do not let two simultaneous requests spend the same remaining allowance.
    busy = Enum.any?(state.workers, fn {_, w} -> Map.has_key?(w, :meter) end)

    case check(state, :admission) do
      :ok ->
        if busy do
          {:reply, {:error, :inference_budget_busy}, state}
        else
          {:reply, :ok, put_in(state.workers[ref], Map.put(worker, :meter, %Usage{}))}
        end

      error ->
        {:reply, error, state}
    end
  end

  defp apply_operation(state, ref, worker, :release),
    do: {:reply, :ok, put_in(state.workers[ref], Map.delete(worker, :meter))}

  defp apply_operation(state, _, _, {:capabilities, cost?}) do
    if not cost? and Map.has_key?(state.inference_limits, :max_cost),
      do: {:reply, {:error, :cost_usage_required}, state},
      else: {:reply, :ok, state}
  end

  defp apply_operation(state, ref, %{meter: previous} = worker, {kind, counters, quality})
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

    worker = if kind == :finish, do: Map.delete(worker, :meter), else: %{worker | meter: usage}
    state = put_in(state.workers[ref], worker)
    state = %{state | inference_usage: totals}
    {:reply, check(state, :consumption), state}
  end

  defp apply_operation(state, _, _, _), do: {:reply, {:error, :invalid_inference_meter}, state}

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
