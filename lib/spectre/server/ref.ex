defmodule Spectre.Server.Ref do
  @moduledoc """
  Portable identity for one subject-scoped AgentServer.

  The identity combines the logical agent and subject. Existing storage keys use the same token. This value
  is safe to persist or route and intentionally contains no process location.
  """

  alias Spectre.AgentRef
  alias Spectre.Run.Value
  alias Spectre.Subject

  @schema_version 2

  @enforce_keys [:schema_version, :agent_ref, :subject, :key]
  defstruct schema_version: @schema_version, agent_ref: nil, subject: nil, key: nil

  @type t :: %__MODULE__{
          schema_version: pos_integer(),
          agent_ref: AgentRef.t(),
          subject: Subject.t(),
          key: String.t()
        }

  @doc "Returns the current storage key schema version."
  @spec schema_version() :: pos_integer()
  def schema_version, do: @schema_version

  @doc """
  Builds an AgentServer reference from logical Agent and Subject identities.
  """
  @spec new(AgentRef.t() | module(), Subject.t() | term(), keyword()) :: t()
  def new(agent, subject, opts \\ []) do
    agent_ref =
      case agent do
        %AgentRef{} ->
          AgentRef.new(agent)

        agent ->
          case Keyword.fetch(opts, :agent_id) do
            {:ok, id} -> AgentRef.new(agent, id: id)
            :error -> AgentRef.new(agent)
          end
      end

    subject = Subject.new(subject)

    key =
      Value.token(
        "instance-v2",
        {@schema_version, AgentRef.key(agent_ref), Subject.key(subject)}
      )

    %__MODULE__{
      schema_version: @schema_version,
      agent_ref: agent_ref,
      subject: subject,
      key: key
    }
  end
end
