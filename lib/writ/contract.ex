defmodule Writ.Contract do
  @moduledoc false

  alias Writ.{Diagnostic, Schema}

  @reserved [:uncovered, :not_applicable]
  @reserved_decisions [:decide, :decide_checked, :explain]

  def new!(fields, opts) do
    unless Keyword.keyword?(opts) and
             length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) do
      raise ArgumentError, "policy options must be a keyword list with unique keys"
    end

    Keyword.validate!(opts, [:approved, :decisions, scope: :region])
    approved = opts |> Keyword.fetch!(:approved) |> Schema.validate_fields!()
    verify_domain!(fields, approved)
    scope = Keyword.get(opts, :scope, :region)

    case Keyword.fetch(fields, scope) do
      {:ok, regions} ->
        labels = Enum.map(regions, &(Schema.value_label(&1) |> String.downcase()))

        if "common" in labels or Enum.uniq(labels) != labels do
          raise ArgumentError,
                "scope values need distinct names ignoring case; common is reserved"
        end

      :error ->
        raise ArgumentError, "unknown policy scope field #{inspect(scope)}"
    end

    decisions = Keyword.fetch!(opts, :decisions)

    unless Keyword.keyword?(decisions) and decisions != [] and
             length(Keyword.keys(decisions)) == length(Enum.uniq(Keyword.keys(decisions))) do
      raise ArgumentError, "decisions must be a nonempty keyword list with unique keys"
    end

    for {name, decision} <- decisions do
      unless Schema.token?(name) and valid_decision?(decision) do
        raise ArgumentError, "invalid output declaration for #{inspect(name)}"
      end
    end

    names = Keyword.keys(decisions)

    for name <- names, name in @reserved_decisions or :"fetch_#{name}" in names do
      raise ArgumentError,
            "decision #{inspect(name)} would clash with a function of the compiled policy; rename it"
    end

    %{fields: fields, scope: scope, decisions: decisions}
  end

  def value("uncovered", _type), do: {:status, :uncovered}
  def value("not_applicable", _type), do: {:status, :not_applicable}

  def value(text, :non_neg_integer) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 -> {:value, n}
      _ -> :error
    end
  end

  def value("true", :boolean), do: {:value, true}
  def value("false", :boolean), do: {:value, false}
  def value(_text, :boolean), do: :error

  def value(text, {:enum, members}) do
    case Enum.find(members, &(Atom.to_string(&1) == text)) do
      nil -> :error
      atom -> {:value, atom}
    end
  end

  def output_ast({:scalar, type}), do: type_ast(type)
  def output_ast({:collect, type}), do: quote(do: list(unquote(type_ast(type))))

  defp type_ast({:enum, members}), do: Schema.union(members)
  defp type_ast(name), do: {name, [], []}

  defp valid_decision?({mode, {:enum, members}}) when mode in [:scalar, :collect],
    do: Schema.enum?(members) and Enum.all?(members, &(&1 not in @reserved))

  defp valid_decision?({:scalar, type}) when type in [:boolean, :non_neg_integer], do: true
  defp valid_decision?(_), do: false

  defp verify_domain!(fields, approved) do
    live = Map.new(fields)
    reviewed = Map.new(approved)

    for field <- Enum.uniq(Keyword.keys(fields) ++ Keyword.keys(approved)) do
      actual = Map.get(live, field, [])
      expected = Map.get(reviewed, field, [])

      if actual -- expected != [] or expected -- actual != [] do
        Diagnostic.fail!(
          :domain_drift,
          "policy domain changed for #{field} " <>
            "(added #{inspect(actual -- expected)}, removed #{inspect(expected -- actual)})"
        )
      end
    end
  end
end
