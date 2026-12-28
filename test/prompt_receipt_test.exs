defmodule Spectre.Prompt.ReceiptTest do
  use ExUnit.Case, async: true

  alias Spectre.Canonical.Value
  alias Spectre.Prompt.{Fragment, Receipt}

  setup do
    fragment =
      Fragment.canonical!(%{
        id: :tracking,
        content: "status",
        scope: :agent,
        target: :context,
        position: :end,
        source: %{kind: :compiled_asset},
        trust: :data
      })

    definition = "sha256:" <> Value.digest!(%{id: :support})
    {:ok, receipt} = Receipt.new(fragment, "parcel ready", definition, %{tracking: "private-id"})
    %{receipt: receipt, fragment: fragment, definition: definition}
  end

  test "portable receipts retain provenance across JSON without revealing input", %{
    receipt: receipt,
    fragment: fragment,
    definition: definition
  } do
    data = Receipt.to_data(receipt)
    encoded = Spectre.JSON.encode!(data)
    refute encoded =~ "private-id"
    refute encoded =~ "parcel ready"
    assert {:ok, ^receipt} = Receipt.from_data(receipt)
    assert {:ok, ^receipt} = encoded |> Spectre.JSON.decode!() |> Receipt.from_data()

    assert receipt.bytes == 12
    assert receipt.estimated_tokens == 3

    assert {:ok, %{bytes: 0, estimated_tokens: 0, digest: other}} =
             Receipt.new(fragment, "", definition, %{})

    assert other != receipt.digest
    assert {:error, _} = Receipt.new(fragment, self(), definition, %{})
    assert {:error, _} = Receipt.new(fragment, "", definition, self())
  end

  test "restoration rejects ambiguous or inconsistent evidence before trusting its digest", %{
    receipt: receipt
  } do
    data = Receipt.to_data(receipt)

    for {field, value, reason} <- [
          {:schema_version, 2, {:unsupported_prompt_receipt_schema, 2}},
          {:generator_version, 99, :prompt_receipt_generator_mismatch},
          {:definition_ref, "", {:invalid_prompt_receipt_definition_ref, ""}},
          {:prompt_ref, "", :invalid_prompt_receipt_prompt_ref},
          {:fragment_digest, "wrong", :invalid_prompt_receipt_evidence_digest},
          {:bytes, -1, {:invalid_prompt_receipt_bytes, -1}},
          {:estimated_tokens, 24, :invalid_prompt_receipt_token_estimate},
          {:digest, String.duplicate("0", 64), :prompt_receipt_digest_mismatch}
        ] do
      assert {:error, ^reason} = Receipt.from_data(Map.put(data, field, value))
    end

    for placement <- [
          %{data.placement | token_cap: 0},
          %{data.placement | trust: "unrecognized"},
          %{data.placement | scope: nil}
        ] do
      assert {:error, :invalid_prompt_receipt_placement} =
               Receipt.from_data(%{data | placement: placement})
    end

    assert {:error, {:missing_prompt_receipt_fields, :prompt_receipt}} =
             Receipt.from_data(Map.delete(data, :bytes))

    assert {:error, {:unknown_prompt_receipt_fields, :prompt_receipt}} =
             Receipt.from_data(Map.put(data, :extra, true))

    assert {:error, {:duplicate_prompt_receipt_fields, :prompt_receipt}} =
             Receipt.from_data(Map.put(data, "bytes", 12))

    assert {:error, {:invalid_prompt_receipt_fields, _}} =
             Receipt.from_data(%{data | placement: []})

    assert {:error, {:invalid_prompt_receipt, :list}} = Receipt.from_data([])
  end

  test "appending steering text preserves the task and updates the rendered prompt identity" do
    alias Spectre.Prompt.Plan
    assert {:ok, original} = Plan.compose("Answer the user", [], [:agent])

    updated =
      Plan.append_context_data(original, "order 42",
        id: "order",
        provenance: %{source: :operator}
      )

    assert %{instructions: [], task: task, context: [fragment]} = Plan.sections(updated)
    assert task == original.task
    assert fragment.trust == :data
    assert fragment.id == "order"
    assert fragment.provenance == %{source: :operator}
    assert Plan.metadata(updated).hash != Plan.metadata(original).hash
    assert Plan.metadata(updated).bytes == byte_size(Plan.legacy(updated))
    assert Plan.legacy(updated) =~ "order 42"
  end

  test "typed inputs and scalar context paths produce a receipt only when their evidence resolves",
       %{fragment: base, definition: definition} do
    alias Spectre.Prompt.Materializer

    placeholders = %{
      "price" => %{path: ["account", "price"], renderer_ref: "spectre.renderer.text/1"}
    }

    fragment =
      Fragment.canonical!(%{
        Map.from_struct(base)
        | content: "price={{price}}",
          placeholders: placeholders,
          digest: nil
      })

    input = Spectre.Input.new("query")

    assert {:ok, plan, receipt} =
             Materializer.materialize(
               fragment,
               input,
               %{"account" => %{"price" => 42}},
               definition
             )

    assert plan.rendered =~ "price=42"
    assert receipt.bytes == byte_size(plan.rendered)

    for context <- [%{}, %{"account" => :absent}] do
      assert {:error, {:missing_runtime_prompt_value, "price"}} =
               Materializer.materialize(fragment, input, context, definition)
    end

    assert {:error, {:non_scalar_runtime_prompt_value, "price", :list}} =
             Materializer.materialize(
               fragment,
               input,
               %{"account" => %{"price" => []}},
               definition
             )

    assert {:error, {:invalid_prompt_materialization_context, :list}} =
             Materializer.materialize(fragment, input, [], definition)
  end
end
