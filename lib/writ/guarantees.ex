defmodule Writ.Guarantees do
  @moduledoc false

  # Reads the `## Guarantees` table of a Markdown file: what functions of a module always do, for
  # which arguments. Every cell has a fixed grammar; anything that doesn't fit is an error at its
  # line. A cell is only ever read, never run.
  #
  # An expression is one of
  #
  #   * {:call, module or nil, name, args}, where nil is the module that is tested
  #   * {:var, name}, {:value, value}, {:tuple, items}, {:list, items}, :any (written _)
  #   * {:op, :+ | :- | :*, left, right}

  alias Writ.{Diagnostic, Types}

  @columns ["function", "for", "always"]

  # In a string, nothing separates.
  @string ~S/"(?:\\.|[^"\\])*"(*SKIP)(*F)|/

  def parse!(source, markdown) do
    case section(markdown) do
      nil ->
        Diagnostic.fail!(:invalid_source, "expected a ## Guarantees section", source)

      {number, lines} ->
        lines |> rows!(source, number) |> Enum.map(&row!(&1, source))
    end
  end

  defp section(markdown) do
    lines = markdown |> String.split(~r/\R/) |> Enum.map(&String.trim/1) |> Enum.with_index(1)

    lines
    |> visible()
    |> Enum.drop_while(fn {text, _} -> not (text =~ ~r/\A##\s+guarantees\z/i) end)
    |> case do
      [] -> nil
      [{_, number} | rest] -> {number, Enum.take_while(rest, &(not (elem(&1, 0) =~ ~r/\A##?\s/)))}
    end
  end

  # Without the lines in fenced code blocks.
  defp visible(lines) do
    {lines, _} =
      Enum.flat_map_reduce(lines, nil, fn {text, _} = line, fence ->
        marker = Regex.run(~r/\A(?:`{3,}|~{3,})/, text)

        cond do
          fence == nil and marker == nil -> {[line], nil}
          fence == nil -> {[], hd(marker)}
          marker != nil and String.starts_with?(text, fence) -> {[], nil}
          true -> {[], fence}
        end
      end)

    lines
  end

  defp rows!(lines, source, number) do
    with {text, line} <- Writ.Markdown.loose(lines),
         do: fail!(Writ.Markdown.not_a_row(text), source, line, :invalid_table)

    case Enum.filter(lines, &String.starts_with?(elem(&1, 0), "|")) do
      [{head, line}, {divider, _} | [_ | _] = rows] ->
        dividers = cells(divider)

        if Enum.map(cells(head), &String.downcase/1) != @columns or length(dividers) != 3 or
             not Enum.all?(dividers, &(&1 =~ ~r/\A:?-{3,}:?\z/)),
           do: fail!("expected columns Function, For, Always", source, line, :invalid_table)

        rows

      _ ->
        fail!(
          "expected a header, separator, and at least one row",
          source,
          number,
          :invalid_table
        )
    end
  end

  defp cells(text),
    do: text |> String.trim("|") |> String.split("|") |> Enum.map(&String.trim/1)

  defp row!({text, line}, source) do
    fail! = &fail!(&1, source, line, :invalid_row)

    {function, domains, always} =
      case text |> String.replace("`", "") |> cells() do
        [function, domains, always] -> {function, domains, always}
        _ -> fail!.("expected three cells: Function, For, and Always")
      end

    call =
      case expression!(function, fail!) do
        {:call, _, _, _} = call ->
          call

        _ ->
          fail!.("expected a function such as refund(paid, asked) in Function; got #{function}")
      end

    names = call |> names() |> Enum.uniq()
    parsed = domains!(domains, fail!)
    given = Keyword.keys(parsed)

    if missing = Enum.find(names, &(&1 not in given)),
      do: fail!.("For doesn't say what #{missing} can be")

    if extra = Enum.find(given, &(&1 not in names)),
      do: fail!.("For has #{extra}, but #{function} doesn't")

    if given != Enum.uniq(given), do: fail!.("For has #{hd(given -- Enum.uniq(given))} twice")

    statements = always |> split(~S/\s+and\s+/) |> Enum.map(&statement!(&1, names, fail!))

    for expression <- Enum.flat_map(statements, &parts/1),
        name <- names(expression),
        name not in names,
        do: fail!.("Always has #{name}, but #{function} doesn't")

    %{
      source: source,
      line: line,
      title: "#{function}: #{always}",
      call: call,
      domains: parsed,
      always: statements
    }
  end

  defp fail!(text, source, line, code), do: Diagnostic.fail!(code, text, source, line)

  defp split(text, separator),
    do: Regex.split(Regex.compile!(@string <> separator, "u"), String.trim(text))

  ## For

  defp domains!("", _fail!), do: []

  defp domains!(text, fail!) do
    for part <- split(text, ~S/,\s*(?=[a-z_][a-z0-9_]*:\s)/) do
      case Regex.run(~r/\A([a-z_][a-z0-9_]*):\s+(.+)\z/su, part) do
        [_, name, domain] ->
          {String.to_atom(name), domain!(String.trim(domain), fail!)}

        nil ->
          fail!.("expected what each argument can be, such as paid: integer from 0; got #{part}")
      end
    end
  end

  # {:integer, low, high}, {:values, list}, {:named, name}, {:list, domain, longest}, :string
  defp domain!("integer", _fail!), do: {:integer, nil, nil}
  defp domain!("boolean", _fail!), do: {:values, [true, false]}
  defp domain!("string", _fail!), do: :string

  defp domain!("integer " <> limits, fail!) do
    with [_ | found] <- Regex.run(~r/\A(?:from (-?[\d_]+))?(?: ?to (-?[\d_]+))?\z/, limits),
         [low, high] <- Enum.map(Enum.take(found ++ [""], 2), &limit/1),
         true <- low == nil or high == nil or low <= high do
      {:integer, low, high}
    else
      _ ->
        fail!.(
          "expected integer, integer from A, integer to B, or integer from A to B; " <>
            "got integer #{limits}"
        )
    end
  end

  defp domain!("list of up to " <> rest = text, fail!) do
    case Integer.parse(rest) do
      {longest, " " <> domain} when longest >= 0 ->
        {:list, domain!(String.trim(domain), fail!), longest}

      _ ->
        fail!.("expected list of up to N and what is in it; got #{text}")
    end
  end

  defp domain!("list of " <> domain, fail!),
    do: {:list, domain!(String.trim(domain), fail!), nil}

  defp domain!(text, fail!) do
    if text =~ ~r/\A[a-z][a-z0-9_]*\z/ and text not in ~w(true false nil) do
      {:named, String.to_atom(text)}
    else
      values =
        for part <- items(text) do
          case value(expression!(part, fail!)) do
            {:ok, value} ->
              value

            :error ->
              fail!.(
                "expected integer, boolean, string, list of ..., values such as :a, :b, " <>
                  "or the name of a set in values/1; got #{text}"
              )
          end
        end

      {:values, Enum.uniq(values)}
    end
  end

  defp limit(""), do: nil
  defp limit(text), do: text |> String.replace("_", "") |> String.to_integer()

  # Commas inside brackets belong to a value.
  defp items(text) do
    case Code.string_to_quoted("[" <> text <> "]") do
      {:ok, items} when is_list(items) -> Enum.map(items, &{:quoted, &1, text})
      _ -> [text]
    end
  end

  defp value({:value, value}), do: {:ok, value}

  defp value({kind, items}) when kind in [:tuple, :list] do
    values = Enum.map(items, &value/1)

    cond do
      :error in values -> :error
      kind == :list -> {:ok, Keyword.values(values)}
      true -> {:ok, values |> Keyword.values() |> List.to_tuple()}
    end
  end

  defp value(_other), do: :error

  ## Always

  defp statement!(text, names, fail!) do
    text = String.replace(text, "’", "'")
    read = &expression!(&1, fail!)

    cond do
      text in ["doesn't raise", "never raises"] ->
        :returns

      match = Regex.run(~r/\Araises ([A-Z][A-Za-z0-9_.]*)\z/, text) ->
        {:raises, Module.concat([Enum.at(match, 1)])}

      match = Regex.run(~r/\A(?:is the )?same as (.+)\z/s, text) ->
        {:is, read.(Enum.at(match, 1))}

      match = Regex.run(~r/\Aresult is from (.+?)(?: to (.+))?\z/s, text) ->
        [low, high] = match |> tl() |> Kernel.++([nil]) |> Enum.take(2)
        {:between, number!(low, read, fail!), high && number!(high, read, fail!)}

      match = Regex.run(~r/\Aresult is at least (.+)\z/s, text) ->
        {:between, number!(Enum.at(match, 1), read, fail!), nil}

      match = Regex.run(~r/\Aresult is at most (.+)\z/s, text) ->
        {:between, nil, number!(Enum.at(match, 1), read, fail!)}

      match = Regex.run(~r/\Aresult is one of (.+)\z/s, text) ->
        {:one_of, match |> Enum.at(1) |> items() |> Enum.map(read)}

      match = Regex.run(~r/\Aresult is never (.+)\z/s, text) ->
        {:never, read.(Enum.at(match, 1))}

      match = Regex.run(~r/\Aresult is (?:an? )?([a-z]+)\z/, text) ->
        word = match |> Enum.at(1) |> String.to_atom()

        cond do
          word in names -> {:is, {:var, word}}
          word in Types.types() -> {:type, word}
          true -> {:is, read.(Atom.to_string(word))}
        end

      match = Regex.run(~r/\Aresult is (.+)\z/s, text) ->
        {:is, read.(Enum.at(match, 1))}

      true ->
        fail!.(
          "expected result is X, result is one of X, Y, result is never X, " <>
            "result is from A to B, result is at least A, result is at most B, " <>
            "same as f(x), raises Error, or doesn't raise; got #{inspect(text)}"
        )
    end
  end

  defp number!(text, read, fail!) do
    case read.(text) do
      {:value, value} when not is_number(value) -> fail!.("expected a number; got #{text}")
      {kind, _} when kind in [:tuple, :list] -> fail!.("expected a number; got #{text}")
      :any -> fail!.("expected a number; got #{text}")
      expression -> expression
    end
  end

  ## Expressions

  defp expression!({:quoted, ast, text}, fail!), do: read!(ast, text, fail!)

  defp expression!(text, fail!) do
    case Code.string_to_quoted(text) do
      {:ok, ast} -> read!(ast, text, fail!)
      _ -> unreadable!(text, fail!)
    end
  end

  defp read!(ast, text, fail!) do
    with :error <- read(ast), do: unreadable!(text, fail!)
  end

  defp unreadable!(text, fail!) do
    fail!.(
      "expected values, arguments, + - *, _, and calls such as f(x) or Module.f(x); " <>
        "got #{inspect(text)}"
    )
  end

  defp read(value) when is_atom(value) or is_number(value) or is_binary(value),
    do: {:value, value}

  defp read({:-, _, [number]}) when is_number(number), do: {:value, -number}
  defp read({:_, _, context}) when is_atom(context), do: :any
  defp read({:__aliases__, _, parts}), do: {:value, Module.concat(parts)}
  defp read({left, right}), do: read({:{}, [], [left, right]})
  defp read({:{}, _, items}), do: all(items, &{:tuple, &1})
  defp read(items) when is_list(items), do: all(items, &{:list, &1})

  defp read({op, _, [left, right]}) when op in [:+, :-, :*],
    do: all([left, right], fn [left, right] -> {:op, op, left, right} end)

  defp read({{:., _, [{:__aliases__, _, parts}, name]}, _, args}) when is_atom(name),
    do: all(args, &{:call, Module.concat(parts), name, &1})

  defp read({name, _, context}) when is_atom(name) and is_atom(context), do: {:var, name}

  defp read({name, _, args}) when is_atom(name) and is_list(args) do
    if Macro.classify_atom(name) == :identifier and name not in [:fn, :__block__],
      do: all(args, &{:call, nil, name, &1}),
      else: :error
  end

  defp read(_ast), do: :error

  defp all(items, fun) do
    items = Enum.map(items, &read/1)
    if :error in items, do: :error, else: fun.(items)
  end

  @doc "The arguments that an expression names, in order."
  def names({:var, name}), do: [name]
  def names({:call, _, _, args}), do: Enum.flat_map(args, &names/1)
  def names({:op, _, left, right}), do: names(left) ++ names(right)
  def names({kind, items}) when kind in [:tuple, :list], do: Enum.flat_map(items, &names/1)
  def names(_other), do: []

  @doc "The functions that an expression calls, as `{module or nil, name, arity}`."
  def calls({:call, module, name, args}),
    do: [{module, name, length(args)} | Enum.flat_map(args, &calls/1)]

  def calls({:op, _, left, right}), do: calls(left) ++ calls(right)
  def calls({kind, items}) when kind in [:tuple, :list], do: Enum.flat_map(items, &calls/1)
  def calls(_other), do: []

  @doc "The expressions of a statement."
  def parts({:between, low, high}), do: Enum.reject([low, high], &is_nil/1)
  def parts({:one_of, expressions}), do: expressions
  def parts({kind, expression}) when kind in [:is, :never], do: [expression]
  def parts(_statement), do: []

  @doc "Code for an expression, to show it or to put it in a law. `_` has none."
  def quoted({:call, module, name, args}, tested) do
    args = Enum.map(args, &quoted(&1, tested))
    {{:., [], [module || tested, name]}, [], args}
  end

  def quoted({:op, op, left, right}, tested),
    do: {{:., [], [:erlang, op]}, [], [quoted(left, tested), quoted(right, tested)]}

  def quoted({:var, name}, _tested), do: {name, [], nil}
  def quoted({:value, value}, _tested), do: value
  def quoted({:list, items}, tested), do: Enum.map(items, &quoted(&1, tested))
  def quoted({:tuple, items}, tested), do: {:{}, [], Enum.map(items, &quoted(&1, tested))}

  def any?(:any), do: true
  def any?({kind, items}) when kind in [:tuple, :list], do: Enum.any?(items, &any?/1)
  def any?({:call, _, _, args}), do: Enum.any?(args, &any?/1)
  def any?({:op, _, left, right}), do: any?(left) or any?(right)
  def any?(_other), do: false
end
