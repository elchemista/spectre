defmodule SpectreColdProbe do
  defmodule Effect do
    @behaviour Spectre.Server.GAM.EffectAdapter
    @impl true
    def execute_effect(:charge, _args, _) do
      send(SpectreColdProbe, :executed)
      {:error, :ambiguous, :timeout}
    end

    @impl true
    def observe_effect(:charge, %{cents: 500}, _) do
      send(SpectreColdProbe, :looked_up)
      {:ok, :succeeded, %{reference: "original"}}
    end
  end

  defmodule Package do
    use Spectre.Stack.Installable, id: :upgrade, version: "0.1.0", spectre: "~> 0.5.0"
    @impl true
    def effects(_) do
      %{
        charge: %{
          contract: 1,
          adapter: Effect,
          operation: :charge,
          side_effect: :reconcilable,
          material: :arguments,
          partition: [:subject],
          schema_hash: nil,
          config: %{}
        }
      }
    end
  end

  defmodule Stack do
    use Spectre.Stack
    install(Package)
  end

  defmodule App do
    use Spectre.Server

    def handle_result(:submission, result, ctx) do
      send(SpectreColdProbe, {:done, result})
      no_response(ctx)
    end

    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule Agent do
    use Spectre.Agent, stack: Stack, server: App
  end
end

alias Spectre.{GAM, Server}
{:ok, _} = Application.ensure_all_started(:spectre)
import ExUnit.Assertions
Process.register(self(), SpectreColdProbe)
[phase, dir] = System.argv()

opts = [
  agent: SpectreColdProbe.Agent,
  consumer: self(),
  identity: %{subject: "migration"},
  submission_hot_keys: 1,
  gam: [storage: {:disk, Path.join(dir, "root")}, operations: %{charge: [confirm: false]}]
]

{:ok, server} = Server.start_link(opts)
path = Path.join(dir, "attempt")

if phase == "create" do
  {:ok, command} = GAM.submit(server, :charge, %{cents: 500}, key: "original")
  File.write!(Path.join(dir, "command"), command)
  assert_receive :executed, 5000
  assert_receive {:done, {:governed, %{outcome: %{status: :ambiguous, attempt_ref: ref}}}}, 5000
  File.write!(path, ref)
  # Rotate the first key out of the flat checkpoint before closing the VM.
  {:ok, _} = GAM.submit(server, :charge, %{cents: 501}, key: "next")
  assert_receive :executed, 5000
  assert_receive {:done, {:governed, _}}, 5000
else
  ref = File.read!(path)
  command = File.read!(Path.join(dir, "command"))

  assert {:ok, %{status: :uncertain, attempt_ref: ^ref, requires_review: true}} =
           GAM.status(server, command)

  assert {:ok, %{duties: [%{status: :open}, %{status: :open}], outcomes: outcomes}} =
           Server.gam_view(server)

  assert Enum.any?(outcomes, &(&1.attempt_ref == ref and &1.status == :ambiguous))
  assert {:ok, %{status: :succeeded, attempt_ref: ^ref} = first} = GAM.reconcile(server, ref)
  assert_receive :looked_up, 1000
  assert {:ok, ^first} = GAM.reconcile(server, ref)
  assert {:ok, ^command} = GAM.submit(server, :charge, %{cents: 500}, key: "original")
  refute_receive :executed, 150
  refute_receive :looked_up, 150
end

GenServer.stop(server)
