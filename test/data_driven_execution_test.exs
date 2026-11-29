defmodule SpectreDataDrivenExecutionTest.Operations do
  @moduledoc false

  def echo(input, _context), do: {:ok, input}

  def continue?(input, _context) when is_map(input) do
    {:ok, Map.get(input, :continue, Map.get(input, "continue", false))}
  end

  def allow_prompt(_input, _context), do: {:ok, true}
  def deny_prompt(_input, _context), do: {:ok, false}
  def invalid_prompt(_input, _context), do: {:ok, %{not: :boolean}}

  def migrate(%{state: state}, _context), do: {:ok, Map.put(state, "schema", 2)}
  def external(_input, _context), do: raise("rehearsal dispatched a real Effect")
end

defmodule SpectreDataDrivenExecutionTest.Agent do
  @moduledoc false

  use Spectre.Agent, id: :data_driven_execution_host

  alias SpectreDataDrivenExecutionTest.Operations

  operation(:echo, {Operations, :echo}, input: :map, output: :map, side_effect: :none)

  operation(:retry_echo, {Operations, :echo},
    input: :map,
    output: :map,
    side_effect: :none,
    retry: %{max_attempts: 2, base_delay_ms: 0, max_delay_ms: 0}
  )

  operation(:continue, {Operations, :continue?},
    input: :map,
    output: :boolean,
    domain: [true, false],
    side_effect: :none
  )

  operation(:infer, :inference,
    kind: :cognitive,
    input: :any,
    output: :any,
    side_effect: :none
  )

  operation(:migrate, {Operations, :migrate}, input: :map, output: :map, side_effect: :none)

  operation(:external, {Operations, :external},
    input: :map,
    output: :map,
    side_effect: :non_idempotent
  )

  operation(:prompt_allow, {Operations, :allow_prompt},
    input: :map,
    output: :boolean,
    side_effect: :none
  )

  operation(:prompt_deny, {Operations, :deny_prompt},
    input: :map,
    output: :boolean,
    side_effect: :none
  )

  operation(:prompt_invalid, {Operations, :invalid_prompt},
    input: :map,
    output: :boolean,
    side_effect: :none
  )

  operation(:prompt_impure, {Operations, :allow_prompt},
    input: :map,
    output: :boolean,
    side_effect: :idempotent
  )
end

defmodule SpectreDataDrivenExecutionTest do
  use ExUnit.Case, async: true

  alias Spectre.Definition.Canonical
  alias Spectre.Execution.Expression
  alias Spectre.Execution.Program
  alias Spectre.Prompt.Fragment
  alias Spectre.Prompt.Materializer, as: PromptMaterializer
  alias Spectre.Activity.Definition, as: ActivityDefinition
  alias SpectreDataDrivenExecutionTest.Agent
  alias SpectreDataDrivenExecutionTest.Operations

  test "inert Program identifiers do not depend on loaded Erlang module names" do
    assert {:ok, program} =
             Program.new(%{
               id: :timer,
               version: 1,
               entry: :queue,
               input: :map,
               state: :map,
               initial: :input,
               budget: %{steps: 2, attempts: 2},
               nodes: [
                 %{id: :queue, kind: :step, operation: :echo, next: :done},
                 %{id: :done, kind: :complete}
               ]
             })

    assert program.id == "timer"
    assert program.entry == "queue"
    assert Map.has_key?(program.nodes, "queue")
  end

  test "Program identity survives JSON with inference constraints and authored atoms" do
    program =
      Program.new!(%{
        id: :json_transport,
        entry: :infer,
        input: :map,
        state: :map,
        initial: {:fixed, %{status: :ready}},
        budget: %{steps: 2, attempts: 2},
        metadata: %{mode: :safe},
        nodes: [
          %{
            id: :infer,
            kind: :infer,
            operation: :infer,
            prompt: :prompt,
            constraints: %{
              minimum_level: :deep,
              preferred_level: :deep,
              risk: :medium,
              privacy: :local_only,
              maximum_cost_tier: :medium
            },
            next: :failed,
            metadata: %{source: :fixture}
          },
          %{id: :failed, kind: :fail, reason: :boom}
        ]
      })

    assert {:ok, restored} =
             program
             |> Program.to_data()
             |> Spectre.JSON.encode!()
             |> Spectre.JSON.decode!()
             |> Program.from_data()

    assert restored == program
    assert restored.digest == program.digest
  end

  test "deep runtime Work data is rejected without crashing Activity ingestion" do
    expression =
      Enum.reduce(1..200, {:fixed, "leaf"}, fn _depth, nested ->
        %{kind: :list, items: [nested]}
      end)

    program = %{
      id: :deep_work,
      entry: :done,
      initial: expression,
      budget: %{steps: 1, attempts: 1},
      nodes: [%{id: :done, kind: :complete, output: :state}]
    }

    assert {:error, {:invalid_runtime_work, 0, {:execution_expression_depth_exceeded, 48}}} =
             ActivityDefinition.new(%{
               id: :deep_activity_mount,
               publisher_ref: "host:depth-test",
               works: [program]
             })
  end

  test "a canonical Activity revalidates its exact Work and operation requirements on load" do
    definition = runtime_activity_mount(loop_program())
    canonical = ActivityDefinition.canonical(definition)

    assert {:ok, encoded} = Canonical.encode(canonical)
    assert {:ok, decoded} = Canonical.decode(encoded)
    assert {:ok, restored} = ActivityDefinition.from_canonical(decoded)
    assert [program] = ActivityDefinition.works(restored)
    assert program.digest == loop_program().digest

    assert MapSet.new(ActivityDefinition.operation_refs(restored)) ==
             MapSet.new(["continue", "echo"])

    execution = component(decoded, :execution)

    tampered =
      rewrite_component(decoded, :execution, fn payload ->
        update_in(payload, [:programs, Access.at(0), :digest], &(&1 <> "tampered"))
      end)

    assert {:error,
            {:invalid_canonical_activity_mount_work, 0,
             {:execution_program_digest_mismatch, _declared, _actual}}} =
             ActivityDefinition.from_canonical(tampered)

    smuggled_handler =
      rewrite_component(decoded, :routing, fn payload ->
        update_in(payload, [:rules, Access.at(0), :handler], &Map.put(&1, :controller_ref, Agent))
      end)

    assert {:error,
            {:invalid_activity_mount_handler, 0, :unknown_runtime_activity_mount_handler_fields}} =
             ActivityDefinition.from_canonical(smuggled_handler)

    assert execution.schema_ref == "spectre.definition.execution/1"
    assert execution.criticality == :must_understand
  end

  test "authored data cannot inject modules, MFA, unbounded cycles or impure predicates" do
    base = Program.to_data(loop_program())

    injected_nodes =
      Enum.map(base.nodes, fn
        %{id: "echo"} = node -> Map.put(node, :operation_ref, Agent)
        node -> node
      end)

    assert {:error,
            {:invalid_execution_node, _index,
             {:execution_code_reference_forbidden, :operation_ref}}} =
             Program.new(%{base | nodes: injected_nodes})

    assert {:error, {:unbounded_execution_cycle, _ids}} =
             Program.new(%{
               id: :cycle,
               entry: :one,
               budget: %{steps: 2, attempts: 2},
               nodes: [
                 %{id: :one, kind: :step, operation: :echo, next: :two},
                 %{id: :two, kind: :step, operation: :echo, next: :one}
               ]
             })

    assert {:error, {:execution_repeat_control_cycle, ["repeat"]}} =
             Program.new(%{
               id: :control_cycle,
               entry: :repeat,
               budget: %{steps: 2, attempts: 2},
               nodes: [
                 %{
                   id: :repeat,
                   kind: :repeat,
                   body: :repeat,
                   next: :done,
                   max_iterations: 1
                 },
                 %{id: :done, kind: :complete, output: :state}
               ]
             })

    assert {:error, :execution_program_security_is_host_owned} =
             base |> Map.put(:security, %{allow_immediate_pause: true}) |> Program.new()

    assert {:error, :execution_program_requires_step_limit} =
             base |> put_in([:budget, :steps], 1.5) |> Program.new()

    assert {:error, {:ambiguous_execution_program_field, :program, :security}} =
             base
             |> Map.put("security", %{"allow_code" => true})
             |> Program.new()

    assert {:error,
            {:invalid_execution_node, _index,
             {:ambiguous_execution_program_field, :node, :operation_ref}}} =
             base
             |> Map.update!(:nodes, fn nodes ->
               Enum.map(nodes, fn
                 %{id: "echo"} = node -> Map.put(node, "operation_ref", "other")
                 node -> node
               end)
             end)
             |> Program.new()

    assert {:error, {:ambiguous_execution_program_field, :budget, :steps}} =
             base
             |> update_in([:budget], &Map.put(&1, "steps", 99))
             |> Program.new()

    assert {:error, {:ambiguous_execution_program_field, :budget, :pages}} =
             base
             |> Map.delete(:digest)
             |> update_in([:budget], &(&1 |> Map.put(:pages, 1) |> Map.put("pages", 2)))
             |> Program.new()

    assert {:error,
            {:invalid_execution_node, _index,
             {:duplicate_execution_name, :operation_ref, :operation}}} =
             base
             |> Map.update!(:nodes, fn nodes ->
               Enum.map(nodes, fn
                 %{id: "echo"} = node -> Map.put(node, :operation, :echo)
                 node -> node
               end)
             end)
             |> Program.new()

    atom_operation =
      base
      |> Map.delete(:digest)
      |> Map.update!(:nodes, fn nodes ->
        Enum.map(nodes, fn
          %{id: "echo"} = node -> Map.put(node, :operation_ref, :os)
          node -> node
        end)
      end)
      |> Program.new!()

    string_operation =
      base
      |> Map.delete(:digest)
      |> Map.update!(:nodes, fn nodes ->
        Enum.map(nodes, fn
          %{id: "echo"} = node -> Map.put(node, :operation_ref, "os")
          node -> node
        end)
      end)
      |> Program.new!()

    assert atom_operation == string_operation
    assert Program.operation_refs(atom_operation) == ["continue", "os"]

    conflicting_profile =
      inference_program()
      |> Program.to_data()
      |> Map.update!(:nodes, fn nodes ->
        Enum.map(nodes, fn
          %{kind: :infer} = node -> Map.put(node, :profile_ref, :fast)
          node -> node
        end)
      end)

    assert {:error,
            {:invalid_execution_node, _index,
             {:conflicting_execution_inference_profile, :deep, :fast}}} =
             Program.new(conflicting_profile)

    assert {:error, :duplicate_execution_object_key} =
             Expression.normalize(%{
               kind: :object,
               fields: %{:answer => {:fixed, 1}, "answer" => {:fixed, 2}}
             })

    operations =
      Agent.__spectre_config__()
      |> Keyword.fetch!(:operations)
      |> Enum.map(fn
        %{id: :continue} = spec -> %{spec | side_effect: :idempotent}
        spec -> spec
      end)

    impure_agent =
      Module.concat(__MODULE__, "Impure#{System.unique_integer([:positive])}")

    Module.create(
      impure_agent,
      quote do
        def __spectre_config__, do: [operations: unquote(Macro.escape(operations))]
      end,
      Macro.Env.location(__ENV__)
    )

    assert {:error, {:execution_predicate_must_be_pure, "decide", :continue, :idempotent}} =
             Program.validate_bindings(loop_program(), impure_agent)
  end

  test "prompt predicates are registry-bound, pure, boolean and actually control placement" do
    assert {:ok, %{"predicate_ref" => "prompt_allow"}} =
             Spectre.Prompt.Predicate.ref_data(:prompt_allow)

    assert {:ok, %{"predicate_ref" => "prompt_allow"}} =
             Spectre.Prompt.Predicate.ref_data("prompt_allow")

    assert {:error, {:invalid_prompt_predicate_ref, nil}} =
             Spectre.Prompt.Predicate.ref_data(nil)

    assert {:error, :prompt_predicate_registry_required} =
             Spectre.Prompt.Predicate.evaluate(
               %{predicate_ref: "prompt_allow"},
               Spectre.Input.new("accepted"),
               %{},
               []
             )

    assert {:error, {:invalid_prompt_predicate_ref, %{}}} =
             Spectre.Prompt.Predicate.validate_ref(Agent, %{})

    {:ok, content, placeholders} = Fragment.close_template("Input <%= @input.text %>")

    fragment =
      Fragment.canonical!(%{
        id: :conditional_prompt,
        content: content,
        scope: :execution,
        target: :context,
        position: :end,
        source: %{kind: :runtime},
        trust: :data,
        placeholders: placeholders,
        token_cap: 32,
        condition_ref: %{"predicate_ref" => "prompt_allow"}
      })

    assert {:ok, "Input accepted", evidence} =
             PromptMaterializer.render(fragment, "accepted", %{}, agent: Agent)

    assert evidence["predicate_ref"] == "prompt_allow"
    assert evidence["matched"]

    denied =
      fragment
      |> Map.from_struct()
      |> Map.put(:condition_ref, %{"predicate_ref" => "prompt_deny"})
      |> Map.put(:digest, nil)
      |> Fragment.canonical!()

    assert {:ok, "", %{"matched" => false, "predicate_ref" => "prompt_deny"}} =
             PromptMaterializer.render(denied, "must not appear", %{}, agent: Agent)

    missing =
      fragment
      |> Map.from_struct()
      |> Map.put(:condition_ref, %{"predicate_ref" => "not_registered"})
      |> Map.put(:digest, nil)
      |> Fragment.canonical!()

    assert {:error, {:operation_not_registered, "not_registered"}} =
             PromptMaterializer.render(missing, "blocked", %{}, agent: Agent)

    invalid =
      fragment
      |> Map.from_struct()
      |> Map.put(:condition_ref, %{"predicate_ref" => "prompt_invalid"})
      |> Map.put(:digest, nil)
      |> Fragment.canonical!()

    assert {:error, {:prompt_predicate_returned_non_boolean, _condition_ref}} =
             PromptMaterializer.render(invalid, "blocked", %{}, agent: Agent)

    assert {:error, {:prompt_condition_not_pure_boolean, _condition_ref}} =
             Spectre.Prompt.Predicate.validate_ref(Agent, %{
               "predicate_ref" => "prompt_impure"
             })
  end

  test "rendered prompt bytes cannot expand beyond the fragment token cap" do
    {:ok, content, placeholders} = Fragment.close_template("<%= @input.text %>")

    fragment =
      Fragment.canonical!(%{
        id: :bounded_render,
        content: content,
        scope: :execution,
        target: :context,
        position: :end,
        source: %{kind: :runtime},
        trust: :data,
        placeholders: placeholders,
        token_cap: 4
      })

    assert {:ok, "short", %{"input.text" => "short"}} =
             PromptMaterializer.render(fragment, "short", %{})

    assert {:error, {:rendered_prompt_fragment_over_budget, :bounded_render, 25, 4}} =
             PromptMaterializer.render(fragment, String.duplicate("x", 100), %{})
  end

  test "the closed inspect renderer handles portable values without opening code execution" do
    assert {:ok, content, placeholders} =
             Fragment.close_template("State: <%= inspect(@state.data) %>")

    fragment =
      Fragment.canonical!(%{
        id: :portable_state,
        content: content,
        scope: :execution,
        target: :context,
        position: :end,
        source: %{kind: :compiled_asset},
        trust: :data,
        placeholders: placeholders
      })

    assert {:ok, "State: %{count: 2}", %{"state.data" => %{count: 2}}} =
             PromptMaterializer.render(fragment, "ignored", %{state: %{data: %{count: 2}}})

    assert {:error, {:non_scalar_runtime_prompt_value, "state.data", :other}} =
             PromptMaterializer.render(fragment, "ignored", %{state: %{data: self()}})
  end

  test "prompt materialization protects input evidence and rejects non-static fragments" do
    fragment =
      Fragment.canonical!(%{
        id: :protected_input,
        content: "Resolve {{input.text}} for {{audience}}",
        scope: :execution,
        target: :context,
        position: :end,
        source: %{kind: :runtime},
        trust: :data,
        placeholders: %{
          "audience" => %{
            path: ["audience"],
            renderer_ref: "spectre.renderer.text/1"
          },
          "input.text" => %{
            path: ["input", "text"],
            renderer_ref: "spectre.renderer.text/1"
          }
        }
      })

    assert {:ok, "Resolve honest for operator",
            %{"audience" => :operator, "input.text" => "honest"}} =
             PromptMaterializer.render(fragment, "honest", %{
               "input" => %{"text" => "string-spoof"},
               input: %{text: "atom-spoof"},
               audience: :operator
             })

    dynamic =
      Fragment.canonical!(%{
        id: :dynamic_context,
        content: nil,
        scope: :execution,
        target: :context,
        position: :end,
        source: %{kind: :runtime},
        trust: :data
      })

    assert {:error, {:dynamic_prompt_fragment_not_materializable, :dynamic_context}} =
             PromptMaterializer.render(dynamic, "honest", %{})

    assert {:error, :prompt_materialization_fragment_digest_mismatch} =
             PromptMaterializer.render(
               %{fragment | content: "Changed {{input.text}} for {{audience}}"},
               "honest",
               %{}
             )

    assert {:error,
            {:invalid_prompt_materialization_fragment,
             {:prompt_placeholder_schema_mismatch, [], ["audience", "input.text"]}}} =
             PromptMaterializer.render(%{fragment | placeholders: %{}}, "honest", %{})

    assert {:error, {:invalid_prompt_materialization_context, :list}} =
             PromptMaterializer.render(fragment, "honest", [])

    assert {:error, {:invalid_activity_mount_input, :other}} =
             PromptMaterializer.render(fragment, fn -> :not_data end, %{audience: :operator})
  end

  test "malformed program budgets return validation errors without raising" do
    data = Program.to_data(loop_program())

    for {budget, shape} <- [{:invalid, :atom}, {42, :other}, {"invalid", :binary}] do
      assert {:error, {:invalid_execution_program_budget, ^shape}} =
               Program.new(Map.put(data, :budget, budget))
    end
  end

  defp loop_program do
    Program.new!(%{
      id: :bounded_loop,
      version: 1,
      entry: :repeat,
      input: :any,
      state: :map,
      update: :map,
      initial: {:fixed, %{"continue" => true}},
      mutable_paths: [["continue"]],
      budget: %{steps: 8, attempts: 8, retries: 2, duration_ms: 5_000, cost: 10},
      nodes: [
        %{id: :repeat, kind: :repeat, body: :echo, next: :decide, max_iterations: 2},
        %{
          id: :echo,
          kind: :step,
          operation: :echo,
          input: :state,
          save_as: ["last"],
          next: :repeat
        },
        %{
          id: :decide,
          kind: :decide,
          predicate: :continue,
          input: :state,
          on_true: :done,
          on_false: :failed
        },
        %{id: :done, kind: :complete, output: :state},
        %{id: :failed, kind: :fail, reason: :predicate_rejected}
      ]
    })
  end

  defp inference_program do
    Program.new!(%{
      id: :inference_work,
      version: 1,
      entry: :infer,
      input: :map,
      state: :map,
      initial: :input,
      budget: %{steps: 2, attempts: 2, duration_ms: 5_000, cost: 2},
      nodes: [
        %{
          id: :infer,
          kind: :infer,
          operation: :infer,
          prompt: :prompt,
          profile_ref: :deep,
          constraints: %{preferred_level: :deep, maximum_cost_tier: :medium},
          save_as: ["answer"],
          next: :done
        },
        %{id: :done, kind: :complete, output: :state}
      ]
    })
  end

  defp runtime_activity_mount(program, opts \\ []) do
    program
    |> runtime_activity_mount_attrs(opts)
    |> ActivityDefinition.new!()
  end

  defp runtime_activity_mount_attrs(program, opts) do
    route = Keyword.get(opts, :route, "run")

    fragments =
      if Keyword.get(opts, :prompt?, false) do
        [
          %{
            id: :prompt,
            content: "Summarize {{input.text}} for {{audience}}",
            token_cap: 64,
            budget_class: :small
          }
        ]
      else
        []
      end

    %{
      id: "execution-activity_mount-#{program.id}",
      declared_version: 1,
      publisher_ref: "host:data-execution-test",
      applicability: %{
        scopes: [:execution],
        positive: [route],
        negative: ["do not run"]
      },
      prompt_fragments: fragments,
      prompt_budget: if(fragments == [], do: 64, else: 128),
      works: [Program.to_data(program)],
      flows: [
        %{
          id: :execution,
          routes: [
            %{
              label: :run,
              match: %{kind: :exact, value: route},
              handler: %{kind: :work, work_ref: program.id, input: :input}
            }
          ]
        }
      ]
    }
  end

  defp component(canonical, type) do
    {:ok, component} = Canonical.fetch_component(canonical, type)
    component
  end

  defp rewrite_component(canonical, type, fun) do
    components =
      Enum.map(canonical.components, fn
        %{component_type: ^type} = component -> %{component | payload: fun.(component.payload)}
        component -> component
      end)

    %{canonical | components: components}
  end
end
