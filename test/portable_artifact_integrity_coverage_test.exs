defmodule SpectrePortableArtifactIntegrityCoverageTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Spectre.Canonical.Value
  alias Spectre.SensitiveData

  property "sensitive-data inspection is total for arbitrary binary keys" do
    check all(key <- binary(), max_runs: 250) do
      assert is_binary(SensitiveData.normalize_key(key))
      assert is_boolean(SensitiveData.sensitive_key?(key))

      result = SensitiveData.sensitive_path(%{key => %{value: true}})
      assert is_nil(result) or is_list(result)
    end
  end

  test "canonical decoder rejects malformed lengths, depth and integer payloads" do
    assert {:error, {:invalid_allowed_structs, :all}} =
             Value.decode(Value.encode!(nil), allowed_structs: :all)

    nested = Value.encode!([:nested])

    assert {:error, {:canonical_depth_exceeded, [0], 0}} =
             Value.decode(nested, max_depth: 0)

    assert {:error, {:invalid_canonical_integer, []}} =
             Value.decode("SPCV" <> <<1, 0x10, 2::unsigned-big-32, "1x">>)

    assert {:error, {:truncated_canonical_value, :binary}} =
             Value.decode("SPCV" <> <<1, 0x12, 1>>)
  end

  test "canonical struct decoder fails closed before constructing unsafe modules" do
    kernel = Atom.to_string(Kernel)
    <<"SPCV", 1, encoded_fields::binary>> = Value.encode!(%{})

    unsafe =
      "SPCV" <>
        <<1, 0x23, byte_size(kernel)::unsigned-big-32, kernel::binary, encoded_fields::binary>>

    assert {:error, {:invalid_canonical_struct, [], Kernel, UndefinedFunctionError}} =
             Value.decode(unsafe, allowed_structs: [Kernel])

    subject = Atom.to_string(Spectre.Subject)
    <<"SPCV", 1, encoded_integer::binary>> = Value.encode!(1)

    invalid_fields =
      "SPCV" <>
        <<1, 0x23, byte_size(subject)::unsigned-big-32, subject::binary, encoded_integer::binary>>

    assert {:error, {:invalid_canonical_struct_fields, []}} =
             Value.decode(invalid_fields, allowed_structs: [Spectre.Subject])

    for {value, shape} <- [{[], :list}, {%{}, :map}, {{}, :tuple}] do
      assert {:error, {:invalid_canonical_binary, ^shape}} = Value.decode(value)
    end
  end
end
