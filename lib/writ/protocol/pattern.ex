defmodule Writ.Protocol.Pattern do
  @moduledoc false

  alias Writ.{Cache, Types}
  alias Writ.Types.Copy

  # The shape of a message or reply, as a protocol's Pattern cell or the code
  # that makes it gives it:
  #
  #   * :any             any value, written _ or as any word that isn't a type
  #   * {:is, value}     that atom, number, or string
  #   * {:tuple, items}  a tuple of that size
  #   * {:tag, name}     the atom, or any tuple that starts with it: what a
  #                      name without a Pattern stands for
  #   * :map             any map or struct, written %{}
  #   * {:map, fields}   a map that has these fields, of which :__struct__ can be one
  #   * {:type, name}    any value of a type, written as a word such as pid
  #   * :ref             a value that the runtime made, such as a monitor's
  #   * {:prefix, text}  a string that starts like that, in the name of a topic
  #
  # Writ.Types decides which code takes a pattern. It needs one as a value
  # (value/2) and as something to match on (matches/2).

  @doc "Reads a Pattern cell."
  def parse(text) do
    source = text |> String.trim() |> String.trim("`")

    with {:ok, ast} <- Code.string_to_quoted(source),
         {:ok, pattern} <- cell(ast) do
      {:ok, runtime(pattern)}
    else
      _ ->
        {:error,
         "expected a pattern of atoms, strings, numbers, tuples, %{} with or without fields, types such as pid, and _, such as {:paid, _}; got #{inspect(source)}"}
    end
  end

  @doc "Reads the name of a topic, which can also be the start of a string: `\"cart:\" <> _`."
  def parse_topic(text) do
    source = text |> String.trim() |> String.trim("`")

    case Code.string_to_quoted(source) do
      {:ok, {:<>, _, [prefix, {_, _, context}]}}
      when is_binary(prefix) and prefix != "" and is_atom(context) ->
        {:ok, {:prefix, prefix}}

      _ ->
        with {:error, _} <- parse(text) do
          {:error,
           "expected a topic such as \"carts\", \"cart:\" <> _, or {:cart, _}; got #{inspect(source)}"}
        end
    end
  end

  defp cell({name, _, context}) when is_atom(name) and is_atom(context),
    do: {:ok, if(name in Types.types(), do: {:type, name}, else: :any)}

  defp cell(value) when is_atom(value) or is_number(value) or is_binary(value),
    do: {:ok, {:is, value}}

  defp cell({:%{}, _, []}), do: {:ok, :map}

  defp cell({:%{}, _, fields}) do
    with true <- Keyword.keyword?(fields),
         items = Enum.map(fields, fn {key, value} -> {key, cell(value)} end),
         false <- Enum.any?(items, &match?({_, :error}, &1)) do
      {:ok, {:map, for({key, {:ok, pattern}} <- items, do: {key, pattern})}}
    else
      _ -> :error
    end
  end

  defp cell({:%, _, [struct, {:%{}, _, fields}]}) do
    with {:ok, {:is, name} = struct} when is_atom(name) <- cell(struct),
         {:ok, fields} <- cell({:%{}, [], fields}) do
      fields = with(:map <- fields, do: {:map, []}) |> elem(1)
      {:ok, {:map, [{:__struct__, struct} | fields]}}
    else
      _ -> :error
    end
  end

  defp cell({:__aliases__, _, parts}), do: {:ok, {:is, Module.concat(parts)}}
  defp cell({left, right}), do: cell({:{}, [], [left, right]})

  defp cell({:{}, _, items}) do
    items = Enum.map(items, &cell/1)
    if :error in items, do: :error, else: {:ok, {:tuple, Enum.map(items, &elem(&1, 1))}}
  end

  defp cell(_ast), do: :error

  # The runtime makes the reference or pid of these.
  defp runtime({:tuple, [{:is, :DOWN}, :any | rest]}), do: {:tuple, [{:is, :DOWN}, :ref | rest]}

  defp runtime({:tuple, [{:is, :EXIT}, :any | rest]}),
    do: {:tuple, [{:is, :EXIT}, {:type, :pid} | rest]}

  defp runtime(pattern), do: pattern

  @doc "What a name without a Pattern stands for. A decision's status is the status itself."
  def named(name) do
    {:tag, name |> Atom.to_string() |> String.split(" → ") |> List.last() |> String.to_atom()}
  end

  @doc "A name in one of its shapes: the atom for 1, or a tuple of that size."
  def sized(name, 1), do: {:is, name}
  def sized(name, size), do: {:tuple, [{:is, name} | List.duplicate(:any, size - 1)]}

  @doc "The strings and numbers that a protocol's patterns tell apart."
  def literals(protocol) do
    for pattern <-
          Enum.map(Map.values(protocol.messages), & &1.pattern) ++
            Map.values(protocol.patterns) ++ Enum.map(protocol.topics, & &1.key),
        literal <- literals_in(pattern),
        uniq: true,
        do: literal
  end

  defp literals_in({:is, value}) when is_binary(value) or is_number(value), do: [value]
  defp literals_in({:prefix, text}), do: [Copy.starting(text)]
  defp literals_in({:tuple, items}), do: Enum.flat_map(items, &literals_in/1)
  defp literals_in({:map, fields}), do: Enum.flat_map(fields, &literals_in(elem(&1, 1)))
  defp literals_in(_pattern), do: []

  @longest 6

  @doc """
  The pattern as something to match on: a list of `{pattern, guard}`, where the guard can be nil.
  """
  def matches(pattern, copy)
  def matches(:any, _copy), do: [{Types.any(), nil}]
  def matches({:is, value}, copy), do: [{Copy.literal(value, copy), nil}]
  def matches(:map, _copy), do: [{{:%{}, [], []}, nil}]

  def matches({:type, type}, copy) do
    var = Types.var()

    [{var, Types.guard(type, var)}] ++
      for(value <- Copy.literals_of(type, copy), do: {value, nil})
  end

  def matches(:ref, copy),
    do: matches({:type, :reference}, copy) ++ matches({:type, :pid}, copy)

  def matches({:prefix, text}, copy) do
    for literal <- copy.literals,
        is_binary(literal),
        String.starts_with?(literal, text),
        do: {Copy.literal(literal, copy), nil}
  end

  def matches({:tag, name}, _copy) do
    [{name, nil}] ++
      for size <- 2..@longest,
          do: {{:{}, [], [name | for(_ <- 2..size, do: Types.any())]}, nil}
  end

  def matches({:tuple, items}, copy) do
    for {items, guards} <- together(items, copy), do: {{:{}, [], items}, all(guards)}
  end

  def matches({:map, fields}, copy) do
    {keys, items} = Enum.unzip(fields)

    for {items, guards} <- together(items, copy),
        do: {{:%{}, [], Enum.zip(keys, items)}, all(guards)}
  end

  defp together([], _copy), do: [{[], []}]

  defp together([item | items], copy) do
    for {pattern, guard} <- matches(item, copy),
        {patterns, guards} <- together(items, copy),
        do: {[pattern | patterns], List.wrap(guard) ++ guards}
  end

  @doc "The condition that all of them hold, or nil for none."
  def all([]), do: nil
  def all(guards), do: Enum.reduce(guards, &Types.remote(:erlang, :andalso, [&2, &1]))

  @doc """
  The pattern as an expression whose value can be anything that fits. A name without a Pattern
  is the atom, or a tuple of the `size` given for it.
  """
  def value(pattern, copy, sizes \\ %{})
  def value(:any, _copy, _sizes), do: Types.unknown()
  def value({:is, value}, copy, _sizes), do: Copy.literal(value, copy)
  def value(:map, _copy, _sizes), do: Types.value(:map)
  def value(:ref, _copy, _sizes), do: Types.value(:reference)

  def value({:type, type}, copy, _sizes) do
    case Copy.literals_of(type, copy) do
      [] -> Types.value(type)
      held -> Types.cases(Types.unknown(), Enum.with_index([Types.value(type) | held], &{&2, &1}))
    end
  end

  def value({:tuple, items}, copy, sizes),
    do: {:{}, [], Enum.map(items, &value(&1, copy, sizes))}

  # A struct has all its fields. Any other map can have more than the pattern names.
  def value({:map, fields} = pattern, copy, sizes) do
    with {:is, struct} <- fields[:__struct__], [_ | _] = keys <- keys(struct) do
      {:%{}, [], for(key <- keys, do: {key, value(fields[key] || :any, copy, sizes)})}
    else
      _ ->
        clauses =
          for {map, guard} <- matches(pattern, copy) do
            var = Types.var()
            {{:=, [], [map, var]}, guard, var}
          end

        Types.cases(Types.unknown(), clauses)
    end
  end

  def value({:tag, name}, _copy, sizes) do
    case sizes[name] do
      size when size in [nil, 1] -> name
      size -> {:{}, [], [name | for(_ <- 2..size, do: Types.unknown())]}
    end
  end

  @doc "The shape of what a Phoenix endpoint broadcasts."
  def event(event, payload) do
    {:map, [__struct__: {:is, Phoenix.Socket.Broadcast}, event: of(event), payload: of(payload)]}
  end

  defp keys(struct) do
    Cache.note({:code, {struct, :__struct__, 0}})

    if Code.ensure_loaded?(struct) and function_exported?(struct, :__struct__, 0),
      do: struct.__struct__() |> Map.keys() |> Enum.sort(),
      else: []
  end

  @doc "The shape of a message that an expression makes, as far as it shows."
  def of({:{}, _, items}), do: {:tuple, Enum.map(items, &of/1)}
  def of({left, right}), do: {:tuple, [of(left), of(right)]}

  def of({:%{}, _, [_ | _] = fields}) do
    if Keyword.keyword?(fields),
      do: {:map, for({key, value} <- fields, do: {key, of(value)})},
      else: :map
  end

  def of({:%{}, _, _}), do: :map

  def of({:%, _, [struct, map]}) when is_atom(struct) do
    case of(map) do
      {:map, fields} -> {:map, [{:__struct__, {:is, struct}} | fields]}
      :map -> {:map, [{:__struct__, {:is, struct}}]}
    end
  end

  def of({:%, _, _}), do: :map
  def of({:when, _, args}), do: of(hd(args))
  def of({:=, _, [left, right]}), do: with(:any <- of(left), do: of(right))
  def of(value) when is_atom(value) or is_number(value) or is_binary(value), do: {:is, value}
  def of(_ast), do: :any

  @doc "The patterns that leave one known part of this one open, and the one for anything."
  def wider(pattern), do: Enum.uniq(opened(pattern) ++ [:any])

  defp opened({:tuple, items}) do
    for {item, index} <- Enum.with_index(items),
        wider <- opened(item),
        do: {:tuple, List.replace_at(items, index, wider)}
  end

  defp opened({:map, fields}) do
    for {key, item} <- fields,
        wider <- opened(item),
        do: {:map, Keyword.replace(fields, key, wider)}
  end

  defp opened(pattern) when pattern in [:any, :ref], do: []
  defp opened(_pattern), do: [:any]

  @doc "Whether some value fits both."
  def overlap?(:any, _), do: true
  def overlap?(_, :any), do: true
  def overlap?({:tuple, a}, {:tuple, b}), do: length(a) == length(b) and all?(a, b, &overlap?/2)
  def overlap?({:tag, name}, {:tuple, [first | _]}), do: overlap?({:is, name}, first)
  def overlap?({:tuple, _} = a, {:tag, _} = b), do: overlap?(b, a)
  def overlap?({:tag, name}, {:is, value}), do: name === value
  def overlap?({:is, value}, {:tag, name}), do: name === value
  def overlap?({:type, type}, {:is, value}), do: Types.type?(type, value)
  def overlap?({:is, value}, {:type, type}), do: Types.type?(type, value)
  def overlap?({:type, _}, {:type, _}), do: true
  def overlap?({:type, type}, :map), do: type == :map
  def overlap?(:map, {:type, type}), do: type == :map
  def overlap?({:type, type}, :ref), do: type in [:pid, :reference]
  def overlap?(:ref, {:type, type}), do: type in [:pid, :reference]

  def overlap?({:map, a}, {:map, b}),
    do: Enum.all?(a, fn {key, item} -> overlap?(item, Keyword.get(b, key, :any)) end)

  def overlap?({:map, _}, other), do: other in [:map, {:type, :map}]
  def overlap?(other, {:map, _}), do: other in [:map, {:type, :map}]
  def overlap?(same, same), do: true
  def overlap?(_, _), do: false

  defp all?(a, b, fun), do: a |> Enum.zip(b) |> Enum.all?(fn {a, b} -> fun.(a, b) end)

  @doc "Whether a running system's value fits a declared pattern."
  def matches?(:any, _value), do: true
  def matches?(:map, value), do: is_map(value)

  def matches?({:map, fields}, value) do
    is_map(value) and
      Enum.all?(fields, fn {key, pattern} ->
        match?(%{^key => _}, value) and matches?(pattern, Map.fetch!(value, key))
      end)
  end

  def matches?({:type, type}, value), do: Types.type?(type, value)
  def matches?({:is, expected}, value), do: value === expected

  def matches?({:tag, name}, value) when is_tuple(value) and tuple_size(value) > 0,
    do: elem(value, 0) === name

  def matches?({:tag, name}, value), do: value === name
  def matches?(:ref, value), do: is_reference(value) or is_pid(value) or is_port(value)

  def matches?({:tuple, items}, value)
      when is_tuple(value) and tuple_size(value) == length(items),
      do: all?(items, Tuple.to_list(value), &matches?/2)

  def matches?(_pattern, _value), do: false

  @doc "Whether it starts with a known value, so that it can be told from others."
  def known?({:is, _}), do: true
  def known?(:map), do: true
  def known?({:map, _}), do: true
  def known?({:tag, _}), do: true
  def known?({:tuple, [first | _]}), do: known?(first)
  def known?(_), do: false

  @doc "What it starts with, if that is known."
  def first({:is, value}), do: value
  def first({:tag, name}), do: name
  def first({:tuple, [first | _]}), do: first(first)
  def first(_), do: nil

  def describe({:is, value}), do: inspect(value)
  def describe({:tag, name}), do: inspect(name)
  def describe({:prefix, text}), do: "#{inspect(text)} <> _"
  def describe({:tuple, items}), do: "{" <> Enum.map_join(items, ", ", &describe/1) <> "}"
  def describe({:type, type}), do: "#{type}"
  def describe(:map), do: "%{}"

  def describe({:map, fields}) do
    {struct, fields} = Keyword.pop(fields, :__struct__)
    name = with {:is, name} <- struct, do: inspect(name), else: (_ -> "")
    "%#{name}{" <> Enum.map_join(fields, ", ", fn {k, v} -> "#{k}: #{describe(v)}" end) <> "}"
  end

  def describe(_), do: "_"
end
