defmodule Spectre.Server.GAM.Managed.Idempotency do
  @moduledoc false

  alias ExGAM.Canonical.Value
  alias Spectre.Server.GAM.Managed.Limits
  alias Spectre.Server.Store.Port

  # Explicit caller keys and configured operation identities occupy disjoint namespaces.
  def key(settings, operation, args, opts) do
    case Keyword.fetch(settings, :idempotency_key) do
      :error ->
        {:ok, opts[:key]}

      {:ok, {:field, field}} ->
        with false <- Keyword.has_key?(opts, :key),
             {:ok, id} <- Limits.field(args, field),
             true <- (is_binary(id) and byte_size(id) in 1..256) or is_integer(id) do
          {:ok, {:operation, Value.digest!({operation, id})}}
        else
          _ -> {:error, :invalid_idempotency_key}
        end
    end
  end

  # Root, Activity and tool proposals use the same domain-owned coordination
  # store. Only a digest and the original command reference survive the call.
  def claim(config, context, args) do
    operation = context.managed_operation
    host = context.managed
    settings = host.effects[operation].settings

    case key(settings, operation, args, []) do
      {:ok, {:operation, digest}} ->
        reserve(
          config[:store],
          host.refs.domain,
          digest,
          context.command_id,
          Value.digest!({operation, args})
        )

      {:ok, nil} ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp reserve(store, domain, digest, command_id, fingerprint) do
    ref = {:spectre_operation, domain, digest}
    value = %{id: command_id, fingerprint: fingerprint}

    case Port.put_new(store, ref, value) do
      {:ok, _} -> :ok
      {:error, :exists} -> existing(store, ref, value)
      {:error, _} = error -> error
    end
  end

  defp existing(store, ref, %{fingerprint: fingerprint} = claim) do
    case Port.fetch(store, ref) do
      {:ok, %{value: ^claim}} ->
        :ok

      {:ok, %{value: %{id: original, fingerprint: ^fingerprint}}} ->
        {:error, {:duplicate_submission, original}}

      {:ok, _} ->
        {:error, :submission_key_conflict}

      _ ->
        {:error, :submission_index_unavailable}
    end
  end
end
