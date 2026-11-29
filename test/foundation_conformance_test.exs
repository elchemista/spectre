defmodule SpectreFoundationConformanceTest.ProviderPackage do
  @moduledoc false

  use Spectre.Stack.Installable,
    id: :foundation_provider,
    version: "1.0.0",
    contract: 1,
    spectre: ">= 0.3.0 and < 0.5.0",
    provides: [{:contract, :foundation_search}],
    operations: [:foundation_search]
end

defmodule SpectreFoundationConformanceTest.ConsumerPackage do
  @moduledoc false

  use Spectre.Stack.Installable,
    id: :foundation_consumer,
    version: "1.1.0",
    contract: 1,
    spectre: ">= 0.3.0 and < 0.5.0",
    requires: [{:contract, :foundation_search}]
end

defmodule SpectreFoundationConformanceTest.Activity do
  @moduledoc false

  use Spectre.Activity,
    id: :foundation_activity_mount,
    version: 1,
    description: "Compiled Activity included in the foundation golden path",
    applicability: %{scopes: [:foundation], positive: ["foundation"]}

  flow :foundation do
    on :FOUNDATION, regex: ~r/^foundation$/iu do
      reply(:foundation_ready)
    end
  end
end

defmodule SpectreFoundationConformanceTest.Agent do
  @moduledoc false

  use Spectre.Agent, id: :foundation_agent, version: 1

  activity(SpectreFoundationConformanceTest.Activity, as: :foundation)

  flow :root do
    on :READY, regex: ~r/^ready$/iu do
      reply(:ready)
    end
  end
end

defmodule SpectreFoundationConformanceTest do
  use ExUnit.Case, async: true

  alias Spectre.Stack.Conformance, as: StackConformance
  alias SpectreFoundationConformanceTest.ConsumerPackage
  alias SpectreFoundationConformanceTest.ProviderPackage

  test "the Stack matrix validates compatibility, ordering, and cross-package ownership" do
    assert {:ok, report} =
             StackConformance.run([ConsumerPackage, ProviderPackage],
               configs: %{foundation_consumer: %{mode: :strict}}
             )

    assert report.contract_version == 1
    assert report.module_input_contract == 1
    assert report.sealed_runtime_contract == 2
    assert report.package_count == 2
    assert Enum.map(report.packages, & &1.id) == [:foundation_provider, :foundation_consumer]
    assert byte_size(report.stack_digest) == 64
    assert byte_size(report.digest) == 64
  end
end
