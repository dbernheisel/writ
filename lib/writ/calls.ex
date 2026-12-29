defmodule Writ.Calls do
  @moduledoc false

  # Which functions call which, to find the ones that lead to a call of interest. The calls of a
  # module are kept until its code changes.

  alias Writ.{Beams, Cache}
  alias Writ.Types.Copy

  @doc """
  Reads the calls of the modules and of all that they lead to, as `%{module => read}`: its `calls`
  by function, and its `functions` with what identifies each of them, or nil without debug info.
  The calls to Elixir and OTP are left out, except for the functions in `keep`.
  """
  def read(modules, before, keep) do
    project = Map.new(modules, &{&1.name, &1})
    follow(Map.keys(project), project, before, keep, %{})
  end

  @doc """
  The same for only these modules. A project's code leads to thousands of others, which takes
  long to read, and what those send each other is theirs.
  """
  def of(modules, before, keep) do
    project = Map.new(modules, &{&1.name, &1})
    calls(Map.keys(project), project, before, keep)
  end

  @doc "Gives a finding the line that its place stands for, from Writ.Types.Copy.place/1."
  def located(%{line: {{module, name, arity}, offset}} = finding, read) do
    line =
      with %{functions: %{{^name, ^arity} => %{line: line}}} <- read[module],
           do: line + offset,
           else: (_ -> 0)

    %{finding | line: line}
  end

  def located(finding, _read), do: finding

  @doc "The modules that are called, but whose own calls weren't read."
  def others(read) do
    for {_, %{calls: calls}} <- read,
        {_, called} <- calls,
        {module, _, _} <- called,
        not is_map_key(read, module),
        uniq: true,
        do: module
  end

  defp follow([], _project, _before, _keep, read), do: read

  defp follow(names, project, before, keep, read) do
    read = Map.merge(read, calls(names, project, before, keep))
    follow(others(read), project, before, keep, read)
  end

  # A task gets a copy of all that its function holds, so what's the same is found outside of it.
  defp calls(names, project, before, keep) do
    {same, changed} =
      for(name <- names, do: {name, project[name] || Beams.stamp(name)})
      |> Enum.split_with(fn {name, stamp} ->
        match?(%{code: code} when code == stamp.code, before[name])
      end)

    same = Map.new(same, fn {name, _} -> {name, before[name]} end)

    for({name, stamp} <- changed, do: {name, stamp.code, stamp.path})
    |> Task.async_stream(
      fn {name, code, path} -> {name, Map.put(module(name, path, keep), :code, code)} end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce(same, fn {:ok, {name, calls}}, read -> Map.put(read, name, calls) end)
  end

  defp module(_name, nil, _keep), do: %{file: nil, functions: nil, uses: %{}, calls: []}

  defp module(name, path, keep) do
    case Beams.definitions(%{name: name, path: path}) do
      {:ok, definitions, file} ->
        definitions = Beams.index(definitions)
        functions = Map.new(definitions, fn {function, code} -> {function, identify(code)} end)

        %{
          file: file,
          functions: functions,
          uses: uses(definitions),
          sizes: Cache.hash(Copy.sizes_in(definitions)),
          calls: calls(name, definitions, keep)
        }

      :error ->
        %{file: nil, functions: nil, uses: %{}, calls: []}
    end
  end

  # The modules that the code names with options, such as `change {Announce, event: :opened}` in an
  # Ash resource, which its compiled code keeps as that tuple, and where that is. Only options that
  # are plain values are known. The others can stand for something else when they're used.
  defp uses(definitions) do
    found =
      for {_, {_, _, clauses}} <- definitions, {_, _, _, body} <- clauses, reduce: [] do
        found -> uses(body, nil, found)
      end

    for {use, sites} <- Enum.group_by(found, &elem(&1, 0), &elem(&1, 1)),
        into: %{},
        do: {use, sites |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()}
  end

  # Spark notes the place of what a resource declares next to it, and that of some options.
  defp uses({:%{}, _, [_ | _] = fields}, site, found) do
    with {:%{}, _, meta} <- List.keyfind(fields, :__spark_metadata__, 0, {nil, nil}) |> elem(1),
         true <- Keyword.keyword?(meta) do
      site = site(meta[:anno]) || site
      own = with {:%{}, _, own} <- meta[:properties_anno], do: own, else: (_ -> [])

      Enum.reduce(fields, found, fn
        {key, value}, found -> uses(value, site(own[key]) || site, found)
        other, found -> uses(other, site, found)
      end)
    else
      _ -> uses(fields, site, found)
    end
  end

  defp uses({module, options}, site, found) when is_atom(module) and is_list(options) do
    if Keyword.keyword?(options) and match?("Elixir." <> _, Atom.to_string(module)),
      do: uses(options, site, [{{module, Enum.map(options, &option/1)}, site} | found]),
      else: uses(options, site, found)
  end

  defp uses(ast, site, found) when is_tuple(ast), do: uses(Tuple.to_list(ast), site, found)
  defp uses([first | rest], site, found), do: uses(rest, site, uses(first, site, found))
  defp uses(_ast, _site, found), do: found

  defp site(anno) do
    with true <- anno != nil and :erl_anno.is_anno(anno),
         file when file != :undefined <- :erl_anno.file(anno),
         line when line > 0 <- :erl_anno.line(anno),
         do: {to_string(file), line},
         else: (_ -> nil)
  end

  defp option({key, value}) when is_atom(value) or is_binary(value) or is_number(value),
    do: {key, {:value, value}}

  defp option({key, _value}), do: {key, :unknown}

  @doc """
  Who uses a module with which options, from what was read:
  `%{module => %{options => [{user, [{file, line}]}]}}`.
  """
  def uses_in(read) do
    for {user, %{uses: uses}} <- Enum.sort(read),
        {{module, options}, sites} <- uses,
        reduce: %{} do
      all ->
        Map.update(all, module, %{options => [{user, sites}]}, fn known ->
          Map.update(known, options, [{user, sites}], &(&1 ++ [{user, sites}]))
        end)
    end
  end

  # Where a function is doesn't change what it does.
  defp identify({kind, meta, clauses}) do
    line = meta[:line] || 0
    code = Beams.lines(clauses, &(&1 - line))
    <<hash::binary-size(12), _::binary>> = Cache.hash({kind, meta[:context], code})
    %{line: line, hash: hash, own?: kind in [:def, :defp] and meta[:context] != GenServer}
  end

  defp calls(module, definitions, keep) do
    for {function, {_, _, clauses}} <- definitions,
        found = called(for({_, _, _, body} <- clauses, do: body), module, definitions),
        called = Enum.filter(found, &(&1 in keep or not Beams.stdlib?(elem(&1, 0)))),
        called != [],
        do: {function, called}
  end

  defp called(bodies, module, definitions) do
    {_, called} =
      Macro.prewalk(bodies, MapSet.new(), fn
        {{:., _, [mod, name]}, _, args} = ast, called
        when is_atom(mod) and is_atom(name) and is_list(args) ->
          {ast, MapSet.put(called, {mod, name, length(args)})}

        {name, _, args} = ast, called when is_atom(name) and is_list(args) ->
          if is_map_key(definitions, {name, length(args)}),
            do: {ast, MapSet.put(called, {module, name, length(args)})},
            else: {ast, called}

        ast, called ->
          {ast, called}
      end)

    called
  end

  @doc "The functions that call one of `talks`, themselves or through others that were read."
  def leading(read, talks) do
    callers =
      for {module, %{calls: calls}} <- read,
          {{name, arity}, called} <- calls,
          function <- called,
          reduce: %{} do
        callers ->
          Map.update(callers, function, [{module, name, arity}], &[{module, name, arity} | &1])
      end

    back(Enum.flat_map(talks, &Map.get(callers, &1, [])), callers, MapSet.new())
  end

  defp back([], _callers, seen), do: seen

  defp back([function | rest], callers, seen) do
    if function in seen,
      do: back(rest, callers, seen),
      else: back(Map.get(callers, function, []) ++ rest, callers, MapSet.put(seen, function))
  end
end
