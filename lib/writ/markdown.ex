defmodule Writ.Markdown do
  @moduledoc false

  alias Writ.{Contract, Diagnostic, Evidence, Schema}

  def parse!(source, markdown, contract) do
    lines = markdown |> String.split(~r/\R/) |> Enum.map(&String.trim/1) |> Enum.with_index(1)

    with [{"# " <> name, number} | rest] <- Enum.drop_while(lines, fn {line, _} -> line == "" end) do
      region = scope!(name, source, number, contract)

      sections =
        rest
        |> visible_lines()
        |> Enum.to_list()
        |> whole!(source)
        |> Enum.chunk_while(nil, &line!/2, &close_section(&1, nil))

      case sections do
        [] -> Diagnostic.fail!(:invalid_source, "expected a decision table", source)
        sections -> Enum.flat_map(sections, &table!(&1, source, region, contract))
      end
    else
      _ ->
        Diagnostic.fail!(
          :invalid_source,
          "expected a scope heading such as # NORTH or # COMMON",
          source
        )
    end
  end

  defp whole!(lines, source) do
    with {heading, number} <- Enum.find(lines, &match?({"# " <> _, _}, &1)) do
      Diagnostic.fail!(
        :invalid_source,
        "a file has one scope, so #{inspect(heading)} needs a file of its own",
        source,
        number
      )
    end

    with {text, number} <- loose(lines),
         do: Diagnostic.fail!(:invalid_table, not_a_row(text), source, number)

    lines
  end

  @doc """
  The first line that comes right after a table's row and isn't one. Markdown takes it as part
  of the table, so it can be a row that lost its first `|`.
  """
  def loose(lines) do
    lines
    |> Enum.zip(Enum.drop(lines, 1))
    |> Enum.find_value(fn {{row, _}, {text, _} = line} ->
      if String.starts_with?(String.trim(row), "|") and
           not (String.trim(text) =~ ~r/\A(\||#|\z)/),
         do: line
    end)
  end

  def not_a_row(text) do
    "a table's rows start with |, and an empty line ends the table; got #{inspect(String.trim(text))}"
  end

  defp scope!(name, source, number, contract) do
    case String.downcase(String.trim(name)) do
      "common" ->
        :common

      name ->
        values = Keyword.fetch!(contract.fields, contract.scope)

        case find_value(values, name, &(Schema.value_label(&1) |> String.downcase())) do
          {:ok, value} ->
            value

          nil ->
            Diagnostic.fail!(:invalid_source, "unknown scope #{inspect(name)}", source, number)
        end
    end
  end

  defp line!({"## " <> name, number}, previous),
    do: close_section(previous, {String.trim(name), number, []})

  defp line!(row, {name, number, rows}), do: {:cont, {name, number, [row | rows]}}

  defp line!({"|" <> _, number}, nil), do: {:cont, {:orphan, number, []}}
  defp line!(_prose, nil), do: {:cont, nil}

  defp close_section(nil, next), do: {:cont, next}

  defp close_section({name, number, rows}, next),
    do: {:cont, {name, number, Enum.reverse(rows)}, next}

  defp table!({:orphan, number, _}, source, _region, _contract),
    do: Diagnostic.fail!(:invalid_source, "table needs a decision heading", source, number)

  defp table!({name, number, section}, source, region, contract) do
    rows = table_rows!(section, source)

    {decision, {_mode, output_type}} =
      Enum.find(contract.decisions, fn {id, _} -> Atom.to_string(id) == name end) ||
        Diagnostic.fail!(:invalid_source, "unknown decision #{inspect(name)}", source, number)

    axes = Keyword.delete(contract.fields, contract.scope)

    columns =
      ["rule" | Enum.map(Keyword.keys(axes), &Atom.to_string/1)] ++ ~w(from until output evidence)

    case rows do
      [{head, line}, {divider, _} | data] when data != [] ->
        valid_header? = Enum.map(cells(head), &header_name/1) == columns
        separators = cells(divider)

        unless valid_header? and length(separators) == length(columns) and
                 Enum.all?(separators, &Regex.match?(~r/\A:?-{3,}:?\z/, &1)) do
          Diagnostic.fail!(
            :invalid_table,
            "expected columns #{Enum.join(columns, ", ")}",
            source,
            line
          )
        end

        Enum.map(data, &row!(&1, source, region, decision, output_type, axes))

      _ ->
        Diagnostic.fail!(
          :invalid_table,
          "expected a header, separator, and at least one rule",
          source,
          number
        )
    end
  end

  defp table_rows!(section, source) do
    blocks =
      section
      |> Enum.chunk_by(&pipe_row?/1)
      |> Enum.filter(fn [first | _] -> pipe_row?(first) end)

    case blocks do
      [] ->
        []

      [rows] ->
        rows

      [_, [{_, line} | _] | _] ->
        Diagnostic.fail!(
          :invalid_table,
          "use one contiguous table per decision heading",
          source,
          line
        )
    end
  end

  defp pipe_row?({"|" <> _, _}), do: true
  defp pipe_row?(_), do: false

  defp visible_lines(lines) do
    Stream.transform(lines, nil, fn {text, number} = line, fence ->
      marker = Regex.run(~r/\A(`{3,}|~{3,})(.*)\z/, text, capture: :all_but_first)

      case {fence, marker} do
        {nil, [opening, _]} ->
          {[], opening}

        {nil, nil} ->
          {[line], nil}

        {opening, [closing, suffix]} ->
          if String.starts_with?(closing, opening) and String.trim(suffix) == "",
            do: {[{"", number}], nil},
            else: {[], opening}

        {opening, nil} ->
          {[], opening}
      end
    end)
  end

  defp header_name(cell), do: cell |> String.downcase() |> String.replace(~r/\s+/, "_")

  defp row!({text, line}, source, region, decision, type, axes) do
    parts = cells(text)

    case Enum.split(parts, -(length(axes) + 4)) do
      {[id], rest} ->
        {values, [from, until, output, reference]} = Enum.split(rest, length(axes))

        unless id =~ ~r/\A[a-zA-Z0-9][a-zA-Z0-9_.:-]*\z/ and reference != "" do
          Diagnostic.fail!(
            :invalid_row,
            "expected a stable rule ID and an evidence reference",
            source,
            line
          )
        end

        predicates =
          axes
          |> Enum.zip(values)
          |> Enum.map(fn {{axis, members}, token} ->
            {axis, predicate!(token, members, axis, source, line)}
          end)

        from = date!(from, source, line)
        until = date!(until, source, line)

        if from != nil and until != nil and from >= until do
          Diagnostic.fail!(
            :invalid_row,
            "effective range must have From earlier than Until",
            source,
            line
          )
        end

        output =
          case Contract.value(output, type) do
            :error ->
              Diagnostic.fail!(
                :invalid_row,
                "invalid output #{inspect(output)} for #{decision}",
                source,
                line
              )

            output ->
              output
          end

        %{
          decision: decision,
          scope: region,
          predicates: predicates,
          from: from,
          until: until,
          output: output,
          evidence: %Evidence{rule: id, reference: reference, source: source, line: line}
        }

      _ ->
        Diagnostic.fail!(:invalid_row, "wrong number of cells", source, line)
    end
  end

  defp predicate!("*", _members, _axis, _source, _line), do: :*

  defp predicate!(token, members, axis, source, line) do
    case find_value(members, token, &Schema.value_label/1) do
      {:ok, value} ->
        value

      nil ->
        Diagnostic.fail!(:invalid_row, "unknown #{axis} value #{inspect(token)}", source, line)
    end
  end

  defp find_value(values, label, render) do
    Enum.find_value(values, fn value ->
      if render.(value) == label, do: {:ok, value}
    end)
  end

  defp date!("*", _source, _line), do: nil

  defp date!(text, source, line) do
    case Date.from_iso8601(text) do
      {:ok, date} ->
        Date.to_gregorian_days(date)

      _ ->
        Diagnostic.fail!(
          :invalid_row,
          "expected an ISO date or * for an open boundary",
          source,
          line
        )
    end
  end

  defp cells(line) do
    case String.split(line, "|") do
      ["" | rest] ->
        case Enum.split(rest, -1) do
          {cells, [""]} -> Enum.map(cells, &String.trim/1)
          _ -> []
        end

      _ ->
        []
    end
  end
end
