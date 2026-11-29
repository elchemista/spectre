defmodule Spectre.Inference.UsageAndFailureTest do
  use ExUnit.Case, async: true
  alias Spectre.Inference.{Failure, Usage}

  test "out-of-order cumulative counters and independent usage contributions are accounted differently" do
    current = Usage.new(%{"input_tokens" => 10, "cost" => 1.5})
    update = Usage.merge(current, input_tokens: 6, output_tokens: 8, cost: 0.5)
    assert update == %Usage{input_tokens: 10, output_tokens: 8, cost: 1.5}
    combined = Usage.add(update, input_tokens: 4, cost: 0.25)
    assert Usage.at_least?(combined, update)
    refute Usage.at_least?(update, combined)
    assert Usage.to_map(combined).cost == 1.75
    assert Usage.new(nil) == %Usage{}
    assert Usage.validate(combined) == :ok
    assert Usage.validate(%Usage{cost: -1}) == {:error, :invalid_inference_usage}
    assert Usage.validate(%{}) == {:error, :invalid_inference_usage}
    assert_raise ArgumentError, fn -> Usage.new(duration_ms: 0.5) end
  end

  test "portable outcomes preserve the class of provider failures without retaining private details" do
    for {reason, expected} <- [
          {:timeout, :timeout},
          {{:cancelled, {:upstream, "secret"}}, {:cancelled, :upstream}},
          {{:stream_interrupted, :offline}, {:stream_interrupted, :offline}},
          {{:inference_worker_down, %{class: :crash, token: "secret"}},
           {:inference_worker_down, %{class: :crash}}},
          {{:inference_rebind_failed, {:provider, 500, "secret"}},
           {:inference_rebind_failed, %{class: :provider}}},
          {nil, %{class: :error}},
          {["secret"], %{class: :error}},
          {%{class: :offline, token: "secret"}, %{class: :offline}}
        ] do
      assert {:error, ^expected} = Failure.sanitize_outcome({:error, reason})
    end

    assert {:ok, "answer"} = Failure.sanitize_outcome({:ok, "answer"})
  end
end
