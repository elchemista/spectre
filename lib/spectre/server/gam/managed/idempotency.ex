defmodule Spectre.Server.GAM.Managed.Idempotency do
  @moduledoc false

  alias ExGAM.Canonical.Value
  alias Spectre.Server.GAM.Managed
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

  # A prior Activity may have claimed this identity without ever entering the
  # Root's external index. Its claim also takes precedence over a stale external
  # ID written by an older runtime. For the same ID the Root still checks opts.
  def check_external(state, {:operation, digest}, operation, args, local) do
    with {:ok, store, domain} <- journal(state) do
      case lookup(store, {:spectre_operation, domain, digest}, Value.digest!({operation, args})) do
        :not_found -> :ok
        {:ok, id} when local == nil or local.id != id -> {:existing, id}
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  def check_external(_, _, _, _, _), do: :ok

  def claim_external(state, {:operation, digest}, operation, args, id) do
    with {:ok, store, domain} <- journal(state) do
      reserve(store, domain, digest, id, Value.digest!({operation, args}))
    end
  end

  # Applications can configure a separate Root checkpoint. Claims always live
  # in the current managed Domain's journal, just as they do for a worker.
  defp journal(state) do
    with {owner, domain} <- state.opts[:checkpoint_domain],
         {:ok, ^domain, {module, store, _}} <- Managed.checkpoint_binding(owner) do
      {:ok, {module, store}, domain}
    else
      _ -> {:error, :submission_index_unavailable}
    end
  catch
    :exit, _ -> {:error, :submission_index_unavailable}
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
      {:error, :exists} -> existing(store, ref, command_id, fingerprint)
      {:error, _} = error -> error
    end
  end

  defp existing(store, ref, id, fingerprint) do
    case lookup(store, ref, fingerprint) do
      {:ok, ^id} -> :ok
      {:ok, original} -> {:error, {:duplicate_submission, original}}
      :not_found -> {:error, :submission_index_unavailable}
      {:error, _} = error -> error
    end
  end

  defp lookup(store, ref, fingerprint) do
    case Port.fetch(store, ref) do
      {:ok, %{value: %{id: id, fingerprint: ^fingerprint}}} when is_binary(id) and id != "" ->
        {:ok, id}

      {:ok, %{value: %{id: _, fingerprint: other}}} when other != fingerprint ->
        {:error, :submission_key_conflict}

      :not_found ->
        :not_found

      _ ->
        {:error, :submission_index_unavailable}
    end
  catch
    :exit, _ -> {:error, :submission_index_unavailable}
  end
end
