defmodule Spectre.Server.Activities.Prompts do
  @moduledoc false

  alias Spectre.Server.{Activities, GAM.Managed, InputWait, TaskSupervisor}
  alias Spectre.Server.Activities.{Events, Session}

  @spec presentation(map(), String.t()) ::
          {:ok, pid(), reference(), non_neg_integer()} | {:error, :superseded} | :error
  def presentation(state, ref) do
    with %{ref: activity, revision: revision} <- state.presentations[ref],
         %{status: :running, pid: pid, revision: ^revision, transition: nil} <-
           state.entries[activity],
         true <- is_pid(pid) do
      {:ok, pid, state.activity_control, revision}
    else
      _ -> if retired_presentation?(state, ref), do: {:error, :superseded}, else: :error
    end
  end

  @spec input(map(), term(), Spectre.Input.t()) ::
          {:reply, :ok | :unmatched | {:error, atom()}, map()}
  def input(state, nil, input) do
    with {ref, id} <- state.input_focus,
         %{revision: revision, accept: matcher} <- get_in(state.input_waits, [ref, id]),
         true <- InputWait.matches?(matcher, input.text),
         {pid, activity_revision} <- input_recipient(state, ref, {id, revision}) do
      deliver_input(state, ref, pid, activity_revision, {id, revision}, input)
    else
      _ -> {:reply, :unmatched, set_input_focus(state, nil)}
    end
  end

  def input(state, {ref, target}, input) do
    case input_recipient(state, ref, target) do
      {pid, revision} -> deliver_input(state, ref, pid, revision, target, input)
      nil -> {:reply, {:error, :stale_pending}, state}
    end
  end

  def input(state, _, _), do: {:reply, {:error, :untrusted_activity_transport}, state}

  @spec report(map(), String.t(), map(), term()) :: map()
  def report(state, ref, entry, {:pending, presentation, show_ref}) do
    state = Events.emit(state, ref, entry, {:pending, presentation})

    binding = %{ref: ref, revision: entry.revision, show_ref: show_ref}
    Session.record(state, {{:presentation, presentation}, binding})
    put_in(state.presentations[presentation], binding)
  end

  def report(state, _ref, _entry, {:closed, presentation}) do
    Session.erase(state, {:presentation, presentation})
    %{state | presentations: Map.delete(state.presentations, presentation)}
  end

  def report(state, _ref, _entry, {:close_stale, show_ref}) do
    close_show(state, show_ref)
    state
  end

  def report(state, ref, %{revision: revision} = entry, {:waiting_input, revision, wait}) do
    if get_in(state.input_waits, [ref, wait.id]) == wait do
      state
    else
      waits = Map.put(Map.get(state.input_waits, ref, %{}), wait.id, wait)
      focus = if wait.accept, do: {ref, wait.id}, else: state.input_focus

      state
      |> set_input_waits(ref, waits, focus)
      |> Events.emit(ref, entry, {:waiting_input, InputWait.public(wait)})
    end
  end

  def report(state, ref, _entry, {:closed_input, id}), do: clear_input(state, ref, id)

  def report(state, _ref, _entry, _event), do: state

  @spec clear(map(), String.t()) :: map()
  def clear(state, ref) do
    state |> clear_presentations(ref) |> clear_input(ref)
  end

  defp clear_presentations(state, ref) do
    {closed, open} = Enum.split_with(state.presentations, fn {_, data} -> data.ref == ref end)

    if closed == [] do
      state
    else
      refs = Enum.map(closed, &elem(&1, 0))
      Session.record(state, {{:retired_presentations, ref}, refs})

      Enum.each(closed, fn {presentation, data} ->
        Session.erase(state, {:presentation, presentation})
        close_show(state, data.show_ref)
      end)

      retired = Map.put(state.retired_presentations, ref, refs)
      %{state | presentations: Map.new(open), retired_presentations: retired}
    end
  end

  defp retired_presentation?(state, ref),
    do:
      Enum.any?(state.retired_presentations, fn {_, refs} -> ref in refs end) or
        match?(%{ref: activity} when not is_nil(activity), state.presentations[ref])

  defp input_recipient(state, ref, {id, revision}) do
    with %{status: :running, transition: nil, pid: pid, revision: current} <- state.entries[ref],
         %{revision: ^revision} = wait <- get_in(state.input_waits, [ref, id]),
         true <- is_pid(pid) and Process.alive?(pid) and InputWait.live?(wait) do
      {pid, current}
    else
      _ -> nil
    end
  end

  defp deliver_input(state, ref, pid, revision, {id, _} = target, input) do
    send(pid, {Activities, state.activity_control, :reply_input, revision, target, input})
    {:reply, :ok, clear_input(state, ref, id)}
  end

  defp clear_input(state, ref) do
    focus = if match?({^ref, _}, state.input_focus), do: nil, else: state.input_focus
    set_input_waits(state, ref, %{}, focus)
  end

  defp clear_input(state, ref, id) do
    waits = Map.delete(Map.get(state.input_waits, ref, %{}), id)
    focus = if state.input_focus == {ref, id}, do: nil, else: state.input_focus
    set_input_waits(state, ref, waits, focus)
  end

  defp set_input_waits(state, ref, waits, focus) do
    state = set_input_focus(state, focus)

    if map_size(waits) == 0 do
      Session.erase(state, {:waits, ref})
      %{state | input_waits: Map.delete(state.input_waits, ref)}
    else
      Session.record(state, {{:waits, ref}, waits})
      put_in(state.input_waits[ref], waits)
    end
  end

  defp set_input_focus(%{input_focus: focus} = state, focus), do: state

  defp set_input_focus(state, focus) do
    Session.record(state, {:input_focus, focus})
    %{state | input_focus: focus}
  end

  defp close_show(%{managed: managed, activity_control: control}, show) when is_binary(show),
    do:
      Task.Supervisor.start_child(TaskSupervisor, fn ->
        Managed.close_activity_show(managed, control, show)
      end)

  defp close_show(_state, _show), do: :ok
end
