defmodule Spectre.Agent.Navigation do
  @moduledoc false

  alias Spectre.Flow.Navigation

  def compile!(module, config, rules) do
    declarations = Module.get_attribute(module, :spectre_navigation) |> Enum.reverse()
    destinations = for {name, {:ok, opts}} <- declarations, do: {name, opts}

    if Keyword.has_key?(config, :flow_navigation),
      do: raise(ArgumentError, "declare navigation on individual flows")

    case destinations do
      [] ->
        config

      entries ->
        unless config[:server] && Module.get_attribute(module, :spectre_kind) == :agent,
          do: raise(ArgumentError, "navigation requires an Agent with a Server")

        validate_unique!(entries, declarations)
        Keyword.put(config, :flow_navigation, Enum.map(entries, &entry!(&1, rules)))
    end
  end

  # A second block with the same name could silently broaden source eligibility.
  defp validate_unique!(entries, declarations) do
    counts = Enum.frequencies_by(declarations, &elem(&1, 0))

    if Enum.any?(entries, fn {name, _} -> counts[name] > 1 end),
      do: raise(ArgumentError, "duplicate navigation flow")
  end

  defp entry!({name, opts}, rules) do
    validate_name!(name, opts)
    description = opts[:description]
    prompt = opts[:prompt]
    mode = Keyword.get(opts, :mode, :replace)

    validate_options!(description, prompt, mode)

    conditions =
      for rule <- rules, rule.flow_path == [name] do
        {rule.checks, Enum.filter(rule.constraints, &(&1.kind == :source))}
      end

    if conditions == [], do: raise(ArgumentError, "navigation requires a local top-level route")

    %{
      name: name,
      id: Atom.to_string(name),
      description: description,
      prompt: prompt,
      mode: mode,
      conditions: Enum.uniq(conditions)
    }
  end

  defp validate_name!(name, opts) do
    unless is_atom(name) and name not in [:chat, nil, true, false] and
             Navigation.normalize({:enter, name}) != :invalid,
           do: raise(ArgumentError, "invalid navigation flow #{inspect(name)} (chat is reserved)")

    unless Keyword.keyword?(opts) and Keyword.keys(opts) -- [:description, :prompt, :mode] == [],
      do: raise(ArgumentError, "invalid navigation options for #{inspect(name)}")
  end

  defp validate_options!(description, prompt, mode) do
    unless is_binary(description) and String.valid?(description) and
             String.trim(description) != "",
           do: raise(ArgumentError, "navigation requires a nonempty description")

    unless is_atom(prompt) and prompt not in [nil, true, false],
      do: raise(ArgumentError, "navigation requires a prompt atom")

    unless mode in [:replace, :push], do: raise(ArgumentError, "invalid navigation mode")
  end
end
