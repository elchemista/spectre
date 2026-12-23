defmodule SpectreDoctorTest.Package do
  @moduledoc false
  use Spectre.Stack.Installable,
    id: :doctor_package,
    version: "1.0.0",
    spectre: ">= 0.3.0 and < 0.6.0",
    provides: [{:contract, :doctor_probe}]

  @impl true
  def child_specs(_installation, _opts), do: raise("doctor must not start resources")
end

defmodule SpectreDoctorTest.IncompatiblePackage do
  @moduledoc false
  use Spectre.Stack.Installable,
    id: :doctor_incompatible,
    version: "1.0.0",
    spectre: ">= 0.1.0 and < 0.3.0"
end

defmodule SpectreDoctorTest.CrashingPackage do
  @moduledoc false
  def manifest, do: raise("super-secret-package-callback")
end

defmodule SpectreDoctorTest.Stack do
  @moduledoc false
  use Spectre.Stack, id: :doctor_stack
  install(SpectreDoctorTest.Package)
end

defmodule SpectreDoctorTest.Agent do
  @moduledoc false
  use Spectre.Agent, id: :doctor_agent, version: 1, stack: SpectreDoctorTest.Stack
end

defmodule SpectreDoctorTest.SecurityProvider do
  @moduledoc false

  @behaviour Spectre.Action.Provider

  alias Spectre.Action.Spec

  @impl Spectre.Action.Provider
  def actions(_opts) do
    schema = %{type: "object", properties: %{}, additionalProperties: false}

    [
      Spec.new(name: :protected, via: :remote, visibility: :planner, schema: schema),
      Spec.new(name: :unprotected, via: :remote, visibility: :planner, schema: schema),
      Spec.new(name: :internal, via: :remote, visibility: :deterministic, schema: schema)
    ]
  end

  @impl Spectre.Action.Provider
  def execute(_action, _context, _opts), do: {:ok, :executed}
end

defmodule SpectreDoctorTest.PermissiveSchemaProvider do
  @moduledoc false

  @behaviour Spectre.Action.Provider

  alias Spectre.Action.Spec

  @impl Spectre.Action.Provider
  def actions(_opts) do
    [
      Spec.new(
        name: :metadata_only,
        via: :remote,
        visibility: :planner,
        schema: %{arity: 1}
      ),
      Spec.new(
        name: :open_object,
        via: :remote,
        visibility: :planner,
        schema: %{type: "object", properties: %{name: %{type: "string"}}}
      ),
      Spec.new(
        name: :nested_open_object,
        via: :remote,
        visibility: :planner,
        schema: %{
          type: "object",
          additionalProperties: false,
          properties: %{
            settings: %{type: "object", properties: %{enabled: %{type: "boolean"}}}
          }
        }
      )
    ]
  end

  @impl Spectre.Action.Provider
  def execute(_action, _context, _opts), do: {:ok, :executed}
end

defmodule SpectreDoctorTest.PermissiveSchemaAgent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/strategy_matrix/prompts"

  action_provider(:remote, SpectreDoctorTest.PermissiveSchemaProvider,
    allowed_hosts: ["api.example.test"]
  )

  protect({:remote, :metadata_only}, with: :confirmation)
  protect({:remote, :open_object}, with: :confirmation)
  protect({:remote, :nested_open_object}, with: :confirmation)

  policy :confirmation do
    accept(:approved, regex: ~r/^yes$/i)
    reject(:rejected, regex: ~r/^no$/i)
  end
end

defmodule SpectreDoctorTest.SecurityModel do
  @moduledoc false

  @behaviour Spectre.LLM

  @impl Spectre.LLM
  def complete(_prompt, _opts), do: {:ok, "safe"}
end

defmodule SpectreDoctorTest.SecurityAgent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/strategy_matrix/prompts"

  action_provider(:remote, SpectreDoctorTest.SecurityProvider)
  protect({:remote, :protected}, with: :confirmation)
  model(SpectreDoctorTest.SecurityModel, sanitize_reply: false)

  policy :confirmation do
    accept(:approved, regex: ~r/^yes$/i)
    reject(:rejected, regex: ~r/^no$/i)
  end
end

defmodule SpectreDoctorTest.BoundedSecurityAgent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/strategy_matrix/prompts"

  action_provider(:remote, SpectreDoctorTest.SecurityProvider,
    allowed_hosts: ["api.example.test"]
  )

  protect({:remote, :protected}, with: :confirmation)
  protect({:remote, :unprotected}, with: :confirmation)

  policy :confirmation do
    accept(:approved, regex: ~r/^yes$/i)
    reject(:rejected, regex: ~r/^no$/i)
  end
end

defmodule SpectreDoctorTest.FailingSecurityProvider do
  @moduledoc false

  @behaviour Spectre.Action.Provider

  @impl Spectre.Action.Provider
  def actions(_opts), do: {:error, :catalog_unavailable}

  @impl Spectre.Action.Provider
  def execute(_action, _context, _opts), do: {:error, :unavailable}
end

defmodule SpectreDoctorTest.FailingSecurityAgent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/strategy_matrix/prompts"

  action_provider(:remote, SpectreDoctorTest.FailingSecurityProvider,
    allowed_hosts: ["api.example.test"]
  )
end

defmodule SpectreDoctorTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Spectre.Doctor, as: DoctorTask
  alias Spectre.Doctor
  alias Spectre.Doctor.Report

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(shell) end)
  end

  test "Doctor composes public contracts without store IO or resource startup" do
    assert {:ok, report} =
             Doctor.run(agent: SpectreDoctorTest.Agent, packages: [SpectreDoctorTest.Package])

    assert report.status == :ok
    checks = Map.new(report.checks, &{&1.id, &1})
    assert checks["agent.definition"].code == :agent_definition_valid
    assert checks["agent.manifest"].code == :agent_manifest_verified
    assert checks["stack.compatibility"].code == :stack_definition_valid
    assert checks["packages.compatibility"].code == :packages_matrix_valid
    refute Enum.any?(Map.keys(checks), &String.starts_with?(&1, "ecosystem."))

    json = Report.format(report, :json)
    refute json =~ "super-secret"
    refute json =~ "doctor must not"
    assert Spectre.JSON.decode!(json)["status"] == "ok"
  end

  test "failures and option validation expose stable codes without reasons" do
    assert {:ok, incompatible} =
             Doctor.run(packages: [SpectreDoctorTest.IncompatiblePackage])

    assert %{status: :error, code: :packages_matrix_invalid} =
             find(incompatible, "packages.compatibility")

    assert {:ok, crashing} = Doctor.run(packages: [SpectreDoctorTest.CrashingPackage])
    assert %{code: :packages_matrix_invalid} = find(crashing, "packages.compatibility")
    refute Report.format(crashing, :json) =~ "super-secret-package-callback"

    missing_agent = Module.concat(__MODULE__, MissingAgent)
    assert {:ok, invalid_agent} = Doctor.run(agent: missing_agent)
    assert %{status: :error, code: :agent_not_loaded} = find(invalid_agent, "agent.definition")

    assert {:error, :unknown_doctor_options} = Doctor.run(satellites: [secret: "hidden"])
    assert {:error, {:invalid_doctor_option, :packages}} = Doctor.run(packages: %{})
    assert {:error, :unknown_doctor_options} = Doctor.run(consents: %{})
    assert {:error, :invalid_doctor_options} = Doctor.run([:not_a_keyword])
  end

  test "security diagnostics report planner, egress and sanitization gaps" do
    assert {:ok, report} =
             Doctor.run(agent: SpectreDoctorTest.SecurityAgent)

    assert report.status == :warning

    assert %{
             status: :warning,
             code: :unprotected_planner_actions,
             details: %{planner_action_count: 2, unprotected_count: 1}
           } = find(report, "agent.planner_action_protection")

    assert %{status: :ok, code: :planner_action_schemas_bounded} =
             find(report, "agent.planner_action_schema")

    assert %{
             status: :warning,
             code: :executor_egress_allowlist_missing,
             details: %{executor_count: 1, unbounded_count: 1}
           } = find(report, "agent.executor_egress")

    assert %{status: :warning, code: :reply_sanitization_disabled} =
             find(report, "agent.reply_sanitization")

    assert {:ok, bounded} = Doctor.run(agent: SpectreDoctorTest.BoundedSecurityAgent)

    assert %{status: :skipped, code: :gam_policy_requires_runtime_configuration} =
             find(bounded, "agent.planner_action_protection")

    assert %{status: :ok, code: :planner_action_schemas_bounded} =
             find(bounded, "agent.planner_action_schema")

    assert %{status: :ok, code: :executor_egress_bounded} =
             find(bounded, "agent.executor_egress")

    assert %{status: :ok, code: :reply_sanitization_enabled} =
             find(bounded, "agent.reply_sanitization")

    assert {:ok, failed_catalog} = Doctor.run(agent: SpectreDoctorTest.FailingSecurityAgent)

    assert %{status: :error, code: :planner_action_catalog_unavailable} =
             find(failed_catalog, "agent.planner_action_protection")

    assert %{status: :error, code: :planner_action_schema_catalog_unavailable} =
             find(failed_catalog, "agent.planner_action_schema")

    assert {:ok, permissive_schema} =
             Doctor.run(agent: SpectreDoctorTest.PermissiveSchemaAgent)

    assert %{
             status: :warning,
             code: :planner_action_schemas_permissive,
             details: %{
               finding_count: 3,
               unconstrained_count: 1,
               open_object_count: 2,
               closure_scope: :declared_object_schemas
             }
           } = find(permissive_schema, "agent.planner_action_schema")
  end

  test "Report contract v1 is fixture-pinned, redacted, and strict-aware" do
    report = %Report{
      contract_version: Doctor.contract_version(),
      spectre_version: Spectre.version(),
      status: :warning,
      checks: [
        %{
          id: "fixture.warning",
          status: :warning,
          code: :fixture_warning,
          summary: "informational",
          details: %{opaque: {:secret, "must-not-leak"}}
        }
      ],
      summary: %{total: 1, passed: 0, warnings: 1, errors: 0, skipped: 0}
    }

    assert Report.to_map(report) == %{
             contract_version: 1,
             spectre_version: Spectre.version(),
             status: "warning",
             checks: [
               %{
                 id: "fixture.warning",
                 status: "warning",
                 code: "fixture_warning",
                 summary: "informational",
                 details: %{"opaque" => "<redacted>"}
               }
             ],
             summary: %{total: 1, passed: 0, warnings: 1, errors: 0, skipped: 0}
           }

    assert Report.acceptable?(report)
    refute Report.acceptable?(report, strict: true)
    refute Report.format(report, :json) =~ "must-not-leak"
  end

  test "Mix task renders JSON and uses stable failures" do
    Mix.Task.reenable("app.config")
    assert :ok = DoctorTask.run(["--format", "json"])
    assert_receive {:mix_shell, :info, [json]}
    assert %{"status" => "ok"} = Spectre.JSON.decode!(json)

    assert_raise Mix.Error, ~r/\[spectre_doctor_invalid_format\]/, fn ->
      DoctorTask.run(["--format", "yaml"])
    end

    assert_raise Mix.Error, ~r/\[spectre_doctor_failed\]/, fn ->
      DoctorTask.run(["--agent", "SpectreDoctorTest.CrashingPackage"])
    end
  end

  defp find(report, id), do: Enum.find(report.checks, &(&1.id == id))
end
