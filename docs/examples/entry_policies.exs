# mix run docs/examples/entry_policies.exs
defmodule MyApp.YachtServer do
  use Spectre.Server

  def handle_flow({:information, :prices}, _, ctx), do: respond(ctx, "Tours start at EUR 80.")
  def handle_flow({:booking, :availability}, _, ctx), do: respond(ctx, "Two seats are available.")

  def handle_flow({:payments, :refund}, _, ctx),
    do: respond(ctx, "Refund form opened. No money has moved.")

  def handle_flow({flow, route}, _, ctx), do: respond(ctx, "Opened #{flow} / #{route}.")
  def handle_flow(:unmatched, _, ctx), do: respond(ctx, "Try prices, availability or refund.")

  def handle_result(:entry, {:error, {:entry_denied, :rejected}}, ctx),
    do: respond(ctx, "Staying in booking. The refund form is closed.")

  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule MyApp.YachtAgent do
  use Spectre.Agent, server: MyApp.YachtServer
  router(strategies: [:regex], log_decisions: false)
  entry_policy(:free)

  flow :information do
    on(:prices, regex: ~r/^prices$/)
    on(:services, regex: ~r/^services$/)
  end

  flow :booking, entry_policy: :governed do
    on(:availability, regex: ~r/^availability$/)
    on(:reservation, regex: ~r/^reserve$/)
    on(:cancellation, regex: ~r/^cancel booking$/, entry_policy: :confirm)
  end

  flow :payments, entry_policy: :confirm do
    on(:checkout, regex: ~r/^pay$/)
    on(:refund, regex: ~r/^refund$/)
  end
end

defmodule MyApp.Terminal do
  alias Spectre.Server

  def ask(server, text) do
    IO.puts("\n> #{text}")
    {:ok, id} = Server.input(server, text)
    reply(server, id)
  end

  defp reply(server, id) do
    receive do
      {Server, ^server, {:response, ^id, text, _}} ->
        IO.puts(text)

      {Server.GAM.Managed, _owner, {:presentation, material}} ->
        ref = material["presentation_ref"]
        IO.puts(material["rendered_payload"])
        :ok = Server.presented(server, ref)
        decide(server, id, ref)
    after
      5_000 -> raise "No reply or presentation"
    end
  end

  defp decide(server, id, ref) do
    receive do
      {Server, ^server, {:pending, ^id, _}} ->
        answer = IO.gets("Type yes to open the form or no to stay here. ")

        choice =
          if is_binary(answer) and String.trim(answer) == "yes", do: :confirm, else: :reject

        # This request belongs to the Root. The reply uses the decision's ID.
        {:ok, decision_id} = Server.decide(server, nil, ref, choice)
        reply(server, decision_id)
    after
      5_000 -> raise "No pending entry"
    end
  end
end

Mix.Task.run("spectre.routes", ["MyApp.YachtAgent", "--tree"])

{:ok, server} =
  Spectre.Server.start_link(
    agent: MyApp.YachtAgent,
    consumer: self(),
    identity: %{subject: "local-demo"}
  )

for text <- ["prices", "availability", "refund"], do: MyApp.Terminal.ask(server, text)
GenServer.stop(server)
