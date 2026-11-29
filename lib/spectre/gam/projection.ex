defmodule Spectre.GAM.Projection do
  @moduledoc "Storage adapter contract and canonical row operations for a Spectre GAM projection."
  alias ExGAM.Domain.Projection.Rows

  @type config :: {module(), keyword()}
  @type cursor :: %{revision: non_neg_integer(), head_digest: binary()}
  @type key :: {atom(), term()}
  @type change :: {:put, key(), term()} | {:delete, key()}
  @type handle :: %{domain: String.t(), generation: String.t()}
  @type head :: %{handle: handle(), cursor: cursor()}
  @type page :: {:ok, [{key(), binary()}], term() | nil} | {:error, term()}

  @doc "Opens a fresh projection generation for a Domain and fences its earlier generation."
  @callback open(String.t(), keyword()) :: {:ok, handle()} | {:error, term()}

  @doc "Reads the active generation and its committed cursor, or returns `:not_found`."
  @callback head(String.t(), keyword()) :: {:ok, head()} | :not_found | {:error, term()}

  @doc "Applies all changes atomically at the expected generation and cursor, then advances the cursor."
  @callback commit(handle(), cursor(), cursor(), Enumerable.t(), keyword()) ::
              :ok | {:error, term()}

  @doc "Reads the canonical bytes of existing keys at one exact generation and cursor."
  @callback fetch(handle(), cursor(), [key()], keyword()) ::
              {:ok, %{optional(key()) => binary()}} | {:error, term()}

  @doc "Reads a count- and byte-bounded page of one collection at an exact cursor."
  @callback page(handle(), cursor(), atom(), keyword()) :: page()

  @doc "Reads an indexed selection using query options followed by the original adapter options."
  @callback select(handle(), cursor(), atom(), keyword(), keyword()) :: page()

  alias ExGAM.Domain.Projection.IndexRows
  alias ExGAM.Domain.Projection.Store

  @doc "Telemetry event for reading records from the persisted working set."
  def load_event, do: [:ex_gam, :projection, :load]

  defdelegate collections(), to: Rows
  defdelegate encode(value), to: Rows

  @doc "Returns the group key for a grouped index row, or `nil` for an ungrouped key."
  defdelegate group(collection, key), to: IndexRows

  @doc "Returns the ordered position of an indexed row, or `nil` when the index has no position."
  defdelegate position(collection, key), to: IndexRows
  defdelegate open(store, domain), to: Store
  defdelegate head(store, domain), to: Store
  defdelegate fetch(store, handle, cursor, keys), to: Store
  defdelegate commit(store, handle, before, after_cursor, changes), to: Store
  defdelegate page(store, handle, cursor, collection, opts \\ []), to: Store

  # Archived sessions can retain their last projection indefinitely. These
  # are the record types that Spectre 0.4.1 allowed in those rows.
  @legacy_records [
    ExGAM.Act,
    ExGAM.Attempt,
    ExGAM.Condition,
    ExGAM.Consequence.Contract,
    ExGAM.Decision,
    ExGAM.Declassification,
    ExGAM.Definition,
    ExGAM.Disclosure,
    ExGAM.Domain.Event.Metadata,
    ExGAM.Duty,
    ExGAM.Erasure,
    ExGAM.Evidence,
    ExGAM.Fallback.Policy,
    ExGAM.Genesis,
    ExGAM.HostProfile,
    ExGAM.Kernel.Meter.Account,
    ExGAM.Label,
    ExGAM.Mandate,
    ExGAM.Mandate.Revocation,
    ExGAM.Outcome,
    ExGAM.Presentation,
    ExGAM.Principal,
    ExGAM.Row,
    ExGAM.Scope.Opening,
    ExGAM.Surface
  ]
  @legacy_tags Map.new(@legacy_records, fn module ->
                 "Elixir.ExGAM." <> name = Atom.to_string(module)
                 {module, "Elixir.Spectre.GAM." <> name}
               end)

  @doc "Decodes a current or archived GAM projection row using the fixed governance record set."
  def decode(bytes) do
    case Rows.decode(bytes) do
      {:error, {:disallowed_canonical_struct, _, "Elixir.Spectre.GAM." <> _}} ->
        Spectre.Canonical.Value.decode_checked(bytes,
          allowed_structs: @legacy_records,
          struct_tags: @legacy_tags
        )

      result ->
        result
    end
  end
end
