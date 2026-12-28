# Spectre public API — 0.5.4

This manifest lists the public AgentServer, Stack, routing, provider and managed GAM contracts. ExGAM documents the kernel and its record types. See [AgentServer](AGENT_SERVER.md), [Stack tools](STACK_TOOLS.md), [GAM](GAM.md) and the [migration guide](MIGRATING_TO_0_4.md).

Default arguments are expanded into every callable arity. For the listed
modules, documented types, opaque types, and documented struct fields are also
public. Modules with no callable row expose only their documented module,
type, and struct contract.

`test/public_api_manifest_test.exs` parses this manifest and verifies every
listed module, function, macro, and callback against the compiled BEAM surface;
it also requires this version header to match both `Spectre.version/0` and the
Mix project version.

## Manifest

- `Mix.Tasks.Spectre.Classifier.Dataset`
- `Mix.Tasks.Spectre.Classifier.DownloadModel`
- `Mix.Tasks.Spectre.Classifier.Train`
- `Mix.Tasks.Spectre.Doctor`
- `Mix.Tasks.Spectre.Eval`
- `Mix.Tasks.Spectre.Gen.Agent`
- `Mix.Tasks.Spectre.Gen.Installable`
- `Spectre`
  - functions: `dismiss/2`, `summon/1`, `summon/3`, `version/0`
- `Spectre.Action`
  - functions: `from_effect/1`, `matches_ref?/2`, `new/1`, `ref/1`, `split_ref/1`, `to_effect_attrs/1`, `valid_ref?/1`
- `Spectre.Action.Planner`
  - callbacks: `clean_reply/3`, `incremental_cleaner?/0`, `plan/3`, `plan_response/3`
- `Spectre.Action.Provider`
  - functions: `actions/1`, `actions/2`, `execute/3`, `validate_arguments/2`
  - callbacks: `actions/1`, `execute/3`, `schema_hash/2`
- `Spectre.Action.Provider.Local`
- `Spectre.Action.Provider.Mount`
- `Spectre.Action.Schema`
  - functions: `constrained?/1`, `validate/2`
- `Spectre.Action.Spec`
  - functions: `hash/3`, `new/1`, `planner_visible?/1`
- `Spectre.ActionConfig`
  - functions: `actions/1`, `planner/1`, `planner_opts/2`, `provider/2`, `providers/1`
- `Spectre.ActionPlanner`
  - functions: `clean_reply/1`, `clean_reply/2`, `plan/1`, `plan/2`, `plan_response/1`, `plan_response/2`
- `Spectre.ActionProtection`
  - functions: `protected_by/2`, `protected_by/3`
- `Spectre.Agent`
  - macros: `entry_policy/1`, `expose/1`
  - macros: `pre_route_handler/1`, `pre_route_handler/2`, `pre_route_handlers/1`
  - macros: `classifier/3`, `intent_dataset/1`, `intent_dataset/2`
  - macros: `__using__/1`, `action_planner/1`, `action_planner/2`, `action_provider/2`, `action_provider/3`, `actions/1`, `actions/2`, `actions/3`, `after_action/2`, `approval_pending_reply/1`, `approval_pending_reply/2`, `arbitrator/1`, `arbitrator/2`, `before_action/2`, `classifier/1`, `classifier/2`, `embedding/1`, `embedding/2`, `fail/1`, `fail/2`, `flow/2`, `flow/3`, `history/1`, `history/2`, `idle/1`, `inject/1`, `inject/2`, `input_pipeline/1`, `interrupt/2`, `interrupt/3`, `journal/1`, `journal/2`, `memory/1`, `model/1`, `model/2`, `operation/2`, `operation/3`, `policy/2`, `protect/1`, `protect/2`, `requires_action/1`, `requires_action/2`, `requires_operation/1`, `requires_operation/2`, `requires_tool/1`, `requires_tool/2`, `router/1`, `shutdown/1`, `activity/1`, `activity/2`, `state/1`, `turn_handler/1`, `turn_handler/2`, `turn_handlers/1`
- `Spectre.AgentRef`
  - functions: `from_data/1`, `from_id/1`, `from_id/2`, `key/1`, `new/1`, `new/2`, `schema_version/0`, `to_data/1`
- `Spectre.Awaitable`
  - functions: `accept/2`, `cancel/1`, `expire/1`, `increment/1`, `open_policy/2`, `open_policy/3`, `reject/2`
- `Spectre.Authority.Envelope`
  - functions: `allows?/3`, `compose/2`, `compose!/2`, `digest/1`, `empty/0`, `from_data/1`, `new/1`, `new!/1`, `schema_version/0`, `to_data/1`
- `Spectre.Canonical.Value`
  - functions: `decode/1`, `decode/2`, `digest/1`, `digest/2`, `digest!/1`, `digest!/2`, `digest_algorithm/0`, `encode/1`, `encode/2`, `encode!/1`, `encode!/2`, `validate/1`, `validate/2`, `version/0`
- `Spectre.Classifier`
  - functions: `child_spec/1`, `classify/1`, `classify/2`, `classify_once/2`, `start_link/0`, `start_link/1`
- `Spectre.Classifier.Embedding`
  - callbacks: `download/2`, `embed/2`, `load/2`
- `Spectre.Classifier.Embeddings.ExFastembed`
- `Spectre.Classifier.Encoder`
  - functions: `default_model/0`, `download/0`, `download/1`, `download/2`, `embed/1`, `embed/2`, `load/0`, `load/1`, `load/2`
- `Spectre.Classifier.Math`
  - functions: `centroid/1`, `cosine/2`, `normalize/1`, `raw_cosine_score/1`
- `Spectre.Classifier.Trainer`
  - functions: `train/2`, `train/3`
- `Spectre.Context`
  - functions: `halt/1`, `put_error/2`, `put_trace/2`
- `Spectre.Definition`
  - functions: `after_actions/1`, `canonical/1`, `canonical/2`, `canonical!/1`, `canonical!/2`, `fetch/1`, `fetch!/1`, `for_scope/2`, `for_scope!/2`, `injections/2`, `manifest/1`, `manifest/2`, `manifest!/1`, `manifest!/2`, `mount/2`, `new/1`, `policy/2`, `policy_name/1`, `policy_ref/2`, `policy_scope/1`, `prompt_root/2`, `protections/1`, `rules/1`
- `Spectre.Definition.Canonical`
  - functions: `canonicalization_version/0`, `contract_version/0`, `decode/1`, `digest/1`, `encode/1`, `encode!/1`, `fetch_component/2`, `from_data/1`, `lower/1`, `lower/2`, `lower!/1`, `lower!/2`, `new/1`, `new!/1`, `ref/1`, `to_data/1`
- `Spectre.Definition.Component`
  - functions: `from_data/1`, `new/1`, `new!/1`, `to_data/1`
- `Spectre.Definition.ContractRegistry`
  - functions: `default/0`, `fetch/2`, `new/1`, `new!/1`, `register/2`, `snapshot/2`, `validate/2`, `verify_snapshot/3`
- `Spectre.Definition.Manifest`
  - functions: `contract_version/0`, `decode/1`, `digest/1`, `encode/1`, `encode!/1`, `from_data/1`, `new/1`, `new/3`, `new/4`, `new!/3`, `new!/4`, `schema_version/0`, `to_data/1`, `verify/2`, `verify/3`
- `Spectre.Definition.Ref`
  - functions: `new/1`, `parse/1`, `parse/2`, `to_string/1`, `valid?/1`, `verify/2`
- `Spectre.Definition.Validator`
  - functions: `validate!/1`
- `Spectre.Determinism`
  - functions: `begin_capture/1`, `capture/2`, `monotonic_time/0`, `monotonic_time/1`, `random_bytes/1`, `samples/0`, `system_time/0`, `system_time/1`
- `Spectre.Determinism.Source`
  - callbacks: `monotonic_time/2`, `random_bytes/2`, `system_time/2`
- `Spectre.Doctor`
  - functions: `contract_version/0`, `run/1`
- `Spectre.Doctor.Report`
  - functions: `acceptable?/1`, `acceptable?/2`, `format/1`, `format/2`, `to_map/1`
- `Spectre.Effect`
  - functions: `al/1`, `approve/1`, `bind_run/2`, `cancel/1`, `cancel/2`, `complete/2`, `effect_key/1`, `executable?/1`, `fail/2`, `hooks/1`, `idempotency_key/1`, `outcome/1`, `owner/1`, `planned_by/1`, `prompt_result/1`, `restore/1`, `result_evidence/1`, `schema_hash/1`, `scope/1`, `selected_tool/1`, `source/1`, `stage/1`, `stage_action/3`, `terminal?/1`, `via/1`, `waiting_policy/2`
- `Spectre.Effect.Executor`
  - callbacks: `execute/3`
- `Spectre.Effect.Executor.Mount`
- `Spectre.EffectConfig`
  - functions: `executor/2`, `executors/1`
- `Spectre.Eval`
  - functions: `load/1`, `run/2`, `run/3`
- `Spectre.Eval.Case`
  - functions: `expected_routes/1`, `new/1`, `to_data/1`
- `Spectre.Eval.Report`
  - functions: `acceptable?/1`, `acceptable?/2`, `format/1`, `new/1`, `to_map/1`
- `Spectre.Eval.Result`
  - functions: `new/2`, `to_map/1`
- `Spectre.Execution.Closure`
  - functions: `compare_builds/2`, `digest/1`, `fingerprint/1`, `fingerprint_entry/2`, `fingerprint_entry/3`, `from_data/1`, `new/1`, `new!/1`, `schema_version/0`, `to_data/1`
- `Spectre.Execution.Expression`
  - functions: `evaluate/2`, `normalize/1`, `put/3`, `state_path/1`
- `Spectre.Execution.Program`
  - functions: `fetch_node/2`, `from_compiled/1`, `from_data/1`, `new/1`, `new!/1`, `operation_definition/1`, `operation_refs/1`, `prompt_refs/1`, `to_data/1`, `validate_bindings/2`, `validate_state/2`
- `Spectre.Extension`
  - functions: `action_planner/1`, `action_providers/1`, `effect_executors/1`, `expand_handler/3`, `fetch/2`, `merge_agent_config/2`, `register!/2`, `register!/3`
  - callbacks: `action_planner/1`, `action_providers/1`, `agent_config/1`, `api_version/0`, `compile/2`, `effect_executors/1`, `expand_handler/3`, `flow_constraints/2`, `id/0`, `inference_selector/1`, `setup/2`
- `Spectre.Extension.Mount`
- `Spectre.Flow.Constraint`
  - functions: `filter_and_order/2`, `match?/2`
- `Spectre.Flow.Navigation`
  - functions: `menu/1`
- `Spectre.Flow.Navigation.Decoder`
  - callbacks: `decode/1`
- `Spectre.Flow.Port`
  - functions: `on/2`
  - macros: `__using__/1`
  - callbacks: `routes/0`, `handle_flow/3`, `handle_result/3`
- `Spectre.Identity`
  - functions: `idempotency_key/1`, `uuid7/0`
- `Spectre.Inference`
- `Spectre.Inference.Constraints`
  - functions: `from_options/1`, `from_options/2`, `merge/2`
- `Spectre.Inference.Descriptor`
- `Spectre.Inference.FrozenSelection`
  - functions: `model_ref/1`
- `Spectre.Inference.Profile`
  - functions: `compatible?/3`
- `Spectre.Inference.Prepared`
- `Spectre.Inference.ProviderEvent`
  - functions: `completed/1`, `completed/2`, `delta/1`, `delta/2`, `new/1`, `new/2`
- `Spectre.Inference.Request`
  - functions: `for_classification/3`, `for_response/3`
- `Spectre.Inference.Response`
- `Spectre.Inference.Selection`
- `Spectre.Inference.Selector`
  - callbacks: `select/4`
- `Spectre.Inference.Selector.Default`
- `Spectre.Inference.StreamAdapter`
  - functions: `validate/2`, `validate/3`
  - callbacks: `cancel/2`, `capabilities/2`, `cleanup_state/1`, `close/2`, `conformance_fixture/4`, `handle_transport/2`, `open/2`, `reconcile/3`, `request_transport_item/1`, `resume/3`

- `Spectre.Inference.StreamAdapter.Conformance`
  - functions: `run/3`, `run/4`
- `Spectre.Inference.Usage`
  - functions: `add/2`, `merge/2`, `new/1`, `to_map/1`
- `Spectre.Input`
  - functions: `fetch_meta/2`, `merge_meta/2`, `new/1`, `put_meta/3`, `source_evidence/1`, `trust/1`, `validate/1`
- `Spectre.Input.Pipeline`
  - functions: `init_specs/1`, `init_specs/2`, `run/3`
- `Spectre.Input.Pipeline.Spec`
- `Spectre.Input.Plug`
  - callbacks: `call/3`, `init/1`
  - callbacks: `rehearsable?/0`

- `Spectre.Input.Plugs.NormalizeText`
- `Spectre.Input.Source`
  - functions: `new/1`, `trust_classes/0`, `validate/1`
- `Spectre.Operation.Budget`
  - functions: `consume/2`, `exhausted/1`, `exhausted/2`, `new/0`, `new/1`, `new/2`, `remaining/2`, `validate/1`, `validate!/1`
- `Spectre.Operation.Definition`
  - functions: `compatible?/3`, `load/1`, `new/1`, `operation/2`, `validate/1`, `validate!/1`
- `Spectre.Operation.Registry`
  - functions: `all/2`, `registered?/2`, `resolve/3`, `resolve_id/2`
- `Spectre.Operation.Retry`
  - functions: `delay/2`, `new/1`, `retry?/3`
- `Spectre.Operation.Spec`
  - functions: `new/1`, `validate/1`, `validate!/1`
- `Spectre.Operation.Validator`
  - functions: `domain/3`, `validate/3`
- `Spectre.Journal`
- `Spectre.Journal.Buffer`
  - functions: `child_spec/1`, `enqueue/1`, `enqueue/2`, `stats/0`, `stats/1`
- `Spectre.Journal.Record`
  - functions: `new/1`, `restore/1`, `to_json_map/1`
- `Spectre.Journal.Recorder`
  - functions: `record_extension/4`, `record_persistence/2`, `record_result/2`, `record_routing/1`
- `Spectre.Journal.Store`
  - functions: `normalize/1`
  - callbacks: `append/2`
- `Spectre.LLM`
  - functions: `complete/1`, `complete/2`, `complete_once/1`, `complete_once/2`, `provider_opts/1`, `provider_opts/2`, `runtime_opt_keys/0`
  - callbacks: `complete/2`, `complete_plan/2`
- `Spectre.Lifecycle`
  - functions: `apply/2`, `approve_effect/2`, `cancel_pending/1`, `cancel_pending/2`, `cancel_pending/3`, `complete_effect/3`, `expire_policy/2`, `fail_effect/3`, `policy_attempt/2`, `projection/1`, `replay_effect/2`, `resolve_policy/3`, `resolve_policy/4`, `stage/2`, `stage/3`
- `Spectre.Monitor`
  - functions: `dispatch/3`, `fallback_text/3`, `fallback_text/4`
- `Spectre.Pipeline`
  - functions: `init_specs/1`, `init_specs!/1`, `run/2`
  - macros: `__using__/1`, `pipeline/1`, `plug/1`, `plug/2`
- `Spectre.Pipeline.Spec`
- `Spectre.Policy.Resolution`
  - functions: `new/3`, `new/4`, `to_tuple/1`
- `Spectre.Prompt`
  - functions: `build/3`, `build/4`, `data/1`, `render/3`, `render/4`, `resolve/3`, `resolve/4`
- `Spectre.Prompt.Fragment`
  - functions: `base/1`, `canonical/1`, `canonical!/1`, `canonical_data/1`, `close_template/1`, `new/2`, `new/3`
- `Spectre.Prompt.Materializer`
  - functions: `materialize/4`, `render/3`
- `Spectre.Prompt.Operation`
  - functions: `new/2`, `new/3`, `normalize/2`, `put_scope/2`
- `Spectre.Prompt.Plan`
  - functions: `compose/3`, `legacy/1`, `metadata/1`, `sections/1`
- `Spectre.Prompt.Receipt`
  - functions: `from_data/1`, `to_data/1`
- `Spectre.Prompt.Value`
- `Spectre.Provider.Call`
  - functions: `run/2`, `run/3`
- `Spectre.Provider.Failure`
- `Spectre.Result`
  - functions: `action_outcome/1`, `completions/1`, `latest_completion/1`, `lifecycle/1`, `open_awaitable/1`, `pending_effect/1`, `visible_reply?/1`
- `Spectre.Reply.Sanitizer`
  - functions: `sanitize/1`, `sanitize/2`
  - callbacks: `finish_stream/1`, `init_stream/1`, `sanitize/2`, `sanitize_chunk/2`
- `Spectre.Route`
  - functions: `from_rule/3`, `new/1`
- `Spectre.Router`
  - functions: `candidate_rules/2`, `evaluate/2`, `evaluate/3`, `route/2`, `route_context/2`, `route_from_context/1`
- `Spectre.Router.Adapter`
  - functions: `examples/1`, `result/2`, `result/3`, `run/2`
  - macros: `__using__/1`
  - callbacks: `evaluate/1`
- `Spectre.Router.Adapter.Conformance`
  - functions: `contract_version/0`, `run/2`, `run/3`
- `Spectre.Router.Adapter.Request`
- `Spectre.Router.Adapter.RuleView`
- `Spectre.Router.Arbitration`
  - functions: `from_context/1`
- `Spectre.Router.Arbitrator`
  - callbacks: `decide/2`
- `Spectre.Router.Arbitrators.Default`
  - functions: `explain/2`
- `Spectre.Router.Candidate`
  - functions: `from_result/3`, `from_result/4`, `from_rule/3`, `from_rule/4`, `new/1`, `to_route/1`, `to_route/2`
- `Spectre.Router.Context`
  - functions: `add_candidate/2`, `add_candidates/2`, `halt/1`, `halted?/1`, `hard_candidate?/1`, `hard_candidate_locked?/1`, `put_arbitration/2`, `put_error/2`, `put_input/2`, `put_local_result/2`, `put_route/2`, `put_trace/2`
- `Spectre.Router.IndexProfile`
  - functions: `default/0`, `digest/1`, `from_data/1`, `new/1`, `new!/1`, `schema_version/0`, `to_data/1`
- `Spectre.Router.DefaultPipeline`
- `Spectre.Router.LLMClassifier`
  - functions: `available?/1`, `classify/2`, `classify/3`, `enabled?/1`
- `Spectre.Router.LocalClassifier`
  - functions: `classify/2`
- `Spectre.Router.Plug`
  - callbacks: `call/2`, `init/1`
- `Spectre.Router.Plugs.Arbitrate`
- `Spectre.Router.Plugs.BagDistance`
- `Spectre.Router.Plugs.EmbeddingSimilarity`
- `Spectre.Router.Plugs.JaroDistance`
- `Spectre.Router.Plugs.LLMFallback`
- `Spectre.Router.Plugs.LocalClassifier`
- `Spectre.Router.Plugs.Regex`
- `Spectre.Router.Plugs.SemanticCacheExact`
- `Spectre.Router.Plugs.SemanticCacheSearch`
- `Spectre.Router.Plugs.Terminalize`
- `Spectre.Router.Receipt`
  - functions: `from_context/2`, `from_error/2`
- `Spectre.Router.SemanticCache`
  - functions: `clear/1`, `clear/2`, `delete/2`, `delete/3`, `examples/1`, `examples/2`, `get_example/2`, `get_example/3`, `learn_eligibility/2`, `learnable?/2`, `load_snapshot/2`, `load_snapshot/3`, `lookup/2`, `put/3`, `relabel/3`, `relabel/4`, `snapshot/1`, `snapshot/2`, `update_example/3`, `update_example/4`, `verify/2`, `verify/3`
  - callbacks: `clear/2`, `delete/3`, `examples/2`, `get_example/3`, `load_snapshot/3`, `lookup/2`, `put/3`, `relabel/4`, `snapshot/2`, `update_example/4`, `verify/3`
- `Spectre.Router.SemanticCache.Learned`
  - functions: `clear/1`, `clear/2`, `delete/2`, `delete/3`, `examples/1`, `examples/2`, `get_example/2`, `get_example/3`, `load_snapshot/2`, `load_snapshot/3`, `lookup/2`, `online_revision/1`, `put/3`, `relabel/3`, `relabel/4`, `rows/1`, `snapshot/1`, `snapshot/2`, `update_example/3`, `update_example/4`, `verify/2`, `verify/3`
- `Spectre.Router.SemanticCache.Owner`
  - functions: `child_spec/1`
- `Spectre.Router.Support`
  - functions: `ambiguity_reason/2`, `ambiguous_labels/2`, `ambiguous_labels/3`, `fallback_route/3`, `format_reason/1`, `labels_for/1`, `log/3`, `log_route/4`, `route_from_result/4`, `route_from_rule/4`, `rules_for/2`, `rules_for/3`, `summarize_local/1`, `terminalize/2`, `with_labels/2`
- `Spectre.Rule`
  - functions: `checks_match?/2`, `match?/2`, `new/1`
- `Spectre.Activity.Applicability`
  - functions: `conflicts?/2`, `from_data/1`, `matches?/2`, `new/1`, `new!/1`, `schema_version/0`, `specificity/1`, `to_data/1`
- `Spectre.Activity.Definition`
  - functions: `anti_hijack/1`, `applicability/1`, `canonical/1`, `equivalent?/2`, `from_canonical/1`, `from_compiled/1`, `from_compiled/2`, `new/1`, `new!/1`, `operation_refs/1`, `origin/1`, `prompt_budget/1`, `prompt_fragments/1`, `ref/1`, `route/2`, `routes/1`, `runtime/1`, `semantic_ir/1`, `work/2`, `works/1`
- `Spectre.Activity.PromptBudget`
  - functions: `digest/1`, `from_data/1`, `new/1`, `new/2`, `new!/1`, `new!/2`, `schema_version/0`, `to_data/1`
- `Spectre.Activity.Mount`
  - functions: `new/3`, `scope/1`
- `Spectre.Stack`
  - functions: `config/2`, `definition/1`, `installation/2`, `resolve/3`, `start_link/1`, `start_link/2`
  - functions: `service/2`, `tool_metadata/2`
  - macros: `__using__/0`, `__using__/1`, `activity/2`, `activity/3`, `install/1`, `install/2`, `install/3`
- `Spectre.Stack.Binding`
  - functions: `config/2`, `installation/2`, `refs/1`
- `Spectre.Stack.Contract.V1`
  - functions: `assert_installable!/1`, `to_v2/1`, `to_v2/2`, `verify_installable/1`, `verify_manifest/2`, `version/0`
- `Spectre.Stack.Contract.V2`
  - functions: `from_compiled/2`, `from_compiled/3`, `from_v1/1`, `from_v1/2`, `from_v1!/1`, `from_v1!/2`, `new/2`, `new!/2`, `to_data/1`, `version/0`
- `Spectre.Stack.Conformance`
  - functions: `contract_version/0`, `run/1`, `run/2`
- `Spectre.Stack.DSL`
  - functions: `compile!/3`
- `Spectre.Stack.Definition`
  - functions: `fetch/1`, `fetch!/1`, `installation/2`, `manifest/1`, `resolve/3`, `validate/1`, `validate!/1`
- `Spectre.Stack.Installable`
  - functions: `contract_version/0`, `verify/1`, `verify/2`, `verify!/1`, `verify!/2`
  - macros: `__using__/1`
  - callbacks: `child_specs/2`, `compile/3`, `manifest/0`
  - callbacks: `effects/1`, `integration/1`, `tools/1`

- `Spectre.Integration`
  - functions: `new/0`, `service/3`, `service/4`, `tool/3`, `tool/4`, `flow/3`, `activity/3`, `activity/4`

- `Spectre.Stack.Installation`
  - functions: `from_extension_mount/1`, `from_provider_mount/1`
- `Spectre.Stack.Package`
  - functions: `compatible?/2`, `entry_id/1`, `new!/2`
- `Spectre.Stack.Ref`
  - functions: `key/1`, `valid?/1`
- `Spectre.Stack.Runtime`
  - functions: `child_spec/1`, `child_specs/1`, `child_specs/2`, `resolve/2`, `start_link/1`, `start_link/2`
- `Spectre.State`
  - functions: `approve_pending_effect/2`, `awaiting_policy?/1`, `awaiting_policy?/2`, `bump_revision/1`, `cancel_pending/1`, `clear_open_awaitables/1`, `clear_pending/1`, `complete_pending_effect/2`, `fail_pending_effect/2`, `new/1`, `open_policy_awaitable/1`, `open_policy_awaitable/2`, `pending_effect/1`, `pending_effect/2`, `put_pending_effect/3`, `record_turn/4`, `replace_awaitable/2`, `resolved_effect/2`, `trace/2`
- `Spectre.State.Codec`
  - functions: `decode/1`, `decode!/1`, `encode/1`, `encode_json/1`
- `Spectre.State.Store`
  - callbacks: `compare_and_swap/5`, `load/3`
- `Spectre.Subject`
  - functions: `key/1`, `new/1`, `new/2`
- `Spectre.Supervisor`
  - functions: `child_spec/1`, `dismiss/1`, `dismiss/2`, `start_link/0`, `start_link/1`, `summon/1`, `summon/2`, `summon/3`
- `Spectre.Telemetry`
  - functions: `emit/1`, `emit/2`, `emit/3`, `emit/4`
- `Spectre.Training.Dataset`
  - functions: `from_agent/1`, `from_agent/2`
- `Spectre.Transition`
- `Spectre.Turn.Handler`
  - callbacks: `handle_turn/2`
- `Spectre.Turn.Handler.Reply`
  - functions: `new/1`, `new/2`
- `Spectre.Turn.Handler.Request`

## AgentServer, Activities and GAM in 0.5.4

- `Spectre.Activity`
  - functions: `complete/2`, `fail/2`
  - macros: `__using__/1`
  - callbacks: `handle_start/2`, `handle_signal/2`
- `Spectre.Activity.Chat`
  - callbacks: `interpret/4`
- `Spectre.Server`
  - functions: `activity_server/2`, `delegate/3`, `delegate/4`
  - functions: `message_parent/2`, `restart_activity/2`, `restart_activity/3`, `reset/1`, `reset/2`, `recover_storage/2`, `deliver/5`
  - functions: `approval/2`, `approval_inbox/1`, `approval_inbox/2`, `approval_decide/3`, `approval_presented/2`, `receive_approval/2`, `presented/2`, `decide/4`, `gam_view/1`, `gam_inspect/2`
  - functions: `get_pending/2`, `put_private/2`, `put_private/3`, `get_private/2`, `get_private/3`, `delete_private/2`, `close_pending/2`, `close_pending/3`, `close_pending_after/3`, `close_pending_after/4`, `cancel_pending_close/2`, `cancel_pending_close/3`
  - functions: `await_input/2`, `await_input/3`
  - functions: `activities/1`, `activities/2`, `activity/2`, `activity/3`, `call_tool/3`, `call_tool/4`, `start_activity/3`, `start_activity/4`, `signal_activity/3`, `signal_activity/4`, `cancel_activity/2`, `cancel_activity/3`
  - functions: `assign/2`, `assign/3`, `await_reply/2`, `await_reply/3`, `call_actor/3`, `call_actor/4`, `cancel/1`, `child_spec/1`, `classify/2`, `classify/3`, `confirm_pending/2`, `deliver/4`, `explain_pending/2`, `generate/2`, `generate/3`, `input/2`, `input/3`, `navigate/2`, `navigate/3`, `no_response/1`, `propose/3`, `propose/4`, `reject_pending/2`, `resolve_await/3`, `respond/2`, `respond/3`, `resume_pending/2`, `route_current_input/1`, `route_current_input/2`, `start_link/1`, `status/1`
  - macros: `__using__/1`
  - callbacks: `handle_approval_inbox/2`, `code_change/3`, `format_status/1`, `handle_call/3`, `handle_cast/2`, `handle_continue/2`, `handle_flow/3`, `handle_info/2`, `handle_pending/3`, `handle_result/3`, `init/2`, `terminate/2`
  - callbacks: `assigns_schema/0`, `continuation_contracts/0`, `handle_action/2`, `handle_activity/3`

- `Spectre.Server.Context`

- `Spectre.Server.GAM.Managed.Approval`
  - callbacks: `send_message/2`
- `Spectre.Server.GAM`
  - functions: `record_lifecycle/3`, `lifecycle_configured?/1`
  - functions: `confirm/4`, `explain/4`, `propose/4`, `recover_command/3`, `reject/4`, `release_command/3`, `resolve_command_result/4`, `resolve_result/3`, `result_key/1`, `result_reference/1`, `resume/4`
- `Spectre.Server.OutcomeDispatcher`
  - functions: `compact/1`, `compact/2`, `forget/2`, `retry/2`
  - functions: `child_spec/1`, `refresh/2`, `start_link/1`, `status/1`, `track/3`
- `Spectre.Server.OutcomeDispatcher.Adapter`
  - callbacks: `deliver/4`, `recover/3`
- `Spectre.Server.GAM.Lifecycle`
  - functions: `evidence/3`, `record/3`, `validate/1`
- `Spectre.Server.Store`
  - callbacks: `gam_domain/1`, `ledger_append/6`, `ledger_load/3`, `ledger_load_from/4`, `ledger_head/3`, `ledger_read_batch/4`, `ledger_lookup_batch/4`, `ledger_export/3`
  - callbacks: `projection_open/3`, `projection_head/3`, `projection_commit/6`, `projection_fetch/5`, `projection_page/5`, `projection_select/6`
  - callbacks: `list/3`, `delete/3`, `gam_ledger/1`
  - callbacks: `compare_and_swap/4`, `fetch/2`, `put_new/3`
- `Spectre.Server.Store.Disk`
  - functions: `list/2`, `list/3`, `delete/3`
  - functions: `fetch/2`, `put_new/3`, `compare_and_swap/4`
  - functions: `child_spec/1`, `start_link/1`
- `Spectre.IntentDataset`
  - functions: `clear/1`, `clear/2`, `delete/2`, `delete/3`, `examples/1`, `examples/2`, `get_example/2`, `get_example/3`, `load_snapshot/2`, `load_snapshot/3`, `lookup/1`, `lookup/2`, `normalize_options/1`, `put/2`, `put/3`, `relabel/3`, `relabel/4`, `snapshot/1`, `snapshot/2`, `update_example/3`, `update_example/4`, `verify/2`, `verify/3`
- `Mix.Tasks.Spectre.Routes`

- `Mix.Tasks.Spectre.IntentDataset.Export`

- `Spectre.GAM.History`
  - functions: `postgres/1`, `namespace/1`, `migration_sql/1`, `head/2`, `read_batch/3`, `load/2`, `load/3`, `append/6`, `verify_snapshot/1`, `replay/1`, `genesis_digest/0`, `valid_digest?/1`, `verify/2`, `load_schemas/0`
- `Spectre.GAM.Projection`
  - functions: `collections/0`, `encode/1`, `decode/1`, `group/2`, `position/2`, `open/2`, `head/2`, `fetch/4`, `commit/5`, `page/4`, `page/5`, `load_event/0`
  - callbacks: `open/2`, `head/2`, `commit/5`, `fetch/4`, `page/4`, `select/5`
- `Spectre.GAM.Value`
  - functions: `encode/1`, `encode/2`, `encode!/1`, `encode!/2`, `decode/1`, `decode/2`, `digest!/1`, `digest!/2`, `validate/1`, `validate/2`
- `Spectre.GAM`
  - functions: `balance/2`, `engine_version/0`, `observe/2`, `reconcile/2`, `recover/2`, `resolve_duty/3`, `resolve_duty/4`, `revoke/1`, `status/2`, `submission_capacity/1`, `submit/3`, `submit/4`

- `Spectre.Server.PublicProjection`
  - callbacks: `init/1`, `push/2`, `finish/1`
  - functions: `open/1`, `push/2`, `finish/1`
- `Spectre.IntentDataset.Embedding`
  - functions: `prepare/3`, `prepare/4`
- `Mix.Tasks.Spectre.IntentDataset.Embed`

- `Spectre.Server.Registry`
  - functions: `key/2`, `lookup/2`, `lookup/3`, `via/2`, `via/3`, `ensure_started/3`, `ensure_started/4`

- `Spectre.Server.Store.Page`
  - functions: `key/1`, `options/2`, `upper_bound/1`, `read/4`

## Additional extension contracts

- `Spectre.Payload.Store`
  - callbacks: `fetch/3`, `put/3`

- `Spectre.Server.GAM.EffectAdapter`
  - callbacks: `effect_schema/2`, `execute_effect/3`, `observe_effect/3`

## Application payload storage

`Spectre.Payload.Store` defines `put/3` and `fetch/3` callbacks and exports
`normalize/1`, `put/3` and `fetch/3`. Configure the top-level Server option
`payload_store: {MyApp.Payloads, options}`. References are opaque portable data;
storage, encryption and reference guarantees belong to the adapter.
See [application-owned payload storage](PAYLOAD_STORAGE.md) for worker behavior,
recovery and the scope of protected records.
