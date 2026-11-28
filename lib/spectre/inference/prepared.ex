defmodule Spectre.Inference.Prepared do
  @moduledoc """
  Immutable handoff produced after inference selection.

  A prepared inference binds the portable descriptor and frozen selection to
  the provider options and optional streaming adapter selected for the current
  process. The Server stream worker uses this binding to open the transport.
  """

  alias Spectre.Inference.Descriptor
  alias Spectre.Inference.FrozenSelection
  alias Spectre.Inference.Selection

  @enforce_keys [:descriptor, :selection, :frozen_selection, :provider_opts]
  defstruct [
    :descriptor,
    :selection,
    :frozen_selection,
    :provider_opts,
    :stream_adapter,
    stream_adapter_opts: [],
    stream_capabilities: MapSet.new()
  ]

  @type t :: %__MODULE__{
          descriptor: Descriptor.t(),
          selection: Selection.t(),
          frozen_selection: FrozenSelection.t(),
          provider_opts: keyword(),
          stream_adapter: module() | nil,
          stream_adapter_opts: keyword(),
          stream_capabilities: MapSet.t(atom())
        }
end
