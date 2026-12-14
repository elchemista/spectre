# A local model API for maintainer benchmarks.
#
# MockModelAPI is a real HTTP/1.1 server on 127.0.0.1. `POST /v1/stream`
# answers with `text/event-stream` over chunked transfer encoding, one SSE
# event per token group, like a hosted model API. MockModelAPI.Adapter is a
# `Spectre.Inference.StreamAdapter` over `:httpc` with `stream: {:self, :once}`:
# each Spectre pull credit maps to one `:httpc.stream_next/1`.
#
# Request body: {"document": "memo" | "contract" | "handbook",
#                "mode": "complete" | "stall"}
# "hold_tail" withholds HTTP framing after the terminal event until the
# client releases its request, independently of TCP packet boundaries.
# "stall" sends a few events, then holds the connection open until the client
# closes it, so a benchmark can cancel a generation mid-stream.
defmodule MockModelAPI do
  @moduledoc false

  # Sections per document: about 4 KiB, 15 KiB and 46 KiB of UTF-8 text.
  @documents [{"memo", 4}, {"contract", 16}, {"handbook", 48}]
  @words ~w(il sistema registra ogni evento perché la memoria resta stabile durante
            la sessione — il collector libera i binari non più referenziati mentre
            l'agente risponde all'utente e coordina attività parallele con qualità
            costante città €42 garanzia recupero idempotenza checkpoint finestra)

  # Counter slots: opened, closed, completed, client-closed early.
  @opened 1
  @closed 2
  @completed 3
  @aborted 4

  def start(opts \\ []) do
    config = %{
      observer: Keyword.get(opts, :observer),
      interval: Keyword.get(opts, :interval_ms, 1),
      ttft: Keyword.get(opts, :ttft_ms, 15),
      stall_after: Keyword.get(opts, :stall_after, 8)
    }

    documents = build_documents(Keyword.get(opts, :chunk_bytes, 64))
    counters = :counters.new(4, [:write_concurrency])

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        backlog: 256,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    url = "http://127.0.0.1:#{port}/v1/stream"
    :persistent_term.put(__MODULE__, %{url: url, documents: documents, counters: counters})
    acceptor = spawn(fn -> accept(listen, config, documents, counters) end)
    {:ok, %{acceptor: acceptor, listen: listen, url: url}}
  end

  def stop(%{listen: listen, url: url}) do
    :ok = :gen_tcp.close(listen)

    if match?(%{url: ^url}, :persistent_term.get(__MODULE__, nil)),
      do: :persistent_term.erase(__MODULE__)

    :ok
  end

  @doc "Returns `%{name => text}` for result verification."
  def documents do
    %{documents: documents} = :persistent_term.get(__MODULE__)
    Map.new(documents, fn {name, {text, _chunks}} -> {name, text} end)
  end

  def stats do
    %{counters: counters} = :persistent_term.get(__MODULE__)

    %{
      opened: :counters.get(counters, @opened),
      closed: :counters.get(counters, @closed),
      completed: :counters.get(counters, @completed),
      client_closed: :counters.get(counters, @aborted)
    }
  end

  defp build_documents(chunk_bytes) do
    words = List.to_tuple(@words)

    Map.new(@documents, fn {name, sections} ->
      # Reply cleanup trims trailing whitespace, so the documents end in text.
      text =
        IO.iodata_to_binary(
          for section <- 1..sections do
            paragraphs =
              for paragraph <- 1..3 do
                body =
                  Enum.map_join(1..40, " ", fn word ->
                    elem(words, rem(section * 7 + paragraph * 13 + word * 3, tuple_size(words)))
                  end)

                [String.capitalize(body), ".\n\n"]
              end

            ["## ", name, " — sezione ", Integer.to_string(section), "\n\n", paragraphs]
          end
        )
        |> String.trim_trailing()

      {name, {text, group(Regex.scan(~r/\S+\s*/u, text), chunk_bytes, [], 0, [])}}
    end)
  end

  # Whole words only, so every SSE event carries valid UTF-8 JSON text.
  defp group([], _, [], _, chunks), do: Enum.reverse(chunks)
  defp group([], _, current, _, chunks), do: Enum.reverse([flush(current) | chunks])

  defp group([[word] | rest], limit, current, size, chunks)
       when size > 0 and size + byte_size(word) > limit,
       do: group(rest, limit, [word], byte_size(word), [flush(current) | chunks])

  defp group([[word] | rest], limit, current, size, chunks),
    do: group(rest, limit, [word | current], size + byte_size(word), chunks)

  defp flush(current), do: current |> Enum.reverse() |> IO.iodata_to_binary()

  defp accept(listen, config, documents, counters) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> receive(do: (:go -> serve(socket, config, documents, counters))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listen, config, documents, counters)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve(socket, config, documents, counters) do
    :counters.add(counters, @opened, 1)

    try do
      with {:ok, body} <- read_request(socket, ""),
           {:ok, %{"document" => name} = request} <- JSON.decode(body),
           {_text, chunks} <- Map.get(documents, name) do
        stream(socket, chunks, Map.get(request, "mode", "complete"), config, counters)
      else
        _ ->
          :gen_tcp.send(
            socket,
            "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
          )
      end
    after
      :gen_tcp.close(socket)
      :counters.add(counters, @closed, 1)
    end
  end

  defp read_request(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        read_body(socket, rest, content_length(head))

      [_] when byte_size(buffer) > 65_536 ->
        {:error, :header_too_large}

      [_] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000),
             do: read_request(socket, buffer <> data)
    end
  end

  defp read_body(_socket, rest, length) when byte_size(rest) >= length,
    do: {:ok, binary_part(rest, 0, length)}

  defp read_body(socket, rest, length) do
    with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000),
         do: read_body(socket, rest <> data, length)
  end

  defp content_length(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [key, value] ->
          if String.downcase(key) == "content-length", do: String.to_integer(String.trim(value))

        _ ->
          nil
      end
    end)
  end

  defp stream(socket, chunks, mode, config, counters) do
    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-cache\r\n" <>
          "transfer-encoding: chunked\r\nconnection: close\r\n\r\n"
      )

    Process.sleep(config.ttft)
    limit = if mode == "stall", do: config.stall_after, else: :infinity

    with :ok <- send_chunks(socket, chunks, 0, limit, config.interval),
         :ok <- send_event(socket, %{type: "done", chunks: length(chunks)}),
         :ok <- finish_response(socket, mode, config) do
      :counters.add(counters, @completed, 1)
    else
      {:stalled, sent} ->
        notify(config, {:mock_stalled, self(), sent})
        # The client cancels by closing its connection.
        result = :gen_tcp.recv(socket, 0, 120_000)
        :counters.add(counters, @aborted, 1)
        if result == {:error, :closed}, do: notify(config, {:mock_closed, self(), sent})

      {:error, _} ->
        :counters.add(counters, @aborted, 1)
    end
  end

  defp finish_response(socket, "hold_tail", config) do
    result = :gen_tcp.recv(socket, 0, 5_000)
    notify(config, {:mock_tail, result})
    result
  end

  defp finish_response(socket, _, _) do
    with :ok <- send_chunk(socket, "data: [DONE]\n\n"),
         do: :gen_tcp.send(socket, "0\r\n\r\n")
  end

  defp send_chunks(_socket, [], _sent, _limit, _interval), do: :ok
  defp send_chunks(_socket, _chunks, sent, sent, _interval), do: {:stalled, sent}

  defp send_chunks(socket, [text | rest], sent, limit, interval) do
    with :ok <- send_event(socket, %{type: "delta", text: text}) do
      if interval > 0, do: Process.sleep(interval)
      send_chunks(socket, rest, sent + 1, limit, interval)
    end
  end

  defp send_event(socket, event), do: send_chunk(socket, ["data: ", JSON.encode!(event), "\n\n"])

  defp send_chunk(socket, data) do
    size = IO.iodata_length(data)
    :gen_tcp.send(socket, [Integer.to_string(size, 16), "\r\n", data, "\r\n"])
  end

  defp notify(%{observer: pid}, message) when is_pid(pid), do: send(pid, message)
  defp notify(_config, _message), do: :ok
end

defmodule MockModelAPI.Adapter do
  @moduledoc false
  @behaviour Spectre.Inference.StreamAdapter

  alias Spectre.Inference.ProviderEvent

  @impl true
  def capabilities(_profile, _opts), do: MapSet.new([:stream, :pull_transport])

  # Runs in the stream session, so `:httpc` delivers to the session mailbox.
  @impl true
  def open(_descriptor, opts) do
    %{url: url} = :persistent_term.get(MockModelAPI)
    bounds = Keyword.get(opts, :spectre_bounds, [])

    body =
      JSON.encode!(%{
        document: Keyword.fetch!(opts, :document),
        mode: Keyword.get(opts, :mode, "complete")
      })

    request =
      {String.to_charlist(url), [{~c"accept", ~c"text/event-stream"}], ~c"application/json", body}

    case :httpc.request(:post, request, [connect_timeout: 5_000, timeout: 120_000],
           sync: false,
           stream: {:self, :once},
           body_format: :binary
         ) do
      {:ok, id} ->
        {:ok,
         %{
           id: id,
           handler: nil,
           observer: Keyword.get(opts, :observer),
           buffer: "",
           text: [],
           done: false,
           max_chunk: Keyword.get(bounds, :max_transport_chunk_bytes, 256_000),
           max_residual: Keyword.get(bounds, :max_parser_residual_bytes, 256_000)
         }, %{}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The first credit is consumed by `:stream_start`; later ones pull one body part.
  @impl true
  def request_transport_item(%{handler: nil} = state), do: {:ok, state}

  def request_transport_item(%{handler: handler} = state) do
    :ok = :httpc.stream_next(handler)
    {:ok, state}
  end

  @impl true
  def handle_transport({:http, {id, :stream_start, _headers, handler}}, %{id: id} = state) do
    if state.observer, do: send(state.observer, {:mock_http_handler, handler})
    {:ok, [ProviderEvent.new(:started)], %{state | handler: handler}}
  end

  def handle_transport({:http, {id, :stream, chunk}}, %{id: id} = state)
      when byte_size(chunk) > state.max_chunk,
      do: {:error, :provider_stream_overflow, state}

  def handle_transport({:http, {id, :stream, chunk}}, %{id: id} = state),
    do: parse(state.buffer <> chunk, state)

  def handle_transport({:http, {id, :stream_end, _headers}}, %{id: id, done: true} = state),
    do: {:ok, [], state}

  def handle_transport({:http, {id, :stream_end, _headers}}, %{id: id} = state),
    do: {:error, :provider_stream_truncated, state}

  def handle_transport({:http, {id, {:error, reason}}}, %{id: id} = state),
    do: {:error, reason, state}

  def handle_transport({:http, {id, {{_, status, _}, _headers, _body}}}, %{id: id} = state),
    do: {:error, {:http_status, status}, state}

  def handle_transport(_message, state), do: {:ignore, state}

  @impl true
  def cleanup_state(%{id: id}), do: %{id: id}

  @impl true
  def close(handle, :completed), do: release(handle)

  @impl true
  def cancel(handle, _reason), do: release(handle)

  defp release(%{id: id}) do
    :httpc.cancel_request(id)
    :ok
  end

  defp parse(data, state) do
    {events, [rest]} = data |> :binary.split("\n\n", [:global]) |> Enum.split(-1)

    if byte_size(rest) > state.max_residual do
      {:error, :provider_stream_overflow, state}
    else
      {events, state} = Enum.reduce(events, {[], state}, &event/2)
      {:ok, Enum.reverse(events), %{state | buffer: rest}}
    end
  end

  defp event("data: [DONE]", acc), do: acc

  defp event("data: " <> json, {events, state}) do
    case JSON.decode!(json) do
      %{"type" => "delta", "text" => text} ->
        {[ProviderEvent.delta(text) | events], %{state | text: [state.text | text]}}

      %{"type" => "done"} ->
        # The guard releases the request through close/2. No further pull is
        # needed for a trailing [DONE] event or the HTTP chunk terminator.
        text = IO.iodata_to_binary(state.text)
        {[ProviderEvent.completed(text) | events], %{state | text: [], done: true}}
    end
  end

  defp event(_comment, acc), do: acc
end
