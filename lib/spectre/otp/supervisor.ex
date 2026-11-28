defmodule Spectre.Supervisor do
  @moduledoc "Dynamic supervisor for application-owned AgentServers."

  use DynamicSupervisor

  @spec child_spec(keyword()) :: Supervisor.child_spec()

  @doc "Starts a dynamic supervisor for AgentServers."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    DynamicSupervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl DynamicSupervisor
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc "Starts or reuses a supervised AgentServer."
  @spec summon(GenServer.server(), module(), keyword()) :: DynamicSupervisor.on_start_child()
  defdelegate summon(supervisor \\ __MODULE__, agent, opts \\ []), to: Spectre

  @doc "Stops a supervised AgentServer."
  @spec dismiss(GenServer.server(), pid()) :: :ok | {:error, term()}
  defdelegate dismiss(supervisor \\ __MODULE__, pid), to: DynamicSupervisor, as: :terminate_child
end
