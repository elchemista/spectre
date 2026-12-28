defmodule Spectre.Server.Runtime.Entry do
  @moduledoc false

  alias Spectre.Agent.EntryPolicy
  alias Spectre.Server.{Command, Inbox, Router}
  alias Spectre.Server.GAM.Entry, as: Permit
  alias Spectre.Server.Runtime.{Callbacks, Commands, Navigation, Transitions, Turn}

  def route(%{entry_policies: %{modes: []}} = state, key, event),
    do: Transitions.enter_route(state, key, event)

  def route(state, key, event) do
    policy = EntryPolicy.route(state.entry_policies, key)
    selected = event.routing[:route]

    cond do
      policy == :undeclared or not matches?(selected, key) ->
        denied(state, :entry, :undeclared_route, event)

      policy == :free or Map.get(event, :entry_checked, false) ->
        Transitions.enter_route(state, key, Map.delete(event, :entry_checked))

      state.foreground != nil ->
        denied(state, :entry, :pending_in_foreground, event)

      true ->
        request(state, event, :entry, policy, :route, key, false)
    end
  end

  # A custom router may supply just the key. If it also supplies a route,
  # the selected flow and scope must describe that same key.
  defp matches?(nil, _key), do: true

  defp matches?(%Spectre.Route{rule: %{flow_path: path}} = route, key) when is_list(path),
    do: List.last(path) == route.flow and Router.dispatch_key(route) == key

  defp matches?(%Spectre.Route{rule: nil} = route, key), do: Router.dispatch_key(route) == key
  defp matches?(_, _), do: false

  def navigation_policy(state, name) do
    path = if name == :chat, do: [], else: [name]
    EntryPolicy.flow(state.entry_policies, :agent, path)
  end

  def navigate(state, worker, policy, move, destination) do
    explicit = Keyword.has_key?(worker.opts, :on_result)
    request(state, worker.event, worker.tag, policy, move, destination, explicit)
  end

  defp request(state, event, tag, policy, action, destination, explicit) do
    args = %{
      "policy" => policy,
      "from" => source(state),
      "destination" => destination,
      "action" => action,
      "interaction" => event.id
    }

    command = %Command{
      kind: :propose,
      args: [Permit.operation(policy), args],
      opts: [on_result: tag]
    }

    event = event |> Map.put(:entry_request, args) |> Map.put(:phase, :commands)

    # Replace a navigate or resumed interrupt command in the same checkpoint
    # as the proposal. Recovery must never replay both.
    %{state | outbox: Map.delete(state.outbox, state.active_command), active_command: nil}
    |> Inbox.acquire_result()
    |> Turn.update_current(event)
    |> Commands.enqueue([command], event, %{explicit_on_result: explicit})
  end

  # GAM must see the interrupt's own flow and scope while it runs. For
  # entry checks, keep the last ordinary selection across repeated interrupts.
  def track_source(%{entry_policies: %{modes: []}} = state, _route), do: state

  def track_source(state, %{flow: nil, rule: %{global?: true}}),
    do: Map.put_new(state, :interrupted_route, {state.current_flow, state.current_scope})

  def track_source(state, _route), do: Map.delete(state, :interrupted_route)

  defp source(state) do
    {flow, scope} = state[:interrupted_route] || {state.current_flow, state.current_scope}
    topic = if state.navigation, do: Map.take(state.navigation, [:active, :suspended, :preferred])
    %{flow: flow, scope: scope, topic: topic}
  end

  def context(context, %{entry_request: %{"policy" => mode}}, {:spectre, :entry, mode}) do
    # protected: true applies to business effects in the selected route.
    context |> Map.put(:entry_policy, mode) |> Map.update!(:routing, &Map.delete(&1, :protected))
  end

  def context(context, _, _), do: context

  # A failed refresh belongs to the caller of resume/explain. An OTP
  # callback can request a refresh without an active input interaction.
  def complete(state, %{kind: kind} = worker, _pending, {:error, reason})
      when kind in [:resume_pending, :explain_pending],
      do: denied(state, worker.tag, reason, worker.event)

  def complete(state, worker, pending, result) do
    origin = if pending, do: pending.origin, else: worker.event
    id = if pending, do: pending.command_id, else: worker.command_id
    args = origin.entry_request
    event = continuation(origin, worker.event)

    case permit(result, id, args, state, event) do
      :ok -> enter(state, worker.tag, event, args)
      {:error, reason} -> denied(state, worker.tag, reason, event)
    end
  end

  defp permit(
         {:governed,
          %{
            act: %{class: class, candidate_identity_key: identity},
            outcome: %{status: :succeeded}
          }},
         id,
         args,
         state,
         event
       ) do
    if identity == "spectre:managed:" <> id and class == Permit.class(args["policy"]) and
         args["from"] == source(state) and is_nil(state.foreground) and
         Turn.event_id(state.current) == event.id,
       do: :ok,
       else: {:error, :stale_entry}
  end

  defp permit({kind, reason}, _, _, _, _) when kind in [:error, :consent], do: {:error, reason}
  defp permit(_, _, _, _, _), do: {:error, :not_admitted}

  # Keep the new interaction's correlation, but dispatch the original request,
  # never the text or credentials of the approval.
  defp continuation(origin, event) do
    origin
    |> Map.drop([
      :entry_request,
      :consent_proof,
      :consent_source_digest,
      :pending_snapshot,
      :target_pending
    ])
    |> Map.merge(Map.take(event || %{}, [:id, :sequence]))
  end

  defp enter(state, tag, event, %{"action" => :route, "destination" => key, "policy" => policy}) do
    if event.routing.route_key == key and EntryPolicy.route(state.entry_policies, key) == policy,
      do: Transitions.enter_route(state, key, event),
      else: denied(state, tag, :stale_entry, event)
  end

  defp enter(state, tag, event, args) do
    case Navigation.resume_entry(state, event, args) do
      {:ok, next} ->
        Callbacks.conversation(
          %{state | navigation: next},
          :handle_result,
          [tag, {:navigated, next.active}],
          event
        )

      {:error, reason} ->
        denied(state, tag, reason, event)
    end
  end

  defp denied(state, tag, reason, event) do
    # In particular, never dispatch even a result callback to a denied Flow Port.
    event = if tag == :entry and not is_nil(event), do: %{event | routing: %{}}, else: event
    Callbacks.conversation(state, :handle_result, [tag, {:error, {:entry_denied, reason}}], event)
  end
end
