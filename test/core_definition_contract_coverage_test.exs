defmodule SpectreCoreDefinitionContractCoverageTest.Agent do
  @moduledoc false

  use Spectre.Agent, id: :core_definition_contract_coverage

  operation(:impure_condition, {__MODULE__, :impure_condition},
    input: :any,
    output: :any,
    side_effect: :none
  )

  operation(:pure_condition, {__MODULE__, :pure_condition},
    input: :any,
    output: :boolean,
    side_effect: :none
  )

  def impure_condition(_input), do: true
  def pure_condition(_input), do: true
end

defmodule SpectreCoreDefinitionContractCoverageTest do
  use ExUnit.Case, async: true

  alias Spectre.Definition
  alias Spectre.Definition.Canonical
  alias Spectre.Definition.Canonical.Lowerer
  alias Spectre.Definition.Canonical.PromptLowerer
  alias Spectre.Definition.Validator
  alias Spectre.Execution.Program
  alias Spectre.Extension.Mount, as: ExtensionMount
  alias Spectre.Prompt.Operation
  alias Spectre.Skill.Definition, as: SkillDefinition

  alias SpectreCoreDefinitionContractCoverageTest.Agent

  test "Canonical public constructors return stable errors for malformed transport data" do
    assert {:error, {:invalid_canonical_definition, :binary}} = Canonical.new("bad")
    assert {:error, {:invalid_canonical_definition, :list}} = Canonical.new([:bad])
    assert {:error, {:invalid_canonical_definition, :tuple}} = Canonical.new({:bad})

    assert_raise ArgumentError, ~r/invalid canonical Definition/, fn ->
      Canonical.new!(%{})
    end

    assert_raise ArgumentError, ~r/cannot lower Definition/, fn ->
      Canonical.lower!(:not_a_spectre_definition)
    end

    assert {:error, {:invalid_canonical_definition_data, :map}} =
             Canonical.from_data(URI.parse("/not-canonical"))

    assert {:error, {:invalid_canonical_definition_data, :list}} = Canonical.from_data([])

    assert {:error, {:invalid_canonical_definition_binary, :other}} = Canonical.decode(42)

    valid = Canonical.new!(kind: :agent, id: :transport, declared_version: 1, origin: :runtime)
    data = Canonical.to_data(valid)

    assert {:error, {:invalid_canonical_definition_components, :other}} =
             data |> Map.put("components", :bad) |> Canonical.from_data()

    assert {:error, {:invalid_definition_component_data, :other}} =
             data |> Map.put("components", [42]) |> Canonical.from_data()

    assert {:error, :invalid_canonical_definition_component} =
             Canonical.new(
               kind: :agent,
               id: :transport,
               declared_version: 1,
               origin: :runtime,
               components: [%{}]
             )
  end

  test "compiled definitions reject retired Work handlers" do
    assert {:error, :unsupported_work_handler} =
             Lowerer.lower(definition(rules: [%{label: :old, handler: {:work, __MODULE__, []}}]))
  end

  test "compiled prompt lowering rejects executable and unregistered conditions" do
    invalid_inject =
      definition(rules: [%{label: :ask, handler: {:ask, :missing, inject: 42}}])

    assert {:error, {:invalid_compiled_prompt, message}} = PromptLowerer.lower(invalid_inject)
    assert message =~ "invalid inject specification"

    unsupported = prompt_operation(:unsupported, {:provider, Agent, :impure_condition}, :task)

    assert {:error, {:unsupported_compiled_prompt_source, :unsupported, _source}} =
             PromptLowerer.lower(definition(injections: [unsupported]))

    anonymous =
      prompt_operation(:anonymous, {:provider, Agent, :impure_condition}, :context,
        condition: fn _value -> true end
      )

    assert {:error, :anonymous_prompt_condition_not_registered} =
             PromptLowerer.lower(definition(injections: [anonymous]))

    invalid_condition =
      prompt_operation(:invalid, {:provider, Agent, :impure_condition}, :context,
        condition: :invalid
      )

    assert {:error, {:invalid_compiled_prompt_condition, :invalid}} =
             PromptLowerer.lower(definition(injections: [invalid_condition]))

    impure =
      prompt_operation(:impure, {:provider, Agent, :impure_condition}, :context,
        condition: {:predicate, :impure_condition}
      )

    assert {:error, {:prompt_condition_not_pure_boolean, :impure_condition}} =
             PromptLowerer.lower(definition(injections: [impure]))

    pure =
      prompt_operation(:pure, {:provider, Agent, :pure_condition}, :context,
        condition: {:predicate, :pure_condition},
        trust: :data
      )

    assert {:ok, [_fragment]} = PromptLowerer.lower(definition(injections: [pure]))

    unknown =
      prompt_operation(:unknown, {:provider, Agent, :pure_condition}, :context,
        condition: {:predicate, :missing_condition}
      )

    assert {:error, {:operation_not_registered, :missing_condition}} =
             PromptLowerer.lower(definition(injections: [unknown]))

    outside = prompt_operation(:outside, {:prompt, "../outside.text.heex"}, :task)

    assert {:error, {:compiled_prompt_resolution_failed, :outside, {:prompt_outside_root, _, _}}} =
             PromptLowerer.lower(definition(injections: [outside]))
  end

  test "Definition Validator reports malformed infrastructure at the declaration boundary" do
    assert Validator.validate!(definition(config: [history: nil]))

    assert Validator.validate!(
             definition(config: [history_summary: fn _history, _opts -> :summary end])
           )

    assert_invalid(definition(config: [history_summary: :bad]), "invalid_history_summarizer")
    assert_invalid(definition(stack_refs: [:orphan]), "stack_refs_without_stack")
    assert_invalid(definition(stack: __MODULE__.MissingStack), "unknown_stack")
    assert_invalid(definition(stack: "bad"), "invalid_stack")

    assert Validator.validate!(definition(config: [turn_handlers: [:handler]]))

    assert_invalid(
      definition(config: [turn_handlers: [:handler, 42]]),
      "invalid_turn_handler"
    )

    extension = %ExtensionMount{id: :duplicate, module: __MODULE__}

    assert_invalid(
      definition(extensions: [extension, extension]),
      "duplicate_extension"
    )

    assert_invalid(definition(extensions: :bad), "invalid_extensions")

    assert_invalid(
      definition(kind: :skill, extensions: [extension]),
      "skills_cannot_mount_extensions"
    )

    action_requirement = %{kind: :action, name: :lookup, mode: :read}

    assert Validator.validate!(definition(kind: :skill, requirements: [action_requirement]))

    operation_rule = %{label: :LOOKUP, handler: {:operation, :lookup, []}}

    assert_invalid(
      definition(kind: :skill, rules: [operation_rule]),
      "Skill operation :lookup must be declared"
    )

    assert_invalid(
      definition(before_actions: [%{action: :lookup}]),
      "invalid_before_action"
    )
  end

  test "runtime Skill canonical loading rejects forged execution contracts" do
    definition = execution_skill()
    canonical = SkillDefinition.canonical(definition)

    assert {:error, {:unknown_skill_work, :missing}} =
             SkillDefinition.work(definition, :missing)

    assert {:error, {:unknown_skill_work, 42}} = SkillDefinition.work(definition, 42)

    assert {:error, {:invalid_runtime_works, :other}} =
             SkillDefinition.new(%{id: :invalid_works, publisher_ref: "host:test", works: :bad})

    [program] = SkillDefinition.works(definition)

    assert {:error, {:duplicate_runtime_work, "contract_work"}} =
             SkillDefinition.new(%{
               id: :duplicate_works,
               publisher_ref: "host:test",
               works: [Program.to_data(program), Program.to_data(program)]
             })

    for {update, expected} <- [
          {&%{&1 | schema_ref: "spectre.definition.execution/999"},
           {:invalid_skill_execution_schema_ref, "spectre.definition.execution/999"}},
          {&%{&1 | criticality: :advisory}, {:invalid_skill_execution_criticality, :advisory}},
          {&%{&1 | payload: []}, {:invalid_skill_execution_payload, :list}},
          {&%{&1 | payload: Map.put(&1.payload, :extra, true)},
           :unknown_skill_execution_payload_fields}
        ] do
      forged = rewrite_component(canonical, :execution, update)
      assert {:error, ^expected} = SkillDefinition.from_canonical(forged)
    end

    undeclared_operation =
      rewrite_component(canonical, :requirements, fn component ->
        %{component | payload: %{component.payload | requested: []}}
      end)

    assert {:error, {:undeclared_execution_operation_ref, "contract_work", "lookup"}} =
             SkillDefinition.from_canonical(undeclared_operation)

    unsupported_handler =
      rewrite_component(canonical, :routing, fn component ->
        rule = %{
          label: :unsupported,
          flow_path: [:runtime],
          checks: [{:text, "run"}],
          regex: [],
          bag: [],
          jaro: [],
          embedding: [],
          handler: %{kind: :custom}
        }

        %{component | payload: %{component.payload | rules: [rule]}}
      end)

    assert {:error, {:invalid_skill_handler, 0, {:unsupported_runtime_skill_handler, :custom}}} =
             SkillDefinition.from_canonical(unsupported_handler)

    invalid_applicability =
      rewrite_component(canonical, :applicability, fn component ->
        %{component | payload: %{component.payload | declared: []}}
      end)

    assert {:error, {:invalid_canonical_skill_applicability, []}} =
             SkillDefinition.from_canonical(invalid_applicability)
  end

  test "runtime Skill revalidates prompt evidence referenced by Work programs" do
    canonical = inference_skill() |> SkillDefinition.canonical()

    renamed_prompt =
      rewrite_component(canonical, :prompt_fragments, fn component ->
        [fragment] = component.payload.fragments
        %{component | payload: %{component.payload | fragments: [%{fragment | id: :renamed}]}}
      end)

    assert {:error, {:unknown_execution_prompt_ref, "prompt_contract_work", "prompt"}} =
             SkillDefinition.from_canonical(renamed_prompt)

    invalid_enum =
      rewrite_component(canonical, :prompt_fragments, fn component ->
        [fragment] = component.payload.fragments
        %{component | payload: %{component.payload | fragments: [%{fragment | visibility: 42}]}}
      end)

    assert {:error,
            {:invalid_canonical_skill_prompt_fragment, 0,
             {:invalid_runtime_skill_enum, 42, _allowed}}} =
             SkillDefinition.from_canonical(invalid_enum)
  end

  test "runtime Skill routes reject code-shaped and nonportable Work references" do
    attrs = execution_skill_attrs()
    [flow] = attrs.flows
    [route] = flow.routes

    for {work, expected} <- [
          {__MODULE__, {:runtime_skill_code_reference_forbidden, :work_ref}},
          {nil, {:invalid_runtime_skill_name, :work_ref, nil}},
          {:missing, {:unknown_runtime_skill_work, :missing}}
        ] do
      forged_route = %{route | handler: {:work, work}}

      assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_route, 0, ^expected}}} =
               attrs
               |> Map.put(:flows, [%{flow | routes: [forged_route]}])
               |> SkillDefinition.new()
    end

    operation_route = %{route | handler: {:operation, self()}}

    assert {:error,
            {:invalid_runtime_flow, 0,
             {:invalid_runtime_route, 0, {:undeclared_runtime_skill_operation, _pid}}}} =
             attrs
             |> Map.put(:flows, [%{flow | routes: [operation_route]}])
             |> SkillDefinition.new()
  end

  defp definition(overrides) do
    overrides
    |> Map.new()
    |> then(&struct(%Definition{id: :coverage_definition, owner: Agent}, &1))
  end

  defp prompt_operation(id, source, target, opts \\ []) do
    %Operation{
      id: id,
      source: source,
      scope: :definition,
      target: target,
      position: :end,
      condition: Keyword.get(opts, :condition),
      required?: true,
      trust: Keyword.get(opts, :trust, :instruction),
      opts: []
    }
  end

  defp assert_invalid(definition, expected) do
    error = assert_raise ArgumentError, fn -> Validator.validate!(definition) end
    assert Exception.message(error) =~ expected
  end

  defp execution_program do
    Program.new!(%{
      id: :contract_work,
      entry: :call,
      budget: %{steps: 2, attempts: 2},
      nodes: [
        %{id: :call, kind: :step, operation: :lookup, next: :done},
        %{id: :done, kind: :complete, output: :state}
      ]
    })
  end

  defp execution_skill_attrs do
    %{
      id: :contract_skill,
      publisher_ref: "host:contract-coverage",
      operation_refs: [:lookup],
      works: [Program.to_data(execution_program())],
      flows: [
        %{
          id: :runtime,
          routes: [
            %{
              label: :RUN,
              match: {:exact, "run"},
              handler: {:work, :contract_work},
              input: :input
            }
          ]
        }
      ]
    }
  end

  defp execution_skill, do: execution_skill_attrs() |> SkillDefinition.new!()

  defp inference_skill do
    program =
      Program.new!(%{
        id: :prompt_contract_work,
        entry: :infer,
        budget: %{steps: 2, attempts: 2},
        nodes: [
          %{
            id: :infer,
            kind: :infer,
            operation: :infer,
            prompt: :prompt,
            profile_ref: :balanced,
            next: :done
          },
          %{id: :done, kind: :complete, output: :state}
        ]
      })

    SkillDefinition.new!(%{
      id: :prompt_contract_skill,
      publisher_ref: "host:contract-coverage",
      prompt_budget: 32,
      prompt_fragments: [%{id: :prompt, content: "Safe {{input.text}}", token_cap: 8}],
      works: [Program.to_data(program)]
    })
  end

  defp rewrite_component(canonical, type, update) do
    components =
      Enum.map(canonical.components, fn component ->
        if component.component_type == type, do: update.(component), else: component
      end)

    canonical
    |> Map.from_struct()
    |> Map.put(:components, components)
    |> Canonical.new!()
  end
end
