defmodule Spectre.Flow.Navigation.Decoder do
  @moduledoc """
  Decodes one consolidated model response. Use `navigation: MyDecoder` on
  `Spectre.Server.generate/3`. Implementations must reject mixed controls,
  action proposals and malformed requests. Return `:reply` only for public
  prose. The Server retains the provider's cleaned text for a public reply.

  A decoded move is delivered to `handle_result/3`. The application can
  reject it or call `Spectre.Server.navigate/3` for runtime validation.
  """

  alias Spectre.Flow.Navigation

  @callback decode(String.t()) :: :reply | {:navigate, Navigation.move()} | {:error, atom()}

  @doc false
  def interpret(
        {:generated, %{model_output: text, text: public, proposals: [], planning: false}} = result,
        decoder,
        limited?
      )
      when is_binary(text) and is_binary(public) do
    case decoder.decode(text) do
      :reply -> result
      {:navigate, _} when limited? -> {:error, :navigation_limit}
      {:navigate, move} -> normalize_move(move)
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_navigation_output}
    end
  catch
    _, _ -> {:error, :navigation_decoder_failed}
  end

  def interpret({:error, _} = error, _, _), do: error
  def interpret(_, _, _), do: {:error, :invalid_navigation_output}

  defp normalize_move(move) do
    case Navigation.normalize(move) do
      :invalid -> {:error, :invalid_navigation}
      valid -> {:navigate, valid}
    end
  end
end
