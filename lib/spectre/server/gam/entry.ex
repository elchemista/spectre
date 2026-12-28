defmodule Spectre.Server.GAM.Entry do
  @moduledoc false

  alias Spectre.Agent.EntryPolicy
  alias Spectre.Server.GAM.Managed.Material

  # Only the modes requested by the compiled host configuration participate
  # in the Domain's authority fingerprint. Plain agents keep their old Domain.
  def operations(agent, operations) do
    if Enum.any?(Map.keys(operations), &reserved?/1) do
      {:error, :reserved_entry_operation}
    else
      entries =
        Map.new(EntryPolicy.catalog(agent).modes, fn mode ->
          {operation(mode),
           [
             class: class(mode),
             confirm: mode == :confirm,
             risk: "Authorize entry only",
             reversible: true
           ]}
        end)

      {:ok, Map.merge(operations, entries)}
    end
  end

  def reserved?({:spectre, :entry, _}), do: true
  def reserved?(_), do: false

  def operation(mode), do: {:spectre, :entry, mode}
  def class(mode), do: "spectre.entry." <> Atom.to_string(mode)

  def render(%{"from" => source, "destination" => target, "action" => action}) do
    from = get_in(source, [:topic, :active]) || source.flow || :chat
    verb = if action == :route, do: "Open route", else: "Switch topic to"

    "#{verb} #{destination(target)}?\nCurrent context is #{name(from)}. " <>
      "This authorizes only this transition."
  end

  defp destination({{{:activity_mount, id}, path}, intent}),
    do: "Activity " <> name(id) <> " / " <> destination({path, intent})

  defp destination({path, intent}),
    do: Enum.map_join(List.wrap(path) ++ [intent], " / ", &name/1)

  defp destination(topic), do: name(topic)

  defp name(value) when is_atom(value), do: Material.render(Atom.to_string(value))
  defp name(value), do: Material.render(value)

  def resolve(mode) do
    {:ok,
     %{
       host_operation: operation(mode),
       adapter: __MODULE__,
       operation: mode,
       side_effect: :none,
       material: :arguments,
       partition: [],
       schema_hash: nil,
       config: %{},
       installation: nil,
       contract_ref: "spectre:entry:v1:" <> Atom.to_string(mode)
     }}
  end

  # The admitted effect issues a permit for this one continuation. Only the
  # Server owner can consume it and commit the corresponding state change.
  def execute_effect(mode, %{"policy" => mode, "destination" => destination}, _context),
    do: {:ok, %{permitted: destination}}

  def execute_effect(_, _, _), do: {:error, :definitive_no_effect, :invalid_entry_request}
end
