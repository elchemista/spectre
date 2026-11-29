# Run from the Spectre checkout with mix run docs/examples/parcel_support.exs.
defmodule ParcelSupport.Triage do
  use Spectre.Router.Adapter, id: :triage, strength: :strong

  # Each question has a yes edge and a no edge. Leaves name declared routes.
  @questions %{
    parcel: {"parcel", :damaged, :unknown},
    damaged: {"damaged", :damage_case, :late},
    late: {"late", :delivery_case, :unknown}
  }

  @impl true
  def evaluate(%{text: text, rules: rules}) do
    leaf = walk(:parcel, String.downcase(text))

    case Enum.find(rules, &(&1.label == leaf)) do
      nil -> :skip
      rule -> {:ok, result(rule, 1.0)}
    end
  end

  defp walk(node, text) do
    case Map.fetch(@questions, node) do
      {:ok, {word, yes, no}} ->
        next = if String.contains?(text, word), do: yes, else: no
        walk(next, text)

      :error ->
        node
    end
  end
end

defmodule ParcelSupport.Case do
  use Spectre.Activity

  @impl true
  def handle_start(%{issue: issue}, ctx) do
    ctx |> assign(:issue, issue) |> message_parent({:opened, issue})
  end

  @impl true
  def handle_signal({:resolve, finding}, ctx),
    do: complete(ctx, %{issue: ctx.assigns.issue, finding: finding})

  def handle_signal(other, ctx), do: super(other, ctx)
end

defmodule ParcelSupport.Stack do
  use Spectre.Stack
  activity(:parcel_case, ParcelSupport.Case, tools: [])
end

defmodule ParcelSupport.Server do
  use Spectre.Server

  def handle_flow({:support, :status}, _input, ctx), do: respond(ctx, "Support is online.")

  def handle_flow({:support, issue}, _input, ctx) when issue in [:damage_case, :delivery_case],
    do: start_activity(ctx, :parcel_case, %{issue: issue})

  def handle_flow(key, input, ctx), do: super(key, input, ctx)
end

defmodule ParcelSupport.Agent do
  use Spectre.Agent, stack: ParcelSupport.Stack, server: ParcelSupport.Server
  router(strategies: [:regex, ParcelSupport.Triage])

  flow :support do
    on(:status, regex: ~r/^status$/i)
    on(:damage_case, triage: true)
    on(:delivery_case, triage: true)
  end
end

defmodule ParcelSupport.Example do
  alias Spectre.Server

  def run do
    {:ok, root} = Server.start_link(agent: ParcelSupport.Agent, consumer: self())

    try do
      damaged = open_case(root, "My parcel arrived damaged", :damage_case)
      late = open_case(root, "My parcel is late", :delivery_case)
      true = damaged != late
      {:ok, turn} = Server.input(root, "status")

      receive do
        {Server, ^root, {:response, ^turn, text, _}} -> IO.puts(text)
      after
        5_000 -> raise "Root did not answer while both cases were open"
      end

      {:ok, _} = Server.signal_activity(root, damaged, {:resolve, "Photo received"})

      receive do
        {Server, ^root, {:activity, %{ref: ^damaged}, {:completed, %{finding: finding}}}} ->
          IO.puts("Damage case closed: #{finding}")
      after
        5_000 -> raise "Damage case did not complete"
      end

      {:ok, _} = Server.cancel_activity(root, late)

      receive do
        {Server, ^root, {:activity, %{ref: ^late}, :cancelled}} ->
          IO.puts("Delivery case cancelled")
      after
        5_000 -> raise "Delivery case did not stop"
      end
    after
      GenServer.stop(root)
    end
  end

  defp open_case(root, text, issue) do
    {:ok, _} = Server.input(root, text)

    receive do
      {Server, ^root, {:activity, %{ref: ref}, {:message, {:opened, ^issue}}}} ->
        IO.puts("Opened #{issue} (#{ref})")
        ref
    after
      5_000 -> raise "Case did not open for #{inspect(text)}"
    end
  end
end

ParcelSupport.Example.run()
