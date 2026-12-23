defmodule Spectre.Server.Runtime.Waits do
  @moduledoc false

  # Maintains the foreground wait, deadlines and scheduled close timers together.
  alias Spectre.Server.{ActivityBinding, Checkpoint, InputWait, PendingLifecycle, Runtime}
  alias Spectre.Server.Runtime.{Notifications, Pending, Workers}

  def configure_input_wait(state, %{status: :foreground} = pending, opts, event) do
    if Pending.targeted_input_wait?(state, opts, event) do
      status = if is_nil(opts[:accept]), do: :background, else: :foreground
      InputWait.put(%{pending | status: status}, state.active_command, opts)
    else
      pending
    end
  end

  def configure_input_wait(_state, pending, _opts, _event), do: pending

  def publish_input_wait(state, %{input_wait: wait}) do
    state = Checkpoint.save(state)

    case state.activity do
      %{revision: revision} -> ActivityBinding.report(state, {:waiting_input, revision, wait})
      nil -> Notifications.emit(state, {:waiting_input, InputWait.public(wait)})
    end

    state
  end

  # Its timer worker keeps the command outstanding. Save the original deadline
  # now, since other work may delay the next checkpoint.
  def publish_input_wait(state, _pending), do: Checkpoint.save(state)

  def suspend(state, id) do
    pending = Map.fetch!(state.pending, id)

    %{
      state
      | pending: Map.put(state.pending, id, %{pending | status: :suspended}),
        foreground: if(state.foreground == id, do: nil, else: state.foreground)
    }
  end

  def delete(state, id) do
    with %{presentation: %{ref: ref}} <- state.pending[id],
         do: ActivityBinding.report(state, {:closed, ref})

    with %{input_wait: %{id: ref}} <- state.pending[id],
         do: ActivityBinding.report(state, {:closed_input, ref})

    state = cancel_pending_timer(state, id)
    state = cancel_close_timer(state, id)

    %{
      state
      | pending: Map.delete(state.pending, id),
        foreground: if(state.foreground == id, do: nil, else: state.foreground)
    }
  end

  def arm_timer(state, %{kind: :consent, expires_at: deadline} = pending)
      when is_integer(deadline) do
    state = cancel_pending_timer(state, pending.id)
    ref = make_ref()

    timer =
      Process.send_after(
        self(),
        {Runtime, ref, :expire_pending, pending.id},
        max(0, deadline - System.system_time(:millisecond))
      )

    entry = %{id: pending.id, revision: Map.get(pending, :revision, 1), timer: timer}
    %{state | pending_timers: Map.put(state.pending_timers, ref, entry)}
  end

  def arm_timer(state, _pending), do: state

  def cancel_pending_timer(state, id) do
    {cancelled, keep} =
      Enum.split_with(state.pending_timers, fn {_ref, entry} -> entry.id == id end)

    Enum.each(cancelled, fn {_ref, entry} -> Workers.cancel_timer(entry.timer) end)
    %{state | pending_timers: Map.new(keep)}
  end

  def reconcile_close_timers(state) do
    state =
      Enum.reduce(state.close_timers, state, fn {_ref, timer}, state ->
        if get_in(state.pending, [timer.id, :close_schedule, :command_id]) != timer.schedule_id,
          do: cancel_close_timer(state, timer.id),
          else: state
      end)

    Enum.reduce(state.pending, state, fn {_id, pending}, state ->
      arm_close_timer(state, pending)
    end)
  end

  defp arm_close_timer(state, %{close_schedule: %{fired: true}}), do: state
  defp arm_close_timer(state, %{close_schedule: %{timer_owner: :application}}), do: state

  defp arm_close_timer(state, %{close_schedule: schedule} = pending) do
    active =
      Enum.any?(state.close_timers, fn {_ref, timer} ->
        timer.schedule_id == schedule.command_id and not timer.cancelled
      end)

    if active or PendingLifecycle.active?(state, pending.id) do
      state
    else
      ref = make_ref()

      timer_ref =
        Process.send_after(
          self(),
          {Runtime, ref, :close_pending},
          max(0, schedule.deadline - System.system_time(:millisecond))
        )

      timer = %{
        id: pending.id,
        schedule_id: schedule.command_id,
        revision: schedule.revision,
        deadline: schedule.deadline,
        reason: schedule.reason,
        policy_ref: schedule.policy_ref,
        timer: timer_ref,
        cancelled: false,
        created_at: System.monotonic_time()
      }

      %{state | close_timers: Map.put(state.close_timers, ref, timer)}
    end
  end

  defp arm_close_timer(state, _pending), do: state

  def cancel_close_timer(state, id) do
    timers =
      Map.new(state.close_timers, fn {ref, timer} ->
        if timer.id == id do
          Workers.cancel_timer(timer.timer)
          {ref, %{timer | timer: nil, cancelled: true}}
        else
          {ref, timer}
        end
      end)

    {cancelled, active} = Enum.split_with(timers, fn {_ref, timer} -> timer.cancelled end)

    retained =
      cancelled
      |> Enum.sort_by(fn {_ref, value} -> value.created_at end)
      |> Enum.take(-256)
      |> Kernel.++(active)
      |> Map.new()

    %{state | close_timers: retained}
  end

  def resolving_pending?(state) do
    case Map.get(state.pending, state.foreground) do
      %{status: :resolving} -> true
      _ -> false
    end
  end
end
