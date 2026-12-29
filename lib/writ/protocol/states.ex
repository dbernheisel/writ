defmodule Writ.Protocol.States do
  @moduledoc false

  # A process's States table: which state of the protocol a server's data
  # stands for. It is a decision table over fields of the data, so it can be
  # checked like one, by going through every combination.
  #
  # Each field has a finite domain: the values that the table names, and when a
  # cell says nil or set, also nil and every other value, as :other. A type
  # such as pid is one member of the domain, and with one, a field holds what
  # its cells name and nothing else unless a cell says set. A field with only
  # named values has just those; the generated tests report any other.

  alias Writ.Protocol.Pattern
  alias Writ.Types

  defstruct [:process, columns: [], domains: %{}, rows: [], line: nil]

  @impossible :impossible

  def new(process, columns, rows, line) do
    domains =
      for {column, index} <- Enum.with_index(columns), into: %{} do
        cells = Enum.map(rows, fn {_, cells, _} -> Enum.at(cells, index) end)
        named = for {:is, value} <- cells, value != nil, uniq: true, do: {:is, value}
        types = for {:type, _} = type <- cells, uniq: true, do: type

        open? = :set in cells or (types == [] and ({:is, nil} in cells or named == []))
        none = if open? or {:is, nil} in cells, do: [{:is, nil}], else: []
        {column, none ++ named ++ types ++ if(open?, do: [:other], else: [])}
      end

    rows = for {state, cells, line} <- rows, do: {state, Map.new(Enum.zip(columns, cells)), line}
    %__MODULE__{process: process, columns: columns, domains: domains, rows: rows, line: line}
  end

  @doc "A table for a process whose data doesn't matter, because it has one state."
  def single(process, state), do: new(process, [], [{state, [], nil}], nil)

  @doc "The combinations no row covers, and those that rows for different states share."
  def problems(table) do
    Enum.flat_map(combinations(table), fn combination ->
      case table |> matching(combination) |> Enum.uniq_by(&elem(&1, 0)) do
        [] ->
          [
            {table.line,
             "States of #{table.process} has no row for #{describe(table, combination)}"}
          ]

        [_] ->
          []

        [{one, _, _}, {two, _, line} | _] ->
          [{line, "#{describe(table, combination)} is both #{one} and #{two}"}]
      end
    end)
  end

  @doc "The combinations that stand for a state."
  def of(table, state) do
    Enum.filter(combinations(table), fn combination ->
      match?([{^state, _, _} | _], matching(table, combination))
    end)
  end

  @doc "The state a combination stands for, in a list, or none when it's impossible."
  def names(table, combination) do
    case matching(table, combination) do
      [{state, _, _} | _] when state != @impossible -> [state]
      _ -> []
    end
  end

  @doc "The state that a server's data stands for: `{:ok, state}`, or what it holds instead."
  def name(table, data) do
    combination = Map.new(table.columns, &{&1, class(fetch(data, &1), table.domains[&1])})

    case matching(table, combination) do
      [{state, _, _} | _] when state != @impossible ->
        {:ok, state}

      _ ->
        {:error, Enum.map_join(table.columns, ", ", &"#{title(&1)}: #{short(fetch(data, &1))}")}
    end
  end

  @doc """
  A combination as an expression, whose other fields could hold anything. `more` are fields that
  the state isn't known by, as `{path, expression}`.
  """
  def value(table, combination, more, copy) do
    fields =
      for {path, held} <- combination do
        value =
          case held do
            :other ->
              Types.other(
                [nil | for({:is, value} <- table.domains[path], do: value)]
                |> Enum.uniq()
              )

            pattern ->
              Pattern.value(pattern, copy)
          end

        {path, value}
      end

    more = Enum.reject(more, fn {path, _} -> List.keymember?(fields, path, 0) end)
    nest(more ++ fields, &{:%{}, [], [{:|, [], [Types.unknown(), &1]}]}, Types.unknown())
  end

  @doc "What a server's data looks like in a state: a list of `{pattern, guard}`."
  def matches(table, state, copy) do
    for {^state, cells, _} <- table.rows do
      {fields, guards} =
        cells
        |> Enum.reject(&(elem(&1, 1) == :any))
        |> Enum.map_reduce([], fn {path, cell}, guards ->
          {pattern, guard} = cell(cell, copy)
          {{path, pattern}, List.wrap(guard) ++ guards}
        end)

      {nest(fields, &{:%{}, [], &1}, Types.any()), Pattern.all(guards)}
    end
  end

  defp cell(:set, _copy) do
    var = Types.var()
    {var, Types.remote(:erlang, :"=/=", [var, nil])}
  end

  defp cell(cell, copy), do: cell |> Pattern.matches(copy) |> hd()

  # Fields by path as nested maps. A field that is nil has no fields of its own.
  defp nest(fields, map, otherwise) do
    {own, below} = Enum.split_with(fields, &match?({[], _}, &1))

    case {own, below} do
      {[{[], value}], below} when below == [] or value == nil ->
        value

      {_, []} ->
        otherwise

      _ ->
        below
        |> Enum.group_by(fn {[key | _], _} -> key end, fn {[_ | path], value} -> {path, value} end)
        |> Enum.map(fn {key, fields} -> {key, nest(fields, map, otherwise)} end)
        |> map.()
    end
  end

  def describe(table, combination),
    do: Enum.map_join(table.columns, ", ", &"#{title(&1)}: #{describe(combination[&1])}")

  defp describe({:is, value}), do: inspect(value)
  defp describe({:type, type}), do: "#{type}"
  defp describe(:other), do: "set"

  defp title([]), do: "self"
  defp title(path), do: Enum.join(path, ".")

  defp combinations(table) do
    Enum.reduce(table.columns, [%{}], fn column, combinations ->
      for combination <- combinations,
          value <- table.domains[column],
          do: Map.put(combination, column, value)
    end)
  end

  defp matching(table, combination) do
    Enum.filter(table.rows, fn {_, cells, _} ->
      Enum.all?(cells, fn {column, cell} -> holds?(cell, combination[column]) end)
    end)
  end

  defp holds?(:any, _value), do: true
  defp holds?(:set, value), do: value not in [{:is, nil}, nil]
  defp holds?(cell, value), do: cell == value

  defp fetch(data, path) do
    Enum.reduce_while(path, {:ok, data}, fn key, {:ok, data} ->
      case data do
        %{^key => value} -> {:cont, {:ok, value}}
        _ -> {:halt, :error}
      end
    end)
  end

  # nil for a value outside the domain, which no cell but _ holds.
  defp class(:error, _domain), do: nil

  defp class({:ok, value}, domain) do
    type = Enum.find(domain, &(match?({:type, _}, &1) and Types.type?(elem(&1, 1), value)))

    cond do
      {:is, value} in domain -> {:is, value}
      type != nil -> type
      :other in domain -> :other
      true -> nil
    end
  end

  defp short(:error), do: "missing"
  defp short({:ok, value}), do: inspect(value, limit: 3, printable_limit: 40)
end
