defmodule Spectre do
  @moduledoc """
  OTP-native agents with declarative recognition, Server callbacks and governed acts.

  Applications use `Spectre.Stack` for installed capabilities,
  `Spectre.Agent` for recognition, and `Spectre.Server` for behaviour.
  `Spectre.Server.Runtime` owns the conversation in one GenServer. Governed
  consequences enter the host bridge `Spectre.Server.GAM` and the `ExGAM`
  kernel; a model proposal is neither authority nor proof of execution.

  The root Server can start supervised `Spectre.Activity` executions with
  their own state, workers and waits inside the same GAM Domain.

  With a Server-bound Agent and a host consumer:

      {:ok, server} = Spectre.summon(agent: MyApp.SupportAgent, consumer: self())
      {:ok, interaction_id} = Spectre.Server.input(server, "I need help")

  Responses arrive as `{Spectre.Server, server,
  {:response, interaction_id, text, metadata}}`. See the Getting Started,
  AgentServer, Stack Tools and GAM guides for complete examples and host setup.
  The [GAM manifesto](https://spectre.guide/en/governed-act-model) explains the
  authority, evidence, act and duty model.

  """

  @version "0.5.0"

  @doc """
  Returns the running Spectre library version.
  """
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  Starts an AgentServer. A subject selects its unique supervised owner.
  """
  @spec summon(keyword()) :: GenServer.on_start()
  def summon(opts) when is_list(opts) do
    agent = Keyword.get(opts, :agent)

    with :ok <- server_binding(agent) do
      case Keyword.fetch(opts, :subject) do
        {:ok, subject} ->
          Spectre.Server.Registry.ensure_started(Spectre.Server.Supervisor, agent, subject, opts)

        :error ->
          Spectre.Server.start_link(opts)
      end
    end
  end

  @doc "Starts an AgentServer under the supplied dynamic supervisor."
  @spec summon(GenServer.server(), module(), keyword()) :: DynamicSupervisor.on_start_child()
  def summon(supervisor, agent, opts) when is_atom(agent) and is_list(opts) do
    with :ok <- server_binding(agent) do
      case Keyword.fetch(opts, :subject) do
        {:ok, subject} ->
          Spectre.Server.Registry.ensure_started(supervisor, agent, subject, opts)

        :error ->
          DynamicSupervisor.start_child(
            supervisor,
            {Spectre.Server, Keyword.put(opts, :agent, agent)}
          )
      end
    end
  end

  @doc "Stops a supervised AgentServer."
  @spec dismiss(GenServer.server(), pid()) :: :ok | {:error, term()}
  defdelegate dismiss(supervisor, pid), to: DynamicSupervisor, as: :terminate_child

  defp server_binding(agent) do
    if is_atom(agent) and Code.ensure_loaded?(agent) and
         function_exported?(agent, :__spectre_server__, 0) and
         agent.__spectre_server__() not in [nil, false],
       do: :ok,
       else: {:error, {:agent_server_binding_required, agent}}
  end
end
