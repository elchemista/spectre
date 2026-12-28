defmodule Spectre.Flow.Navigation.Decoder do
  @moduledoc """
  Decodes one consolidated model response. Use `navigation: MyDecoder` on
  `Spectre.Server.generate/3`. Implementations must reject mixed controls,
  action proposals and malformed requests. Return `:reply` only for public
  prose. The Server retains the provider's cleaned text for a public reply.

  The runtime removes `<think>` reasoning before calling the decoder. Other
  markup, including `<al>`, is preserved. An unfinished reasoning block or a
  response without an answer is an error and never reaches the decoder.
  A move cannot span a reasoning block. An empty public reply is an error.

  A decoded move is delivered to `handle_result/3`. The application can
  reject it or call `Spectre.Server.navigate/3` for runtime validation.
  """

  alias Spectre.Flow.Navigation
  alias Spectre.Reply.Sanitizer

  @callback decode(String.t()) :: :reply | {:navigate, Navigation.move()} | {:error, atom()}

  @doc false
  def interpret(
        {:generated, %{model_output: text, text: public, proposals: [], planning: false}} = result,
        decoder,
        limited?
      )
      when is_binary(text) and is_binary(public) do
    case Sanitizer.strip_reasoning(text) do
      {:ok, answer, span} -> decode(answer, span, result, decoder, limited?)
      {:error, _} = error -> error
    end
  catch
    _, _ -> {:error, :navigation_decoder_failed}
  end

  def interpret({:error, _} = error, _, _), do: error
  def interpret(_, _, _), do: {:error, :invalid_navigation_output}

  defp decode(answer, span, result, decoder, limited?) do
    case decoder.decode(answer) do
      :reply -> public_reply(result)
      {:navigate, _} when span == :fragmented -> {:error, :fragmented_control}
      {:navigate, _} when limited? -> {:error, :navigation_limit}
      {:navigate, move} -> normalize_move(move)
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_navigation_output}
    end
  end

  # Custom generation services can supply their own public projection. Keep
  # that projection, including any redactions, and check it before delivery.
  defp public_reply({:generated, response}) do
    case Sanitizer.strip_reasoning(response.text) do
      {:ok, text, _} -> {:generated, %{response | text: text}}
      {:error, _} = error -> error
    end
  end

  defp normalize_move(move) do
    case Navigation.normalize(move) do
      :invalid -> {:error, :invalid_navigation}
      valid -> {:navigate, valid}
    end
  end
end
