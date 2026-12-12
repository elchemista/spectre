defmodule Spectre.Server.Runtime.ActivityControl do
  @moduledoc false

  # Authorizes Root control requests and handles Activity revision changes.
  alias Spectre.Server.{Activities, ActivityBinding, Checkpoint}
  alias Spectre.Server.Runtime.{Waits, Workers}

  def query(state, caller, opts, query, fallback) do
    with true <- activity_caller?(state, caller),
         :ok <- ActivityBinding.validate_control_opts(opts),
         :ok <- activity_controls_available(state),
         {:ok, {owner, _}} <- ActivityBinding.query_owner(state) do
      query.(owner)
    else
      false -> {:error, :activity_not_authorized}
      {:ok, nil} -> fallback
      error -> error
    end
  catch
    :exit, _ -> {:error, :activity_owner_unavailable}
  end

  defp activity_caller?(state, caller),
    do:
      is_nil(state.activity) and not Keyword.has_key?(state.opts, :activity_mount) and
        (caller == state.consumer or caller in Keyword.get(state.opts, :submitters, []))

  defp activity_controls_available(%{reset_request: nil}), do: :ok
  defp activity_controls_available(_state), do: {:error, :reset_busy}

  def request(state, caller, target, action, opts) do
    with :ok <- ActivityBinding.validate_signal(action),
         :ok <- Checkpoint.validate_value(action),
         {:ok, request} <-
           query(
             state,
             caller,
             opts,
             &submit_activity_control(&1, target, action, opts),
             {:error, :unknown_activity}
           ) do
      {:reply, {:ok, request}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def accept_input(state, caller, ref, target, value) do
    input = Spectre.Input.new(value)

    with true <- activity_caller?(state, caller),
         :ok <- activity_controls_available(state),
         :ok <- Spectre.Input.validate(input),
         {:ok, {owner, _}} <- ActivityBinding.query_owner(state),
         :ok <- Activities.input(owner, {ref, target}, %{input | raw: nil}) do
      {:reply, {:ok, Spectre.Identity.uuid7()}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:ok, nil} -> {:reply, {:error, :stale_pending}, state}
      false -> {:reply, {:error, :activity_input_not_authorized}, state}
    end
  end

  defp submit_activity_control(owner, target, action, opts) do
    with {:ok, %{ref: ref, revision: revision}} <- Activities.view(owner, target) do
      id = Spectre.Identity.uuid7()

      :ok =
        Activities.submit(owner, ref, id, action, Keyword.put_new(opts, :if_revision, revision))

      {:ok, id}
    end
  end

  def defer(state, message),
    do: update_in(state.activity.deferred, &[message | &1])

  def finish(state, result) do
    if state.activity.finishing or ActivityBinding.finish(state, result) == :superseded do
      state
    else
      send(self(), {Activities, state.activity.token, :stop})
      put_in(state.activity.finishing, true)
    end
  end

  def resume(%{activity: activity} = state, revision) do
    Enum.each(Enum.reverse(activity.deferred), &send(self(), &1))
    state = %{state | activity: %{activity | paused: false, deferred: []}}

    if revision == activity.revision do
      state
    else
      state = retire_activity_pending(state)
      %{state | activity: %{state.activity | revision: revision, steps: 0, idle_notified: false}}
    end
  end

  defp retire_activity_pending(state) do
    {waits, workers} = Enum.split_with(state.workers, fn {_, w} -> w.kind == :await_reply end)
    Enum.each(waits, fn {_, worker} -> Workers.cancel_timer(worker.timer) end)
    outbox = Map.drop(state.outbox, Enum.map(waits, fn {_, worker} -> worker.command_id end))

    Enum.reduce(Map.keys(state.pending), %{state | workers: Map.new(workers), outbox: outbox}, fn
      id, state -> Waits.delete(state, id)
    end)
  end

  def check_idle(
        %{activity: %{ready: true, paused: false, finishing: false, idle_notified: false}} =
          state
      )
      when map_size(state.workers) == 0 and map_size(state.pending) == 0 and
             map_size(state.outbox) == 0 and map_size(state.inbox) == 0 do
    policy = Keyword.get(state.opts, :activity_idle, :notify)

    if policy != :keep and :queue.is_empty(state.queue) and
         not ActivityBinding.awaiting_children?(state),
       do: activity_idle(state, policy),
       else: state
  end

  def check_idle(state), do: state

  defp activity_idle(state, :fail), do: finish(state, {:failed, :activity_idle})

  defp activity_idle(state, :notify) do
    ActivityBinding.report(state, {:idle, state.activity.revision})
    put_in(state.activity.idle_notified, true)
  end

  def show_ref(%{show: %{primary: %{act: %{ref: ref}}}}), do: ref
  def show_ref(_data), do: nil
end
