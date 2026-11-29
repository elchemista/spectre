defmodule Spectre.GAM.Value do
  @moduledoc "Bounded canonical values shared by governed Spectre operations and their storage adapters."
  alias ExGAM.Canonical.Value
  defdelegate encode(value, opts \\ []), to: Value
  defdelegate encode!(value, opts \\ []), to: Value
  defdelegate decode(bytes, opts \\ []), to: Value
  defdelegate digest!(value, opts \\ []), to: Value
  defdelegate validate(value, opts \\ []), to: Value
end
