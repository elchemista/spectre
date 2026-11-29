defmodule Spectre.GAM.History do
  @moduledoc """
  Canonical governance history for Spectre storage adapters and administrative reads.
  A projection can be reconstructed from a verified snapshot after its AgentServer stops.
  """

  alias ExGAM.Ledger
  alias ExGAM.Ledger.{Entry, Reader, Store}
  alias ExGAM.Ledger.Store.Postgres

  @doc "Builds a history store configuration using the host's PostgreSQL repository."
  def postgres(opts), do: {Postgres, opts}

  defdelegate namespace(opts), to: Postgres
  defdelegate migration_sql(opts), to: Postgres
  defdelegate head(store, domain), to: Store
  defdelegate read_batch(store, domain, revision), to: Store

  @doc "Loads the stored snapshot for a Domain, or returns `:not_found` for an absent history."
  defdelegate load(store, domain, opts \\ []), to: Store

  @doc "Appends an identified batch of payloads at the expected Domain revision."
  defdelegate append(store, domain, id, payloads, revision, opts), to: Store

  @doc "Verifies the snapshot entries and their digest chain against the recorded head."
  defdelegate verify_snapshot(snapshot), to: Ledger
  defdelegate replay(snapshot), to: ExGAM.Domain.Projection
  defdelegate genesis_digest(), to: Entry

  @doc "Checks whether the supplied value has the canonical SHA-256 digest format."
  defdelegate valid_digest?(digest), to: ExGAM.Portable, as: :sha256_digest?

  @doc "Counts verified entries through a captured head using bounded batch reads."
  def verify(store, domain) do
    Reader.reduce(
      store,
      domain,
      %{revision: 0, head_digest: Entry.genesis_digest()},
      0,
      fn entries, count -> {:ok, count + length(entries)} end
    )
  end

  @doc "Loads the trusted governance record modules before offline decoding in a fresh VM."
  def load_schemas do
    Application.load(:ex_gam)
    Code.ensure_all_loaded(Application.spec(:ex_gam, :modules))
  end
end
