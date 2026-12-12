defmodule Spectre.Server.Runtime.Notifications do
  @moduledoc false

  # Routes output to the consumer or the owning Activity with its session fence.
  alias Spectre.Server.{Activities, ActivityBinding, Runtime}

  @doc false
  @spec notify_consumer(pid() | nil, pid(), term(), binary() | nil) :: term()
  def notify_consumer(consumer, runtime, event, session) when is_pid(consumer) do
    if session,
      do: send(consumer, {Runtime, session, :activity_mount_event, runtime, event}),
      else: send(consumer, {Spectre.Server, runtime, event})
  end

  def notify_consumer(_, _, _, _), do: :ok

  @doc false
  @spec notify_service(map(), term()) :: term()
  def notify_service(%{activity_output: sink}, event) when not is_nil(sink),
    do: Activities.output(sink, event)

  def notify_service(%{activity: activity}, _event) when not is_nil(activity), do: :ok

  def notify_service(context, event),
    do:
      notify_consumer(
        context.consumer,
        context[:runtime],
        event,
        if(context[:activity_mount], do: context[:session])
      )

  def emit(%{opts: opts, activity: %{}, consumer: pid} = state, event) when is_pid(pid) do
    if opts[:activity_mount] do
      identity = Map.put(ActivityBinding.public(state), :type, {:mount, opts[:activity_mount].id})
      notify_consumer(pid, self(), {:activity_output, identity, event}, state.submission_epoch)
    else
      notify_activity(state, event)
    end
  end

  def emit(%{consumer: pid} = state, event) when is_pid(pid),
    do:
      notify_consumer(
        pid,
        self(),
        event,
        if(Keyword.has_key?(state.opts, :activity_mount), do: state.submission_epoch)
      )

  def emit(_, _), do: :ok

  defp notify_activity(state, event) do
    if sink = ActivityBinding.output_sink(state), do: Activities.output(sink, event)
  end

  # The consumer does not ACK the public API. Shed lossy Activity output when
  # a local consumer is behind, independently of Root lifecycle delivery.
  def activity_output_consumer_ready?(pid) when is_pid(pid) and node(pid) == node() do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, count} -> count < 256
      nil -> false
    end
  end

  def activity_output_consumer_ready?(pid), do: is_pid(pid)
end
