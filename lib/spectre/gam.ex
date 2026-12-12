defmodule Spectre.GAM do
  @moduledoc """
  Host-facing governance operations for an AgentServer.

  Storage integrations use `Spectre.GAM.History` and `Spectre.GAM.Projection`.
  """

  alias ExGAM.Proposal.Result, as: ProposalResult

  @doc "Returns the version of the governance engine used by Spectre."
  def engine_version, do: to_string(Application.spec(:ex_gam, :vsn))

  @doc "Records evidence through the ingress adapter of an authenticated governance scope."
  defdelegate observe(scope, input), to: ExGAM

  @doc """
  Submits an operation from a trusted application process to an AgentServer.

  This uses the same operation catalog, `handle_action/2`, GAM admission,
  confirmation and result callbacks as `Spectre.Server.propose/4`. The caller
  must be the Server's configured consumer or one of its startup `:submitters`
  PIDs. Submission never constitutes user consent.

  Returns `{:ok, command_id}` after acquisition, not after execution. The result
  is delivered to `handle_result/3` under `:on_result` (default `:submission`).
  `:on_result`, `:confirmation` and an optional `:key` are accepted. A busy Server
  returns `{:error, :busy}` without acquiring an operation; callers may retry
  that rejected submission. An acquired operation must not be blindly retried.
  Mounted Activities receive work through their parent rather than this API.

  A `:key` is a nonempty string of at most 256 bytes. Retrying the same key and
  request returns the original command ID. Changing the request returns a
  conflict. When an operation defines `idempotency_key: {:field, "request_id"}`,
  supply that field in the arguments and omit `:key`. If an Activity already
  claimed the same operation and arguments, the caller gets its command ID.
  A retry does not schedule another result callback. Option order and an
  explicit default `on_result: :submission` do not change the request.

  Keys are acquired atomically with the command checkpoint. The Server retains
  about `:submission_hot_keys` recent entries (default 1000) before packing older
  ones. All keys count toward `:submission_capacity` (default 4096). At capacity
  the Server still recognizes retries and accepts unkeyed work. The guarantee
  lasts as long as the configured store. External delivery needs its own checks.
  """
  @spec submit(GenServer.server(), atom() | binary() | tuple(), map(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  def submit(server, operation, arguments, opts \\ []) do
    GenServer.call(server, {Spectre.Server.Runtime, :submit, operation, arguments, opts})
  end

  @doc """
  Looks up a managed operation by the original command ID. Only the root
  consumer can read it. The status describes the registered effect. A separate
  business result, if any, belongs to the application's adapter.
  """
  @spec status(GenServer.server(), binary()) :: {:ok, map()} | {:error, term()}
  def status(server, id) when is_binary(id) and byte_size(id) in 1..256,
    do: GenServer.call(server, {Spectre.Server.Runtime, :managed_read, :status, id})

  def status(_, _), do: {:error, :invalid_command_id}

  @doc """
  Observes a single uncertain Attempt by command ID. Returns the current status
  for other states. Never proposes, re-executes, confirms or closes a Duty.
  """
  @spec recover(GenServer.server(), binary()) :: {:ok, map()} | {:error, term()}
  def recover(server, id) do
    case status(server, id) do
      {:ok, %{status: :uncertain, attempt_ref: ref}} when is_binary(ref) ->
        with {:ok, _} <- reconcile(server, ref), do: status(server, id)

      other ->
        other
    end
  end

  @doc "Reads an explicitly configured meter. Ordinary operations need no meter."
  @spec balance(GenServer.server(), atom() | binary()) :: {:ok, map()} | {:error, term()}
  def balance(server, name)
      when (is_atom(name) and name not in [nil, true, false]) or
             (is_binary(name) and name != ""),
      do: GenServer.call(server, {Spectre.Server.Runtime, :managed_read, :balance, name})

  def balance(_, _), do: {:error, :invalid_meter}

  @doc """
  Asks the registered observer for a late receipt for this exact Attempt.
  Only the Root consumer may request it. Repeated calls return the definitive
  Outcome. Review and disposition of an open Duty remain independent.
  """
  @spec reconcile(GenServer.server(), binary()) :: {:ok, ExGAM.Outcome.t()} | {:error, term()}
  def reconcile(server, attempt_ref),
    do: GenServer.call(server, {Spectre.Server.Runtime, :reconcile, attempt_ref}, 20_000)

  @doc """
  Revokes an AgentServer's application mandate through the existing GAM kernel.

  Only the root Server's configured consumer may request revocation. This is
  forward-only: existing Acts, Outcomes and Duties remain in the ledger. A
  restart does not restore the revoked authority.
  """
  @spec revoke(GenServer.server()) :: {:ok, ProposalResult.t()} | {:error, term()}
  def revoke(server), do: GenServer.call(server, {Spectre.Server.Runtime, :revoke})

  @doc """
  Proposes disposition of an AgentServer Duty through its independent reviewer.

  Only the process configured in `gam: [reviewer: [identity: ..., consumer: pid]]`
  may call this function. The normal agent consumer and external submitters do
  not gain reviewer authority. Spectre builds the proposal against the exact
  current Duty opening; the kernel checks its authority, supporting records and
  independence before recording any disposition.

  `:supporting_refs` must name nonempty existing Evidence, Outcome or Act refs.
  `:meter_resolution` defaults to `:none`. Disposition retains the original
  cause and history; it does not turn an uncertain effect into a successful one.
  """
  @spec resolve_duty(GenServer.server(), binary(), ExGAM.Duty.Disposition.kind(), keyword()) ::
          {:ok, ProposalResult.t()} | {:error, term()}
  def resolve_duty(server, duty_ref, kind, opts \\ []) do
    GenServer.call(server, {Spectre.Server.Runtime, :resolve_duty, duty_ref, kind, opts})
  end

  @doc "Counts retained external submission keys. At 80% the status changes to :warning."
  @spec submission_capacity(GenServer.server()) :: {:ok, map()} | {:error, atom()}
  def submission_capacity(server),
    do: GenServer.call(server, {Spectre.Server.Runtime, :submission_capacity})
end
