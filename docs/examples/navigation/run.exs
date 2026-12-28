# mix run docs/examples/navigation/run.exs
defmodule Yacht.Output do
  @behaviour Spectre.Flow.Navigation.Decoder

  @impl true
  def decode(text) do
    case JSON.decode(text) do
      {:ok, %{"enter" => id} = message} when map_size(message) == 1 and is_binary(id) ->
        {:navigate, {:enter, id}}

      {:ok, %{"resume" => id} = message} when map_size(message) == 1 and is_binary(id) ->
        {:navigate, {:resume, id}}

      {:ok, %{"leave" => true} = message} when map_size(message) == 1 ->
        {:navigate, :leave}

      _ ->
        if String.contains?(text, ["{", "}"]), do: {:error, :invalid_control}, else: :reply
    end
  end
end

defmodule Yacht.Model do
  # Deterministic responses for a local walkthrough. Replace this module
  # with the application's completion provider for live conversations.
  def complete(prompt, _opts) do
    cond do
      prompt =~ "Topic chat" ->
        {:ok, ~s({"enter":"booking"})}

      prompt =~ "Topic booking" and prompt =~ "Dogs?" ->
        {:ok, ~s({"enter":"policies"})}

      prompt =~ "Topic policies" and prompt =~ "Back to booking" ->
        {:ok, ~s({"resume":"booking"})}

      prompt =~ "Topic policies" ->
        {:ok, "Dogs are welcome on our private tours."}

      prompt =~ "Passengers 8" ->
        {:ok, "For eight passengers, which day would you like?"}
    end
  end
end

defmodule Yacht.Server do
  use Spectre.Server, prompt_root: Path.join(__DIR__, "prompts")

  def handle_flow(:unmatched, %{text: "A boat for eight"}, ctx),
    do: ctx |> assign(:booking, %{passengers: 8}) |> chat()

  def handle_flow(:unmatched, _, ctx), do: chat(ctx)

  defp chat(ctx),
    do: generate(ctx, ctx.navigation.prompt, navigation: Yacht.Output, on_result: :chat)

  def handle_result(:chat, {:navigate, move}, ctx), do: navigate(ctx, move)
  def handle_result(:navigate, {:navigated, _}, ctx), do: chat(ctx)
  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule Yacht.Agent do
  use Spectre.Agent, server: Yacht.Server
  model(Yacht.Model)
  router(strategies: [:regex], semantic_cache?: false)

  flow :booking, navigation: [description: "Boat reservations", prompt: :booking] do
    on(:availability)
  end

  flow :policies, navigation: [description: "Onboard rules", prompt: :policies, mode: :push] do
    on(:pets)
  end
end

alias Spectre.Server
{:ok, pid} = Server.start_link(agent: Yacht.Agent, consumer: self())

for {input, topic, stack} <- [
      {"A boat for eight", :booking, [:chat]},
      {"Dogs?", :policies, [:chat, :booking]},
      {"Back to booking", :booking, [:chat]}
    ] do
  {:ok, id} = Server.input(pid, input)

  receive do
    {Server, ^pid, {:response, ^id, text, _}} ->
      %{navigation: %{active: ^topic, suspended: ^stack}} = Server.status(pid)
      IO.puts("[#{topic}] #{text}")
  after
    5_000 -> raise "missing reply"
  end
end

GenServer.stop(pid)
