Code.require_file("../../bench/support/mock_model_api.exs", __DIR__)

defmodule Spectre.Server.StreamHTTPTest do
  use ExUnit.Case, async: false

  alias Spectre.Server.Stream

  test "completion releases the HTTP handler while the server is withholding the final chunk" do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, api} = MockModelAPI.start(observer: self(), interval_ms: 0, ttft_ms: 0)
    on_exit(fn -> MockModelAPI.stop(api) end)

    expected = MockModelAPI.documents()["memo"]
    observer = self()

    task =
      Task.async(fn ->
        Stream.run(
          %{
            selection: %{level: :test, model: MockModelAPI.Adapter},
            descriptor: %{id: "http"},
            provider_opts: []
          },
          %{planning: false, preview: :off},
          %{consumer: observer, interaction: "turn"},
          stream_adapter:
            {MockModelAPI.Adapter, document: "memo", mode: "hold_tail", observer: observer}
        )
      end)

    assert_receive {:mock_http_handler, handler}, 2_000
    ref = Process.monitor(handler)
    assert {:ok, %{text: ^expected}} = Task.await(task)
    assert_receive {Spectre.Server, _, {:preview_end, "turn", "http", :completed}}, 2_000
    assert_receive {:mock_tail, {:error, :closed}}, 2_000
    assert_receive {:DOWN, ^ref, :process, ^handler, _}, 2_000
  end
end
