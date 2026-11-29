defmodule SpectreRuntimeActivityDefinitionTest.Operations do
  @moduledoc false
  def lookup(input), do: input
end

defmodule SpectreRuntimeActivityDefinitionTest.Agent do
  @moduledoc false

  use Spectre.Agent, id: :runtime_activity_mount_host

  operation(:lookup, {SpectreRuntimeActivityDefinitionTest.Operations, :lookup},
    input: :any,
    output: :any
  )
end

defmodule SpectreRuntimeActivityDefinitionTest.CompiledActivity do
  @moduledoc false

  use Spectre.Activity,
    id: :lookup,
    version: 1,
    applicability: %{
      scopes: [:support],
      positive: ["lookup"],
      negative: ["admin"]
    }

  requires_operation(:lookup)

  flow :support do
    on :LOOKUP, check: {:text, "lookup"} do
      call_operation(:lookup, input: :text)
    end
  end
end

defmodule SpectreRuntimeActivityDefinitionTest do
  use ExUnit.Case, async: true

  alias Spectre.Definition
  alias Spectre.Definition.Canonical
  alias Spectre.Definition.Component
  alias Spectre.Operation.Registry
  alias Spectre.Activity.Definition, as: ActivityDefinition
  alias SpectreRuntimeActivityDefinitionTest.Agent
  alias SpectreRuntimeActivityDefinitionTest.CompiledActivity

  test "compiled and runtime ActivityMounts converge on one origin-neutral semantic IR" do
    assert {:ok, compiled} = ActivityDefinition.from_compiled(CompiledActivity)
    assert {:ok, runtime} = ActivityDefinition.new(operation_activity_mount())

    assert ActivityDefinition.origin(compiled) == :compiled
    assert ActivityDefinition.origin(runtime) == :runtime
    assert ActivityDefinition.equivalent?(compiled, runtime)
    assert ActivityDefinition.semantic_ir(compiled) == ActivityDefinition.semantic_ir(runtime)
    refute ActivityDefinition.ref(compiled) == ActivityDefinition.ref(runtime)

    definition = Definition.fetch!(CompiledActivity)

    assert definition.requirements == [
             %{kind: :operation, name: :lookup, mode: :read, opts: []}
           ]

    assert Registry.registered?(Agent, :lookup)
    assert Registry.registered?(Agent, "lookup")
    assert {:ok, :lookup} = Registry.resolve_id(Agent, "lookup")
    refute Registry.registered?(Agent, :missing)

    unknown = "runtime-operation-#{System.unique_integer([:positive])}"
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
    assert {:error, {:operation_not_registered, ^unknown}} = Registry.resolve_id(Agent, unknown)
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end

    refute Registry.registered?(42, :lookup)
    assert {:error, {:operation_not_registered, :lookup}} = Registry.resolve_id(42, :lookup)
  end

  test "runtime construction aliases and public shapes are closed" do
    attrs = operation_activity_mount()

    assert {:ok, keyword_definition} = ActivityDefinition.new(Map.to_list(attrs))
    assert {:ok, runtime_definition} = ActivityDefinition.runtime(attrs)
    assert ActivityDefinition.equivalent?(keyword_definition, runtime_definition)

    assert {:error, {:invalid_runtime_activity_mount, :list}} = ActivityDefinition.new([:bad])

    for {value, shape} <- [
          {URI.parse("/"), :map},
          {"bad", :binary},
          {{:bad}, :tuple},
          {42, :other}
        ] do
      assert {:error, {:invalid_runtime_activity_mount, ^shape}} = ActivityDefinition.new(value)

      assert {:error, {:invalid_canonical_activity_mount, ^shape}} =
               ActivityDefinition.from_canonical(value)
    end

    assert_raise ArgumentError, ~r/invalid runtime Activity/, fn ->
      attrs |> Map.delete(:publisher_ref) |> ActivityDefinition.new!()
    end

    assert {:error, {:canonical_definition_is_not_activity_mount, :agent}} =
             Agent |> Definition.canonical!() |> ActivityDefinition.from_canonical()
  end

  test "runtime declarations reject malformed metadata, fragments, budgets, flows, and refs" do
    base = operation_activity_mount()

    assert {:error, {:missing_runtime_activity_mount_field, :id}} =
             base |> Map.delete(:id) |> ActivityDefinition.new()

    assert {:error, {:missing_runtime_activity_mount_field, :id}} =
             base |> Map.put(:id, nil) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_activity_mount_version, 0}} =
             base |> Map.put(:declared_version, 0) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_activity_mount_publisher_ref, nil}} =
             base |> Map.delete(:publisher_ref) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_activity_mount_description, 42}} =
             base |> Map.put(:description, 42) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_activity_mount_metadata, :list}} =
             base |> Map.put(:metadata, []) |> ActivityDefinition.new()

    assert {:error, {:nonportable_runtime_activity_mount_metadata, _reason}} =
             base |> Map.put(:metadata, %{pid: self()}) |> ActivityDefinition.new()

    assert {:error, {:unknown_runtime_activity_mount_fields, [:unknown]}} =
             base |> Map.put(:unknown, true) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_prompt_fragments, :binary}} =
             base |> Map.put(:prompt_fragments, "bad") |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_prompt_fragment, 0, _reason}} =
             base |> Map.put(:prompt_fragments, [42]) |> ActivityDefinition.new()

    assert {:error,
            {:invalid_runtime_prompt_fragment, 0,
             :runtime_prompt_fragment_requires_closed_content}} =
             base
             |> Map.put(:prompt_fragments, [%{id: :bad, content: nil, token_cap: 1}])
             |> ActivityDefinition.new()

    assert {:error,
            {:invalid_runtime_prompt_fragment, 0, {:invalid_runtime_activity_mount_enum, _, _}}} =
             base
             |> Map.put(:prompt_fragments, [
               %{id: :bad, content: "safe", token_cap: 4, visibility: "root"}
             ])
             |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_activity_mount_prompt_budget, :bad}} =
             base |> Map.put(:prompt_budget, :bad) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_flows, :binary}} =
             base |> Map.put(:flows, "bad") |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_flow, :other}}} =
             base |> Map.put(:flows, [42]) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_flow_routes, :other}}} =
             base |> Map.put(:flows, [%{id: :bad}]) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_operation_refs, :other}} =
             base |> Map.put(:operation_refs, :bad) |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_operation_ref, nil}} =
             base |> Map.put(:operation_refs, [nil]) |> ActivityDefinition.new()
  end

  test "runtime fragments, handlers, and operation inputs cover every declarative form" do
    reply_attrs = reply_activity_mount()
    reply_definition = ActivityDefinition.new!(reply_attrs)
    [fragment] = ActivityDefinition.prompt_fragments(reply_definition)

    assert {:ok, from_fragment_struct} =
             reply_attrs
             |> Map.put(:prompt_fragments, [fragment])
             |> ActivityDefinition.new()

    assert ActivityDefinition.equivalent?(reply_definition, from_fragment_struct)

    assert {:ok, budget_map} =
             reply_attrs
             |> Map.put(:prompt_budget, %{token_cap: 64, reserved_tokens: 20})
             |> ActivityDefinition.new()

    assert ActivityDefinition.prompt_budget(budget_map).reserved_tokens == 20

    duplicate_fragments =
      Map.put(reply_attrs, :prompt_fragments, [
        hd(reply_attrs.prompt_fragments),
        hd(reply_attrs.prompt_fragments)
      ])

    assert {:error, {:duplicate_runtime_prompt_fragment, :hello_prompt}} =
             ActivityDefinition.new(duplicate_fragments)

    [flow] = operation_activity_mount().flows
    [route] = flow.routes

    assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_route, 0, _reason}}} =
             operation_activity_mount()
             |> Map.put(:flows, [%{flow | routes: [42]}])
             |> ActivityDefinition.new()

    assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_route, 0, _reason}}} =
             operation_activity_mount()
             |> Map.put(:flows, [%{flow | routes: [%{route | match: nil}]}])
             |> ActivityDefinition.new()

    for handler <- [%{kind: :unknown}, 42] do
      assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_route, 0, _reason}}} =
               operation_activity_mount()
               |> Map.put(:flows, [%{flow | routes: [%{route | handler: handler}]}])
               |> ActivityDefinition.new()
    end

    assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_route, 0, _reason}}} =
             operation_activity_mount()
             |> Map.put(:flows, [
               %{flow | routes: [%{route | handler: {:operation, :undeclared}}]}
             ])
             |> ActivityDefinition.new()

    assert {:ok, tuple_opts} =
             operation_activity_mount()
             |> Map.put(:flows, [
               %{
                 flow
                 | routes: [
                     %{route | handler: {:operation, :lookup, [input: :input]}, input: nil}
                   ]
               }
             ])
             |> ActivityDefinition.new()

    assert [%{handler: %{input: :input}}] = ActivityDefinition.routes(tuple_opts)

    for input <- [
          {:fixed, %{mode: :safe}},
          %{"kind" => "fixed", "value" => ["safe"]},
          %{kind: :fixed, value: 42}
        ] do
      assert {:ok, fixed} =
               operation_activity_mount()
               |> Map.put(:flows, [%{flow | routes: [%{route | input: input}]}])
               |> ActivityDefinition.new()

      assert [%{handler: %{input: {:fixed, _value}}}] = ActivityDefinition.routes(fixed)
    end

    for input <- [{:fixed, self()}, :invalid] do
      assert {:error, {:invalid_runtime_flow, 0, {:invalid_runtime_route, 0, _reason}}} =
               operation_activity_mount()
               |> Map.put(:flows, [%{flow | routes: [%{route | input: input}]}])
               |> ActivityDefinition.new()
    end

    [reply_flow] = reply_attrs.flows
    [reply_route] = reply_flow.routes

    assert {:ok, map_reply} =
             reply_attrs
             |> Map.put(:flows, [
               %{
                 reply_flow
                 | routes: [
                     %{reply_route | handler: %{"kind" => "reply", "prompt" => :hello_prompt}}
                   ]
               }
             ])
             |> ActivityDefinition.new()

    assert {:ok, _report} = ActivityDefinition.anti_hijack(map_reply)
    assert %{handler: %{kind: :reply}} = ActivityDefinition.semantic_ir(map_reply).routes |> hd()
  end

  test "operation handlers use the explicit Activity Runtime instead of the legacy Agent runner" do
    assert_raise ArgumentError,
                 ~r/runtime_activity_mount_operation_handler_is_activity_mount_only/,
                 fn ->
                   Code.compile_string("""
                   defmodule SpectreRuntimeActivityDefinitionTest.DirectOperationAgent do
                     use Spectre.Agent
                     operation :lookup, {SpectreRuntimeActivityDefinitionTest.Operations, :lookup}

                     flow :root do
                       on :LOOKUP, check: {:text, "lookup"} do
                         call_operation :lookup
                       end
                     end
                   end
                   """)
                 end

    assert_raise ArgumentError,
                 ~r/runtime_operation_activity_mount_requires_activity_mount_runtime/,
                 fn ->
                   Code.compile_string("""
                   defmodule SpectreRuntimeActivityDefinitionTest.LegacyMountedOperationAgent do
                     use Spectre.Agent
                     activity SpectreRuntimeActivityDefinitionTest.CompiledActivity, as: :lookup
                   end
                   """)
                 end
  end

  test "runtime construction accepts JSON-shaped data without creating executable references" do
    data = %{
      "id" => "lookup",
      "declared_version" => 1,
      "publisher_ref" => "host:fixture",
      "applicability" => %{
        "scopes" => ["support"],
        "positive" => ["lookup"],
        "negative" => ["admin"]
      },
      "operation_refs" => ["lookup"],
      "flows" => [
        %{
          "id" => "support",
          "routes" => [
            %{
              "label" => "LOOKUP",
              "match" => %{"kind" => "exact", "value" => "lookup"},
              "handler" => %{
                "kind" => "operation",
                "operation_ref" => "lookup",
                "input" => "text"
              }
            }
          ]
        }
      ]
    }

    assert {:ok, definition} = ActivityDefinition.new(data)
    assert definition.canonical.id == "lookup"
    assert ActivityDefinition.operation_refs(definition) == ["lookup"]
    refute inspect(Canonical.to_data(definition.canonical)) =~ "compiled_only"
    refute inspect(Canonical.to_data(definition.canonical)) =~ "code_ref"
  end

  test "runtime canonical Definitions reject smuggled compiled code references" do
    definition = ActivityDefinition.new!(operation_activity_mount())
    canonical = ActivityDefinition.canonical(definition)

    runtime_component =
      Enum.find(canonical.components, &(&1.component_type == :compiled_runtime))

    tampered_component =
      Component.new!(
        component_type: :compiled_runtime,
        schema_ref: runtime_component.schema_ref,
        criticality: runtime_component.criticality,
        payload:
          Map.put(runtime_component.payload, :executor, %{
            "$spectre_type" => "code_ref",
            "module" => "Elixir.Untrusted"
          })
      )

    tampered =
      Canonical.new!(
        kind: :activity_mount,
        id: canonical.id,
        declared_version: canonical.declared_version,
        origin: :runtime,
        components:
          Enum.map(canonical.components, fn component ->
            if component.component_type == :compiled_runtime,
              do: tampered_component,
              else: component
          end)
      )

    assert {:error, {:runtime_activity_mount_contains_code_ref, _path}} =
             ActivityDefinition.from_canonical(tampered)
  end

  test "structured applicability and route conflicts fail closed" do
    assert {:error, {:conflicting_activity_mount_applicability_value, "lookup"}} =
             operation_activity_mount()
             |> put_in([:applicability, :negative], ["lookup"])
             |> ActivityDefinition.new()

    conflicting =
      update_in(operation_activity_mount().flows, fn [flow] ->
        duplicate = flow.routes |> hd() |> Map.put(:label, :DUPLICATE)
        [%{flow | routes: flow.routes ++ [duplicate]}]
      end)

    assert {:error, {:conflicting_activity_mount_route, :LOOKUP, :DUPLICATE}} =
             ActivityDefinition.new(conflicting)

    hijacking =
      operation_activity_mount()
      |> put_in([:applicability, :positive], ["not-routed"])
      |> ActivityDefinition.new!()

    assert {:error,
            {:activity_mount_anti_hijack_failed,
             %{positive_unmatched: ["not-routed"], negative_matched: []}}} =
             ActivityDefinition.anti_hijack(hijacking)
  end

  test "anti-hijack rejects negative examples that ambiguously match multiple routes" do
    base = operation_activity_mount()

    admin_flows =
      Enum.map([:admin_one, :admin_two], fn flow_id ->
        %{
          id: flow_id,
          routes: [
            %{
              label: flow_id,
              match: {:exact, "admin"},
              handler: {:operation, :lookup},
              input: :text
            }
          ]
        }
      end)

    definition =
      base
      |> Map.put(:flows, base.flows ++ admin_flows)
      |> ActivityDefinition.new!()

    assert {:error, {:ambiguous_activity_mount_route, [:admin_one, :admin_two]}} =
             ActivityDefinition.route(definition, "admin")

    assert {:error,
            {:activity_mount_anti_hijack_failed,
             %{positive_unmatched: [], negative_matched: ["admin"]}}} =
             ActivityDefinition.anti_hijack(definition)
  end

  test "canonical load rejects malformed portable route and requirement entries" do
    canonical =
      operation_activity_mount() |> ActivityDefinition.new!() |> ActivityDefinition.canonical()

    malformed_routes =
      canonical
      |> rewrite_component(:routing, &Map.put(&1, :rules, [42]))
      |> round_trip_canonical()

    assert {:error, {:invalid_canonical_activity_mount_route, 0, :other}} =
             ActivityDefinition.from_canonical(malformed_routes)

    malformed_requirements =
      canonical
      |> rewrite_component(:requirements, &Map.put(&1, :requested, [42]))
      |> round_trip_canonical()

    assert {:error, {:invalid_canonical_activity_mount_requirement, 0, :other}} =
             ActivityDefinition.from_canonical(malformed_requirements)
  end

  test "canonical load revalidates in-memory envelope headers" do
    canonical =
      operation_activity_mount() |> ActivityDefinition.new!() |> ActivityDefinition.canonical()

    forged = %{canonical | canonicalization_version: 99}

    assert {:error, {:unsupported_definition_canonicalization_version, 99}} =
             ActivityDefinition.from_canonical(forged)
  end

  test "canonical load validates component presence, payload shapes, budgets, and handlers" do
    canonical =
      operation_activity_mount() |> ActivityDefinition.new!() |> ActivityDefinition.canonical()

    without_policies =
      canonical
      |> Map.from_struct()
      |> Map.update!(:components, fn components ->
        Enum.reject(components, &(&1.component_type == :policies))
      end)
      |> Canonical.new!()

    assert {:error, {:missing_activity_mount_definition_component, :policies}} =
             ActivityDefinition.from_canonical(without_policies)

    invalid_payload =
      canonical
      |> rewrite_component(:applicability, fn _payload -> [] end)
      |> round_trip_canonical()

    assert {:error, {:invalid_activity_mount_component_payload, :applicability}} =
             ActivityDefinition.from_canonical(invalid_payload)

    invalid_fragments =
      canonical
      |> rewrite_component(:prompt_fragments, &Map.put(&1, :fragments, :bad))
      |> round_trip_canonical()

    assert {:error, {:invalid_canonical_activity_mount_prompt_fragments, :bad}} =
             ActivityDefinition.from_canonical(invalid_fragments)

    invalid_fragment =
      canonical
      |> rewrite_component(:prompt_fragments, &Map.put(&1, :fragments, [42]))
      |> round_trip_canonical()

    assert {:error,
            {:invalid_canonical_activity_mount_prompt_fragment, 0,
             {:invalid_prompt_fragment_data, :other}}} =
             ActivityDefinition.from_canonical(invalid_fragment)

    invalid_publisher =
      canonical
      |> rewrite_component(:identity, &put_in(&1, [:owner_ref], %{}))
      |> round_trip_canonical()

    assert {:error, {:invalid_runtime_activity_mount_publisher_ref, nil}} =
             ActivityDefinition.from_canonical(invalid_publisher)

    missing_budget =
      canonical
      |> rewrite_component(:prompt_fragments, &Map.delete(&1, :budget))
      |> round_trip_canonical()

    assert {:error, :runtime_activity_mount_missing_prompt_budget} =
             ActivityDefinition.from_canonical(missing_budget)

    invalid_requirements =
      canonical
      |> rewrite_component(:requirements, &Map.put(&1, :requested, :bad))
      |> round_trip_canonical()

    assert {:error, {:invalid_canonical_activity_mount_requirements, :bad}} =
             ActivityDefinition.from_canonical(invalid_requirements)

    invalid_routing =
      canonical
      |> rewrite_component(:routing, &Map.put(&1, :rules, :bad))
      |> round_trip_canonical()

    assert {:error, {:invalid_canonical_activity_mount_routing, :bad}} =
             ActivityDefinition.from_canonical(invalid_routing)

    invalid_handler =
      canonical
      |> rewrite_component(:routing, fn payload ->
        update_in(payload, [:rules, Access.at(0)], &Map.put(&1, :handler, 42))
      end)
      |> round_trip_canonical()

    assert {:error,
            {:invalid_activity_mount_handler, 0, {:invalid_canonical_activity_mount_handler, 42}}} =
             ActivityDefinition.from_canonical(invalid_handler)
  end

  test "canonical list checks route safely and compiled ActivityMounts derive a missing legacy budget" do
    canonical =
      operation_activity_mount() |> ActivityDefinition.new!() |> ActivityDefinition.canonical()

    list_check =
      canonical
      |> rewrite_component(:routing, fn payload ->
        update_in(payload, [:rules, Access.at(0)], &Map.put(&1, :checks, [["text", "lookup"]]))
      end)
      |> round_trip_canonical()

    assert {:ok, definition} = ActivityDefinition.from_canonical(list_check)
    assert {:ok, %{label: :LOOKUP}} = ActivityDefinition.route(definition, "lookup")

    unsupported_check =
      canonical
      |> rewrite_component(:routing, fn payload ->
        update_in(payload, [:rules, Access.at(0)], &Map.put(&1, :checks, [["other", "lookup"]]))
      end)
      |> round_trip_canonical()

    assert {:ok, definition} = ActivityDefinition.from_canonical(unsupported_check)

    assert {:error, :activity_mount_route_not_found} =
             ActivityDefinition.route(definition, "lookup")

    assert {:ok, compiled} = ActivityDefinition.from_compiled(CompiledActivity)

    legacy =
      compiled.canonical
      |> rewrite_component(:prompt_fragments, &Map.delete(&1, :budget))
      |> round_trip_canonical()

    assert {:ok, restored} = ActivityDefinition.from_canonical(legacy)
    assert ActivityDefinition.prompt_budget(restored).fragment_count == 0

    compiled_action =
      compiled.canonical
      |> rewrite_component(:routing, fn payload ->
        update_in(payload, [:rules, Access.at(0)], fn rule ->
          Map.put(rule, :handler, %{kind: :action, action: :compiled_only})
        end)
      end)
      |> round_trip_canonical()

    assert {:ok, restored_action} = ActivityDefinition.from_canonical(compiled_action)

    assert %{handler: %{kind: :action}} =
             ActivityDefinition.semantic_ir(restored_action).routes |> hd()
  end

  test "anti-hijack counts a single negative route match as a failure" do
    base = operation_activity_mount()
    [flow] = base.flows
    [route] = flow.routes

    definition =
      base
      |> put_in([:applicability, :positive], ["safe"])
      |> put_in([:applicability, :negative], ["lookup"])
      |> Map.put(:flows, [
        %{
          flow
          | routes: [
              route,
              %{route | label: :SAFE, match: {:exact, "safe"}}
            ]
        }
      ])
      |> ActivityDefinition.new!()

    assert {:error,
            {:activity_mount_anti_hijack_failed,
             %{positive_unmatched: [], negative_matched: ["lookup"]}}} =
             ActivityDefinition.anti_hijack(definition)
  end

  test "Activity routing rejects inputs that cannot be normalized" do
    definition = ActivityDefinition.new!(operation_activity_mount())

    assert {:error, {:invalid_activity_mount_input, :tuple}} =
             ActivityDefinition.route(definition, {:not, :stringable})
  end

  test "runtime prompts are closed, capped, and fail on executable or oversized content" do
    reply = ActivityDefinition.new!(reply_activity_mount())
    assert [fragment] = ActivityDefinition.prompt_fragments(reply)
    assert fragment.content == "Hello {{input.text}}"
    assert fragment.token_cap == 16
    assert ActivityDefinition.prompt_budget(reply).reserved_tokens == 16

    assert {:error, {:invalid_runtime_prompt_fragment, 0, :executable_prompt_template}} =
             reply_activity_mount()
             |> put_in(
               [:prompt_fragments, Access.at(0), :content],
               "<%= System.cmd(\"id\", []) %>"
             )
             |> ActivityDefinition.new()

    assert {:error, {:activity_mount_prompt_budget_exceeded, 32, 16}} =
             reply_activity_mount()
             |> Map.put(:prompt_budget, 16)
             |> put_in([:prompt_fragments, Access.at(0), :token_cap], 32)
             |> ActivityDefinition.new()
  end

  test "runtime prompt governance is host-owned at construction and canonical load" do
    authored =
      reply_activity_mount()
      |> put_in(
        [:prompt_fragments, Access.at(0)],
        Map.merge(hd(reply_activity_mount().prompt_fragments), %{
          scope: :constitution,
          target: :instructions,
          position: :replace,
          source: %{kind: :spoofed},
          trust: :data,
          placeholders: %{},
          provenance: %{publisher_ref: "attacker"},
          requested_priority: :high,
          granted_priority: :high
        })
      )
      |> ActivityDefinition.new!()

    assert [fragment] = ActivityDefinition.prompt_fragments(authored)
    assert fragment.scope == :activity_mount
    assert fragment.target == :task
    assert fragment.position == :end
    assert fragment.source == %{kind: :runtime_authored, publisher_ref: "host:test"}
    assert fragment.trust == :instruction
    assert fragment.provenance == %{publisher_ref: "host:test"}
    assert fragment.requested_priority == :high
    assert fragment.granted_priority == :normal

    tampered =
      authored.canonical
      |> rewrite_component(:prompt_fragments, fn payload ->
        [data] = payload.fragments

        %{payload | fragments: [%{data | target: :instructions, granted_priority: :high}]}
      end)
      |> round_trip_canonical()

    assert {:error,
            {:runtime_activity_mount_prompt_governance_violation, 0,
             %{granted_priority: :high, target: :instructions}}} =
             ActivityDefinition.from_canonical(tampered)
  end

  test "canonical runtime prompt budgets are recomputed from fragment evidence" do
    canonical =
      reply_activity_mount() |> ActivityDefinition.new!() |> ActivityDefinition.canonical()

    understated =
      rewrite_component(canonical, :prompt_fragments, fn payload ->
        put_in(payload, [:budget, :reserved_tokens], 1)
      end)
      |> round_trip_canonical()

    assert {:error, {:canonical_activity_mount_prompt_budget_mismatch, _declared, _derived}} =
             ActivityDefinition.from_canonical(understated)

    oversized =
      rewrite_component(canonical, :prompt_fragments, fn payload ->
        [fragment] = payload.fragments

        fragment =
          fragment
          |> Map.put(:content, String.duplicate("x", 40_000))
          |> Map.put(:placeholders, %{})
          |> Map.put(:token_cap, 1)

        %{
          payload
          | fragments: [fragment],
            budget: %{
              schema_version: 1,
              token_cap: 64,
              reserved_tokens: 1,
              estimated_tokens: 1,
              fragment_count: 1
            }
        }
      end)
      |> round_trip_canonical()

    assert {:error, {:activity_mount_prompt_fragment_over_budget, 0, 10_000, 1}} =
             ActivityDefinition.from_canonical(oversized)
  end

  defp operation_activity_mount(overrides \\ %{}) do
    Map.merge(
      %{
        id: :lookup,
        declared_version: 1,
        publisher_ref: "host:test",
        applicability: %{
          scopes: [:support],
          positive: ["lookup"],
          negative: ["admin"]
        },
        operation_refs: [:lookup],
        flows: [
          %{
            id: :support,
            routes: [
              %{
                label: :LOOKUP,
                match: {:exact, "lookup"},
                handler: {:operation, :lookup},
                input: :text
              }
            ]
          }
        ]
      },
      overrides
    )
  end

  defp reply_activity_mount do
    %{
      id: :hello,
      declared_version: 1,
      publisher_ref: "host:test",
      applicability: %{scopes: [:chat], positive: ["hello"], negative: ["bye"]},
      prompt_budget: 64,
      prompt_fragments: [
        %{id: :hello_prompt, content: "Hello {{input.text}}", token_cap: 16}
      ],
      flows: [
        %{
          id: :chat,
          routes: [
            %{label: :HELLO, match: {:exact, "hello"}, handler: {:reply, :hello_prompt}}
          ]
        }
      ]
    }
  end

  defp rewrite_component(%Canonical{} = canonical, type, update) do
    components =
      Enum.map(canonical.components, fn component ->
        if component.component_type == type do
          Component.new!(
            component_type: component.component_type,
            schema_ref: component.schema_ref,
            criticality: component.criticality,
            payload: update.(component.payload)
          )
        else
          component
        end
      end)

    canonical
    |> Map.from_struct()
    |> Map.put(:components, components)
    |> Canonical.new!()
  end

  defp round_trip_canonical(%Canonical{} = canonical) do
    {:ok, decoded} = canonical |> Canonical.encode!() |> Canonical.decode()
    decoded
  end
end
