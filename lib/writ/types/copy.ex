defmodule Writ.Types.Copy do
  @moduledoc false

  # Makes the copy of a function's code that Writ.Types asks its questions in.
  #
  # The copy does what the code does, written so that the type checker can
  # follow it from the values that go in:
  #
  #   * a call to a function of the module becomes a case on its arguments, so
  #     that it's read for these arguments and not for all of them
  #   * `with`, `cond`, `and`, `or`, `not`, `==` with a literal, and a match
  #     that can fail become a case, whose clauses can be ruled out
  #   * a case that has no clause for everything gets one that stands for the
  #     missing clause (`writ_gap`)
  #   * the strings and numbers that a protocol names become atoms, because
  #     the checker knows a string only as a string
  #
  # Clauses keep their identity: the same clause has the same version and head
  # in each copy, whichever values go in.

  alias Writ.{Beams, Cache, Types}

  @max_depth 8
  @budget 150
  @booleans [:andalso, :orelse]
  @comparisons [:==, :"=:=", :"/=", :"=/="]

  defstruct [
    :module,
    :call,
    :opened,
    literals: [],
    prefixes: [],
    each?: false,
    same?: false,
    talks: MapSet.new(),
    leads: MapSet.new()
  ]

  @doc """
  What copies of a module need. `definitions` is its debug info, or nil to read it. `talks` are the functions of
  interest, and `leads` those that call one, from Writ.Calls: other modules are only opened on
  the way to one. `call` rewrites each call to one. `literals` are the strings and numbers to tell apart.
  A string that starts with one of `prefixes` counts as starting/1 of it. With `each?`, what is
  done for each item of a list is done for its first one, because the checker doesn't look into
  `for` or into a function that `Enum.each` is given.
  """
  def new(module, definitions, opts \\ []) do
    if definitions, do: Process.put({:writ_defs, module}, Beams.index(definitions))
    struct!(%__MODULE__{module: module}, opts)
  end

  @doc "The code of a function with values going in, as an expression."
  def enter(copy, name, args, prefix \\ []) do
    copy = %{copy | opened: :counters.new(1, [])}
    {copy, open({copy.module, name, length(args)}, args, prefix, [], [], copy)}
  end

  @doc "Opens the calls in a copy, one level at a time, for `Writ.Types.settle/3`."
  def expand(copy) do
    fn ast ->
      case Macro.postwalk(ast, false, &expand(&1, &2, copy)) do
        {ast, true} -> {:expanded, ast}
        _ -> :done
      end
    end
  end

  defp expand({{:., _, [_, _]}, meta, args} = ast, changed?, copy) do
    with {function, site, stack} <- meta[:writ_call],
         false <- List.keymember?(stack, function, 0),
         true <- length(stack) < @max_depth,
         true <- :counters.get(copy.opened, 1) < @budget,
         true <- open?(function, stack, copy),
         {_, _, [_ | _]} <- code(function, copy) do
      :counters.add(copy.opened, 1, 1)
      {open(function, args, site, stack, meta, copy), true}
    else
      _ -> {ast, changed?}
    end
  end

  defp expand(ast, changed?, _copy), do: {ast, changed?}

  # The function as a case on its arguments.
  defp open({module, name, arity} = function, args, site, stack, meta, copy) do
    {_kind, _meta, clauses} = code(function, copy)
    line = Keyword.take(meta, [:line])

    clauses =
      for {{at, params, guards, body}, index} <- Enum.with_index(clauses) do
        body = put_literals(body, params, args)
        head = tuple(params)
        head = if guards == [], do: head, else: {:when, [], [head, guard(guards)]}

        {:->, [writ_id: index] ++ at, [[head], body]}
        |> label({site, index}, [{function, line[:line]} | stack], copy)
      end

    version = id({site, module, name, arity})
    clauses = clauses ++ [gap(version, line)]
    {:case, [version: version, writ_open: function] ++ line, [tuple(args), [do: clauses]]}
  end

  # An argument that is an atom can decide a comparison in the body. From options, it's known what
  # each one is, where the checker only knows that there is a list.
  defp put_literals(body, params, args) do
    literals =
      for {param, arg} <- Enum.zip(params, args),
          is_atom(arg) or options?(arg),
          var = named(param),
          into: %{},
          do: {var, arg}

    if literals == %{},
      do: body,
      else:
        Macro.postwalk(body, fn
          # A literal needs no pin.
          {:^, _, [value]} when is_atom(value) ->
            value

          {{:., _, [module, name]}, _, [options | args]} = ast ->
            option(module, name, options, args) || ast

          ast ->
            Map.get(literals, named(ast), ast)
        end)
  end

  # Only plain values, since anything else would run as often as it's used.
  defp options?([_ | _] = arg) do
    unknown = Types.unknown()

    Keyword.keyword?(arg) and
      Enum.all?(arg, fn {_, value} ->
        is_atom(value) or is_binary(value) or is_number(value) or value == unknown
      end)
  end

  defp options?(_arg), do: false

  # `options[key]` and the like, or nil for any other call.
  defp option(module, name, options, [key | default])
       when {module, name} in [{Access, :get}, {Keyword, :get}, {Keyword, :fetch!}] and
              is_atom(key) do
    if options?(options) do
      case {Keyword.fetch(options, key), name, default} do
        {{:ok, value}, _, _} -> value
        {:error, :get, []} -> {:__block__, [], [nil]}
        {:error, :get, [default]} -> default
        _ -> nil
      end
    end
  end

  defp option(_module, _name, _options, _args), do: nil

  defp tuple(items), do: {:{}, [], items}
  defp guard([guard]), do: guard
  defp guard([guard | rest]), do: {:when, [], [guard, guard(rest)]}

  defp gap(version, line) do
    any = {:_, [version: id({version, :gap})], nil}
    {:->, [writ_id: :gap] ++ line, [[any], Types.crash(:writ_gap)]}
  end

  # The checker wants integers. The compiler numbers variables per clause.
  defp id(term) do
    <<id::unsigned-integer-size(96), _::binary>> = :erlang.md5(:erlang.term_to_binary(term))
    id
  end

  # Gives a clause that is put into a copy names of its own. The `stack` has the functions that
  # were opened to get there, each with the line of the call.
  defp label(ast, prefix, stack, copy) do
    Macro.postwalk(ast, fn
      {{:., _, [module, name]} = dot, [{:writ_site, {function, site}} | _] = meta, args} = ast
      when is_atom(module) and is_atom(name) ->
        call = {dot, relabel(meta, prefix, stack), args}

        if function in copy.talks,
          do: copy.call.(call, %{function: function, id: id({prefix, site}), stack: stack}),
          else: if(is_list(args), do: call, else: ast)

      {{:., _, [:erlang, op]}, [{:writ_compare, version} | meta], [left, right]}
      when is_atom(left) or is_atom(right) ->
        {literal, value} = if is_atom(right), do: {right, left}, else: {left, right}
        compare(value, literal, op, [version: id({prefix, version})] ++ meta)

      {name, meta, args} when is_list(meta) ->
        {name, relabel(meta, prefix, stack), args}

      other ->
        other
    end)
  end

  defp relabel(meta, prefix, stack) do
    # Only the function's own code is of interest to who asks about its cases.
    meta = if match?([_], stack), do: meta, else: Keyword.delete(meta, :writ_case)

    Keyword.new(meta, fn
      {:version, version} -> {:version, id({prefix, version})}
      {:writ_site, {function, site}} -> {:writ_call, {function, {prefix, site}, stack}}
      other -> other
    end)
  end

  ## Reading a copy

  @doc """
  The clauses in a copy, by the version of their case: `{id, head, line}` in order. The id is the
  same in every copy, and `:gap` for the one that stands for a missing clause.
  """
  def clauses(ast) do
    {_, cases} =
      Macro.prewalk(ast, %{}, fn
        {:case, meta, [_, [do: clauses]]} = ast, cases ->
          clauses =
            for {:->, at, [head, _]} <- clauses,
                # The others belong to a value that was put in.
                Keyword.has_key?(at, :writ_id),
                do: {id(meta, at), head, at[:line] || meta[:line]}

          {ast, if(clauses == [], do: cases, else: Map.put(cases, meta[:version], clauses))}

        ast, cases ->
          {ast, cases}
      end)

    cases
  end

  @doc "The ids of the clauses that each case in a copy is within, by the version of the case."
  def within(ast), do: within(ast, [], %{})

  defp within({:case, meta, [subject, [do: clauses]]}, above, found) do
    found = within(subject, above, Map.put(found, meta[:version], above))

    Enum.reduce(clauses, found, fn {:->, at, [head, body]}, found ->
      above = if Keyword.has_key?(at, :writ_id), do: [id(meta, at) | above], else: above
      within(body, above, within(head, above, found))
    end)
  end

  defp within({left, _, right}, above, found),
    do: within(right, above, within(left, above, found))

  defp within({left, right}, above, found), do: within(right, above, within(left, above, found))
  defp within([_ | _] = list, above, found), do: Enum.reduce(list, found, &within(&1, above, &2))
  defp within(_other, _above, found), do: found

  defp id(meta, at), do: if(at[:writ_id] == :gap, do: :gap, else: {meta[:version], at[:writ_id]})

  @doc """
  Puts `ask.(value, index)` in place of each value that a copy can return. Gives the new code and
  what is known of each value: its `ast`, the code that `ran` before it, the clauses it is
  `under`, and whether an exit was `caught?` on the way.
  """
  def returns(ast, ask) do
    {ast, {_, found}} = returns(ast, %{ran: [], under: [], caught?: false}, {ask, []})
    {ast, Enum.reverse(found)}
  end

  defp returns({:__block__, [], [_ | _] = expressions}, way, acc) do
    {before, [last]} = Enum.split(expressions, -1)
    {last, acc} = returns(last, %{way | ran: Enum.reverse(before) ++ way.ran}, acc)
    {{:__block__, [], before ++ [last]}, acc}
  end

  defp returns({:case, meta, [subject, [do: clauses]]}, way, acc) do
    {clauses, acc} =
      Enum.map_reduce(clauses, acc, fn {:->, at, [head, body]}, acc ->
        under = [{id(meta, at), at[:line] || meta[:line]} | way.under]
        {body, acc} = returns(body, %{way | ran: [subject | way.ran], under: under}, acc)
        {{:->, at, [head, body]}, acc}
      end)

    {{:case, meta, [subject, [do: clauses]]}, acc}
  end

  defp returns({:try, meta, [blocks]}, way, acc) do
    way = %{way | ran: List.wrap(blocks[:after]) ++ way.ran}
    tried = %{way | ran: [blocks[:do] | way.ran]}

    {blocks, acc} =
      Enum.map_reduce(blocks, acc, fn
        {:do, body}, acc ->
          if blocks[:else], do: {{:do, body}, acc}, else: tag(:do, returns(body, way, acc))

        {:after, body}, acc ->
          {{:after, body}, acc}

        {key, clauses}, acc ->
          tag(key, each(clauses, &%{tried | caught?: key == :catch and exit?(&1)}, acc))
      end)

    {{:try, meta, [blocks]}, acc}
  end

  defp returns({:receive, meta, [blocks]}, way, acc) do
    {blocks, acc} =
      Enum.map_reduce(blocks, acc, fn {key, clauses}, acc ->
        tag(key, each(clauses, fn _ -> way end, acc))
      end)

    {{:receive, meta, [blocks]}, acc}
  end

  defp returns(ast, way, {ask, found}) do
    ran = Enum.reverse([ast | way.ran])

    if Enum.any?(ran, &never?/1) do
      {ast, {ask, found}}
    else
      value = Map.merge(way, %{ast: ast, ran: ran, index: length(found)})
      {ask.(ast, value.index), {ask, [value | found]}}
    end
  end

  # Whether an expression certainly raises, also in one of its arguments.
  defp never?({{:., _, [:erlang, name]}, _, args})
       when name in [:error, :raise] and is_list(args),
       do: true

  defp never?({:=, _, [_, value]}), do: never?(value)

  defp never?({:case, _, [subject, [do: clauses]]}),
    do: never?(subject) or Enum.all?(clauses, fn {:->, _, [_, body]} -> never?(body) end)

  # What these hold may not run, or is caught.
  defp never?({form, _, _}) when form in [:fn, :&, :for, :try, :receive, :<<>>], do: false
  defp never?({form, _, args}) when is_list(args), do: never?(form) or Enum.any?(args, &never?/1)
  defp never?({left, right}), do: never?(left) or never?(right)
  defp never?([first | rest]), do: never?(first) or never?(rest)
  defp never?(_ast), do: false

  @doc """
  The cases in a copy that have no clause left, as `{version, line}`. Whatever gets to one fails,
  unless something there catches it.
  """
  def dead_ends(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {:try, meta, [blocks]} = ast, found ->
          if blocks[:rescue] || blocks[:catch],
            do: {{:try, meta, [Keyword.delete(blocks, :do)]}, found},
            else: {ast, found}

        {:case, meta, [_, [do: [{:->, at, _}]]]} = ast, found ->
          {ast,
           if(at[:writ_id] == :gap, do: [{meta[:version], meta[:line]} | found], else: found)}

        ast, found ->
          {ast, found}
      end)

    Enum.reverse(found)
  end

  defp tag(key, {value, acc}), do: {{key, value}, acc}

  defp each(clauses, way, acc) do
    Enum.map_reduce(clauses, acc, fn {:->, at, [head, body]}, acc ->
      {body, acc} = returns(body, way.(head), acc)
      {{:->, at, [head, body]}, acc}
    end)
  end

  defp exit?([{:when, _, [kind | _]}]), do: exit?([kind])
  defp exit?([kind | _]), do: kind == :exit or variable?(kind)

  ## Which functions can be opened

  # A function of another module is only of interest when it leads to one that is. Such a function
  # can have helpers in its module, like one that makes the name of a topic.
  defp open?({module, _, _} = function, [{{caller, _, _}, _} | _], copy),
    do: module in [copy.module, caller] or leads?(function, copy)

  defp code(function, copy) do
    Cache.note({:code, function})
    key = {:writ_code, function, copy.literals, copy.same?}

    with nil <- Process.get(key) do
      code =
        case definition(function) do
          {kind, meta, clauses} when kind in [:def, :defp] ->
            {kind, meta, normal(function, clauses, copy)}

          _ ->
            :none
        end

      Process.put(key, code)
      code
    end
  end

  @doc "Where the state of a server's callback has to hold a value that came with the message."
  def held(module, {name, arity}) do
    {_, _, clauses} = definition({module, name, arity}) || {nil, nil, []}

    for {_, params, _, _} <- clauses,
        {message, [state]} = Enum.split(params, -1),
        vars = vars(message),
        {path, var} <- fields(state, []),
        var in vars,
        uniq: true,
        do: path
  end

  defp vars(ast) do
    {_, vars} = Macro.prewalk(ast, [], &{&1, List.wrap(named(&1)) ++ &2})
    vars
  end

  defp fields({:=, _, [left, right]}, path), do: fields(left, path) ++ fields(right, path)
  defp fields({:%, _, [_, map]}, path), do: fields(map, path)

  defp fields({:%{}, _, pairs}, path),
    do: for({key, value} <- pairs, found <- fields(value, path ++ [key]), do: found)

  defp fields(ast, path), do: if(var = named(ast), do: [{path, var}], else: [])

  @doc "The struct that the callbacks of a server match their state with, if there is one."
  def state_struct(module) do
    structs =
      for {name, arity} <- [handle_call: 3, handle_cast: 2, handle_info: 2, handle_continue: 2],
          {_, _, clauses} <- [definition({module, name, arity})],
          {_, params, _, _} <- clauses,
          struct = matched_struct(List.last(params)),
          uniq: true,
          do: struct

    if match?([_], structs), do: hd(structs)
  end

  defp matched_struct({:=, _, [left, right]}),
    do: matched_struct(left) || matched_struct(right)

  defp matched_struct({:%, _, [struct, _]}) when is_atom(struct), do: struct
  defp matched_struct(_), do: nil

  @doc """
  The size of the tuples that a module's patterns have for each name that they start with. A
  protocol's name without a Pattern stands for the atom, or for such a tuple.
  """
  def sizes(module) do
    Cache.note({:sizes, module})
    sizes_in(defined(module))
  end

  @doc false
  def sizes_in(definitions) do
    for {name, sizes} <- shapes(definitions),
        size = Enum.min(sizes -- [1], fn -> nil end),
        into: %{},
        do: {name, size}
  end

  @doc """
  All the sizes, with 1 for the atom itself: `%{ring: [1, 3]}`.
  """
  def shapes(definitions) do
    for {_, {_, _, clauses}} <- definitions,
        {_, params, _, body} <- clauses,
        head <- [params | heads(body)],
        {name, size} <- tuples(head) ++ atoms(head),
        uniq: true do
      {name, size}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  # Those that a clause takes on their own, and not as a part of something.
  defp atoms([{:when, _, args}]), do: atoms(args)
  defp atoms([{:<-, _, [pattern, _]}]), do: atoms([pattern])
  defp atoms(head) when is_list(head), do: for(name <- head, is_atom(name), do: {name, 1})
  defp atoms({:when, _, [pattern | _]}), do: atoms([pattern])
  defp atoms(name), do: atoms([name])

  defp heads(body) do
    {_, heads} =
      Macro.prewalk(body, [], fn
        {:->, _, [head, _]} = ast, heads -> {ast, [head | heads]}
        {op, _, [pattern, _]} = ast, heads when op in [:<-, :=] -> {ast, [pattern | heads]}
        ast, heads -> {ast, heads}
      end)

    heads
  end

  defp tuples(head) do
    {_, found} =
      Macro.prewalk(head, [], fn
        {:{}, _, [name | rest]} = ast, found when is_atom(name) ->
          {ast, [{name, 1 + length(rest)} | found]}

        {name, _} = ast, found when is_atom(name) ->
          {ast, [{name, 2} | found]}

        ast, found ->
          {ast, found}
      end)

    found
  end

  @doc "Tells where the modules of a project are, which needn't be loaded."
  def know(modules),
    do: for(%{name: name, path: path} <- modules, do: Process.put({:writ_path, name}, path))

  @doc "A function of a module as `{kind, meta, clauses}`, or nil."
  def definition({module, name, arity} = function) do
    Cache.note({:code, function})

    with {kind, meta, clauses} <- defined(module)[{name, arity}],
         do: {kind, meta, mark(function, meta, clauses)}
  end

  @doc "Whether a module that calls something without a module's name calls its own function."
  def defines?(module, name, arity), do: is_map_key(defined(module), {name, arity})

  # A module's definitions by function, or an empty map.
  defp defined(module) do
    with nil <- Process.get({:writ_defs, module}) do
      definitions =
        case Process.get({:writ_path, module}) do
          nil -> if Beams.stdlib?(module), do: %{}, else: Beams.loaded(module) || %{}
          path -> Beams.at(module, path) || %{}
        end

      Process.put({:writ_defs, module}, definitions)
      definitions
    end
  end

  ## Lines

  # Code moves when something is written above it, which changes nothing about it. After moves/0,
  # each line in a copy is a number that stands for a line of some function, so that what is found
  # can be kept. place/1 tells which.

  @span 0x1000000

  @doc "Makes the lines in this process stand for their place in a function."
  def moves, do: Process.put(:writ_moves, :counters.new(1, []))

  @doc "The place that such a line stands for, as `{function, lines after its start}`."
  def place(line) when is_integer(line) and line >= @span,
    do: {Process.get({:writ_place, div(line, @span)}), rem(line, @span) - div(@span, 2)}

  def place(line), do: line

  defp mark(function, meta, clauses) do
    if places = Process.get(:writ_moves) do
      start = meta[:line] || 0

      place =
        with nil <- Process.get({:writ_place, function}) do
          :counters.add(places, 1, 1)
          place = :counters.get(places, 1)
          Process.put({:writ_place, function}, place)
          Process.put({:writ_place, place}, function)
          place
        end

      Beams.lines(clauses, &(place * @span + div(@span, 2) + &1 - start))
    else
      clauses
    end
  end

  @doc "Forgets the code that this process read, which can be a lot."
  def forget do
    for {key, _} <- Process.get(),
        is_tuple(key) and elem(key, 0) in [:writ_defs, :writ_code],
        do: Process.delete(key)
  end

  @doc "Whether a function calls one of interest, itself or through others."
  def leads?(function, copy) do
    Cache.note({:leads, function})
    function in copy.leads
  end

  ## Rewriting

  defp normal(function, clauses, copy) do
    at = {copy, function, :counters.new(1, [])}

    for {meta, params, guards, body} <- clauses do
      {params, guards, bound} = head(params, guards, at)
      {clean(meta), params, guards, block(bound ++ [body(body, at)], at)}
    end
  end

  defp next({_, _, counter}) do
    :counters.add(counter, 1, 1)
    # Apart from the versions that the compiler gives, which start at 0.
    -:counters.get(counter, 1)
  end

  # The checker keeps quiet about code that a macro made.
  defp clean(meta) do
    {made, meta} = Keyword.split(meta, [:generated, :type_check, :optimize_boolean])
    if made == [], do: meta, else: [{:writ_made, true} | meta]
  end

  defp made(subject, clauses, meta, at) do
    clauses =
      for {clause, index} <- Enum.with_index(clauses) do
        case clause do
          {pattern, body} ->
            {:->, [writ_id: index], [[pattern], body]}

          {pattern, guard, body} ->
            {:->, [writ_id: index], [[{:when, [], [pattern, guard]}], body]}
        end
      end

    {:case, [version: next(at)] ++ Keyword.take(meta, [:line]), [subject, [do: clauses]]}
  end

  defp compare(value, literal, op, meta) do
    same? = op in [:==, :"=:="]
    any = {:_, [version: id({meta[:version], :any})], nil}

    clauses = [
      {:->, [writ_id: 0], [[literal], same?]},
      {:->, [writ_id: 1], [[any], not same?]}
    ]

    {:case, Keyword.take(meta, [:version, :line]), [value, [do: clauses]]}
  end

  defp any(at), do: {:_, [version: next(at)], nil}

  defp body({:__block__, _, [_ | _] = expressions}, at),
    do: expressions |> Enum.map(&statement(&1, at)) |> block(at)

  defp body({:=, meta, [_, _]} = match, at) do
    case match(match, at) do
      {pattern, value, [], []} ->
        {:=, clean(meta), [pattern, value]}

      # Within an expression, that the match can fail isn't followed.
      {pattern, value, _, bound} ->
        {:__block__, [], bound ++ [{:=, clean(meta), [pattern, value]}]}
    end
  end

  defp body({:case, meta, [subject, [do: clauses]]}, at) do
    clauses = clauses(clauses, at)
    version = next(at)
    made = if clean(meta)[:writ_made], do: [writ_made: true], else: []
    meta = [version: version, writ_case: true] ++ made ++ Keyword.take(meta, [:line])
    clauses = if open_ended?(clauses), do: clauses, else: clauses ++ [gap(version, meta)]
    # A gap's own version has to be labelled like the rest.
    {:case, meta, [body(subject, at), [do: clauses]]}
  end

  defp body({:cond, meta, [[do: clauses]]}, at) do
    clauses
    |> Enum.reverse()
    |> Enum.reduce(Types.crash(:writ_cond), fn {:->, _, [[condition], body]}, otherwise ->
      var = {:writ, [version: next(at)], nil}

      falsy =
        Types.remote(:erlang, :orelse, [
          Types.remote(:erlang, :"=:=", [var, false]),
          Types.remote(:erlang, :"=:=", [var, nil])
        ])

      made(body(condition, at), [{var, falsy, otherwise}, {any(at), body(body, at)}], meta, at)
    end)
  end

  defp body({:with, meta, args}, at) do
    {steps, [blocks]} = Enum.split(args, -1)
    otherwise = blocks[:else] && {blocks[:else], meta}
    with_steps(steps, blocks[:do], otherwise, at)
  end

  defp body({:for, meta, [_ | _] = args}, {%{each?: true}, _, _} = at) do
    {steps, [blocks]} = Enum.split(args, -1)

    # The list that it makes isn't known.
    if match?([{:->, _, _} | _], blocks[:do]) or Enum.any?(steps, &match?({:<<>>, _, _}, &1)),
      do: {:for, clean(meta), Enum.map(steps, &body(&1, at)) ++ [blocks(blocks, at)]},
      else: {:__block__, [], [first(steps, blocks[:do], at), Types.unknown()]}
  end

  defp body(
         {{:., _, [module, name]}, meta, [list, {:fn, _, [{:->, _, [[item], body]}]}]},
         {%{each?: true}, _, _} = at
       )
       when {module, name} in [{Enum, :each}, {Enum, :map}, {Enum, :flat_map}],
       do: body({:for, meta, [{:<-, meta, [item, list]}, [do: body]]}, at)

  # Gives the function what a lookup finds.
  defp body(
         {{:., dot, [Registry, :dispatch]}, meta, [registry, key, fun | _]},
         {%{each?: true}, _, _} = at
       ) do
    found = {{:., dot, [Registry, :lookup]}, meta, [registry, key]}

    case fun do
      {:fn, _, clauses} ->
        body({:case, meta, [found, [do: clauses]]}, at)

      {:&, _, [{:/, _, [{name, _, context}, 1]}]} when is_atom(name) and is_atom(context) ->
        body({name, meta, [found]}, at)

      _ ->
        body(found, at)
    end
  end

  defp body({:fn, meta, clauses}, at), do: {:fn, clean(meta), clauses(clauses, at)}

  defp body({:try, meta, [blocks]}, at), do: {:try, clean(meta), [blocks(blocks, at)]}
  defp body({:receive, meta, [blocks]}, at), do: {:receive, clean(meta), [blocks(blocks, at)]}

  defp body({:<-, meta, [pattern, value]}, at) do
    {[pattern], guards, _} = split([pattern], at)
    pattern = if guards == [], do: pattern, else: {:when, [], [pattern, guard(guards)]}
    {:<-, clean(meta), [pattern, body(value, at)]}
  end

  # A generator over a binary, whose pattern has to stay one of a binary.
  defp body({:<<>>, meta, [{:<-, arrow, [pattern, value]}]}, at) do
    pattern =
      Macro.prewalk(pattern, fn
        {name, meta, args} when is_list(meta) -> {name, clean(meta), args}
        other -> other
      end)

    {:<<>>, clean(meta), [{:<-, clean(arrow), [pattern, body(value, at)]}]}
  end

  defp body({:<<>>, meta, parts}, {copy, _, _} = at) do
    start = with [{:"::", _, [text, _]} | _] <- parts, do: text, else: (_ -> List.first(parts))

    case starts?(start, copy) do
      nil ->
        # What comes after the start can make it one that is told apart.
        start = if is_binary(start), do: start, else: ""

        held =
          for text <- copy.literals, is_binary(text), String.starts_with?(text, start), do: text

        values = [binary(meta, parts, at) | Enum.map(held, &literal(&1, copy))]

        if held == [],
          do: hd(values),
          else: Types.cases(Types.unknown(), Enum.with_index(values, &{&2, &1}))

      prefix ->
        literal(starting(prefix), copy)
    end
  end

  # A struct is a map that names it, so the checker needn't have its module.
  defp body({:%, _, [_struct, {:%{}, _, [{:|, _, _}]} = update]}, at), do: body(update, at)

  defp body({:%, _, [struct, {:%{}, meta, fields}]}, at) when is_atom(struct),
    do: body({:%{}, meta, named_struct(struct, fields)}, at)

  # The type and size of a part of a binary aren't expressions.
  defp body({:"::", meta, [part, type]}, at) do
    {:"::", clean(meta), [if(is_binary(part), do: part, else: body(part, at)), type]}
  end

  defp body({{:., _, [:erlang, op]}, meta, [left, right]}, at) when op in @booleans do
    {decided, other} = if op == :andalso, do: {false, true}, else: {true, false}
    clauses = [{decided, decided}, {other, body(right, at)}]
    made(body(left, at), clauses, meta, at)
  end

  defp body({{:., _, [:erlang, :not]}, meta, [value]}, at),
    do: made(body(value, at), [{true, false}, {false, true}], meta, at)

  # Which becomes a case once one side is known to be an atom, in label/4.
  defp body({{:., dot, [:erlang, op]}, meta, [left, right]}, at) when op in @comparisons do
    sides = Enum.map([left, right], &body(&1, at))
    {{:., dot, [:erlang, op]}, [{:writ_compare, next(at)} | clean(meta)], sides}
  end

  defp body({{:., dot, [module, name]}, meta, args}, at)
       when is_atom(module) and is_atom(name) and is_list(args) do
    args = Enum.map(args, &body(&1, at))
    {{:., dot, [module, name]}, site({module, name, length(args)}, meta, at), args}
  end

  # A call to a function of the module names it, because the copy can be of
  # code from several.
  defp body({name, meta, args}, {_, {module, _, _}, _} = at)
       when is_atom(name) and is_list(args) do
    args = Enum.map(args, &body(&1, at))

    # Whether it is one can't change without the code that calls it.
    if is_map_key(defined(module), {name, length(args)}),
      do: {{:., [], [module, name]}, site({module, name, length(args)}, meta, at), args},
      else: {name, clean(meta), args}
  end

  defp body({left, meta, right}, at) when is_list(meta),
    do: {body(left, at), clean(meta), if(is_atom(right), do: right, else: body(right, at))}

  defp body({left, right}, at), do: {body(left, at), body(right, at)}
  defp body(list, at) when is_list(list), do: Enum.map(list, &body(&1, at))

  defp body(value, {copy, _, _}) when is_binary(value) or is_number(value),
    do: literal(value, copy)

  defp body(other, _at), do: other

  defp binary(meta, parts, at),
    do: {:<<>>, clean(meta), Enum.map(parts, &if(is_binary(&1), do: &1, else: body(&1, at)))}

  # The body of a `for`, for the first item of each list.
  defp first([], body, at), do: body(body, at)

  defp first([{:<-, meta, [pattern, list]} | rest], body, at) do
    {[pattern], guards, bound} = split([pattern], at)
    rest = block(bound ++ [first(rest, body, at)], at)
    pattern = [{:|, [], [pattern, any(at)]}]

    clause =
      if guards == [], do: {pattern, rest}, else: {pattern, guard(guards), rest}

    made(body(list, at), [clause, {any(at), Types.unknown()}], meta, at)
  end

  defp first([{:=, _, _} = match | rest], body, at),
    do: block([body(match, at), first(rest, body, at)], at)

  # Read on its own: what it says of an item, such as that it's a pid, would hide which one it is.
  defp first([filter | rest], body, at),
    do: Types.aside([body(filter, at)], first(rest, body, at))

  defp site(function, meta, at), do: [writ_site: {function, next(at)}] ++ clean(meta)

  defp clauses(clauses, at) do
    for {{:->, meta, [head, body]}, index} <- Enum.with_index(clauses) do
      {patterns, guards, bound} = split(head, at)
      head = if guards == [], do: patterns, else: [{:when, [], patterns ++ [guard(guards)]}]
      {:->, [writ_id: index] ++ clean(meta), [head, block(bound ++ [body(body, at)], at)]}
    end
  end

  defp blocks(blocks, at) do
    for {key, value} <- blocks do
      if match?([{:->, _, _} | _], value),
        do: {key, clauses(value, at)},
        else: {key, body(value, at)}
    end
  end

  defp open_ended?(clauses),
    do: match?({:->, _, [[{_, _, name}], _]} when is_atom(name), List.last(clauses))

  defp statement({:=, meta, _} = match, at), do: {:writ_match, clean(meta), match(match, at)}
  defp statement(expression, at), do: body(expression, at)

  # A match that can fail makes a case of what comes after it.
  defp block([{:writ_match, meta, {pattern, value, _guards, bound}}], _at) do
    match = {:=, meta, [pattern, value]}
    if bound == [], do: match, else: {:__block__, [], bound ++ [match]}
  end

  defp block([last], _at), do: last

  defp block([{:=, meta, [pattern, value]} | rest], at),
    do: block([{:writ_match, meta, {pattern, value, [], []}} | rest], at)

  defp block([{:writ_match, meta, {pattern, value, guards, bound}} | rest], at) do
    rest = block(bound ++ rest, at)
    crash = {any(at), Types.crash(:writ_match)}

    cond do
      guards != [] -> made(value, [{pattern, guard(guards), rest}, crash], meta, at)
      variable?(pattern) -> join({:=, meta, [pattern, value]}, rest)
      true -> made(value, [{pattern, rest}, crash], meta, at)
    end
  end

  defp block([expression | rest], at), do: join(expression, block(rest, at))

  defp join(expression, {:__block__, [], rest}), do: {:__block__, [], [expression | rest]}
  defp join(expression, rest), do: {:__block__, [], [expression, rest]}

  defp variable?({name, _, context}), do: is_atom(name) and is_atom(context)
  defp variable?(_), do: false

  # `a = b = value` matches both.
  # The pattern of a match, its value, the guards that a string in the pattern became, and what
  # has to be bound before the rest.
  defp match(match, at) do
    {pattern, value} = matched(match)
    {[pattern], guards, bound} = head([pattern], [], at)
    {pattern, body(value, at), guards, bound}
  end

  defp matched({:=, meta, [left, {:=, _, _} = right]}) do
    {pattern, value} = matched(right)
    {{:=, meta, [left, pattern]}, value}
  end

  defp matched({:=, _, [pattern, value]}), do: {pattern, value}

  defp with_steps([], body, _otherwise, at), do: body(body, at)

  defp with_steps([{:<-, meta, [pattern, value]} | rest], body, otherwise, at) do
    {[pattern], guards, bound} = split([pattern], at)
    rest = block(bound ++ [with_steps(rest, body, otherwise, at)], at)
    other = {:writ, [version: next(at)], nil}

    otherwise =
      case otherwise do
        nil ->
          other

        {clauses, at_else} ->
          {:case, meta, args} = body({:case, at_else, [other, [do: clauses]]}, at)
          {:case, Keyword.delete(meta, :writ_case), args}
      end

    cond do
      variable?(pattern) and guards == [] ->
        join({:=, meta, [pattern, body(value, at)]}, rest)

      guards == [] ->
        made(body(value, at), [{pattern, rest}, {other, otherwise}], meta, at)

      true ->
        made(body(value, at), [{pattern, guard(guards), rest}, {other, otherwise}], meta, at)
    end
  end

  defp with_steps([step | rest], body, otherwise, at),
    do: block([body(step, at), with_steps(rest, body, otherwise, at)], at)

  ## Heads

  defp split([{:when, _, args}], at) do
    {patterns, [guard]} = Enum.split(args, -1)
    head(patterns, flatten(guard), at)
  end

  defp split(patterns, at), do: head(patterns, [], at)

  defp flatten({:when, _, [left, right]}), do: [left | flatten(right)]
  defp flatten(guard), do: [guard]

  # Patterns and guards, and what has to be bound before the body.
  defp head(patterns, guards, {copy, _, _} = at) do
    {patterns, {seen, parts}} = Macro.prewalk(patterns, {%{}, []}, &pattern(&1, &2, at))

    patterns =
      Macro.postwalk(patterns, fn
        {:writ_pin, meta, [name, at, context]} -> {:^, meta, [{name, at, context}]}
        other -> other
      end)

    again = for {key, count} <- seen, count > 1, do: key
    bound = for {_, vars, _} <- parts, var <- vars, do: var
    hidden = for {name, meta, _} <- bound, do: {name, meta[:version]}

    guards =
      for guard <- guards do
        guard = Macro.prewalk(guard, &in_guard(&1, copy))
        {_, unknown?} = Macro.prewalk(guard, false, &{&1, &2 or named(&1) in hidden})
        # Nothing is known of a part of a string.
        var = with [{var, _, _} | _] <- parts, do: var
        if unknown?, do: Types.remote(:erlang, :<, [var, var]), else: guard
      end

    # A value that the server's state holds is taken not to be a message's name.
    extra =
      for({name, version} <- again, do: no_name({name, [version: version], nil})) ++
        for {var, _, prefix} <- parts, do: starts(var, prefix, copy)

    guards =
      cond do
        extra == [] -> guards
        guards == [] -> [all(extra)]
        true -> Enum.map(guards, &all([&1 | extra]))
      end

    {patterns, guards, for(var <- bound, do: {:=, [], [var, Types.unknown()]})}
  end

  defp named({name, meta, context})
       when is_atom(name) and name != :_ and is_list(meta) and is_atom(context),
       do: {name, meta[:version]}

  defp named(_), do: nil

  defp all(guards), do: Enum.reduce(guards, &Types.remote(:erlang, :andalso, [&2, &1]))

  # Not an atom other than true and false.
  defp no_name(var) do
    not_atom = Types.remote(:erlang, :not, [Types.guard(:atom, var)])
    Types.remote(:erlang, :orelse, [not_atom, Types.guard(:boolean, var)])
  end

  defp pattern({:<<>>, meta, segments}, {seen, parts}, {%{literals: [_ | _]}, _, _} = at) do
    var = {:writ, [version: next(at)] ++ Keyword.take(meta, [:line]), nil}
    prefix = prefix(segments)

    vars =
      for {:"::", _, [{name, _, context} = var, _]} <- segments,
          is_atom(name) and is_atom(context) and name != :_,
          do: var

    {var, {seen, [{var, vars, prefix} | parts]}}
  end

  defp pattern({:%, _, [struct, {:%{}, meta, fields}]}, acc, _at) when is_atom(struct),
    do: {{:%{}, clean(meta), named_struct(struct, fields)}, acc}

  # Keeps a pinned variable from counting as one that the pattern binds.
  defp pattern({:^, meta, [{name, at, context}]}, acc, _at),
    do: {{:writ_pin, clean(meta), [name, clean(at), context]}, acc}

  defp pattern({:_, meta, context}, acc, _at) when is_atom(context),
    do: {{:_, clean(meta), context}, acc}

  # With `same?`, a value that has to be the one that the state holds is. The words in `<<>>`,
  # such as `binary`, look like variables but have no version.
  defp pattern({name, [_ | _] = meta, context} = var, acc, {copy, _, _})
       when is_atom(name) and is_atom(context) do
    if meta[:version], do: bind(var, acc, copy), else: {var, acc}
  end

  defp pattern({name, meta, args}, acc, _at) when is_list(meta),
    do: {{name, clean(meta), args}, acc}

  defp pattern(value, acc, {copy, _, _}) when is_binary(value) or is_number(value),
    do: {literal(value, copy), acc}

  defp pattern(other, acc, _at), do: {other, acc}

  # Only `"text" <> rest` is decided by how a string starts. Of others, the text that they start
  # with can only rule strings out.
  defp prefix([first | rest]) do
    text =
      case first do
        text when is_binary(text) -> text
        {:"::", _, [text, {:binary, _, _}]} when is_binary(text) -> text
        _ -> nil
      end

    case rest do
      [{:"::", _, [{_, _, _}, {:binary, _, context}]}] when text != nil and is_atom(context) ->
        {text, true}

      _ ->
        {text || "", false}
    end
  end

  defp prefix([]), do: {"", false}

  defp named_struct(struct, fields),
    do: [{:__struct__, struct} | Keyword.delete(fields, :__struct__)]

  defp bind({name, meta, context}, {seen, parts}, copy) do
    key = {name, meta[:version]}
    again? = copy.same? and is_map_key(seen, key)
    seen = Map.update(seen, key, 1, &(&1 + 1))
    taken = {:_, [version: -1_000_000 - meta[:version]], nil}
    {if(again?, do: taken, else: {name, clean(meta), context}), {seen, parts}}
  end

  @tells [is_binary: :string, is_integer: :integer, is_float: :float, is_number: :number]

  defp in_guard({{:., dot, [:erlang, test]}, meta, [value]}, %{literals: [_ | _]} = copy)
       when is_map_key(%{is_binary: 1, is_integer: 1, is_float: 1, is_number: 1}, test) do
    call = {{:., dot, [:erlang, test]}, [writ_done: true] ++ clean(meta), [value]}

    if meta[:writ_done],
      do: call,
      else: known(call, value, Enum.filter(copy.literals, &Types.type?(@tells[test], &1)), copy)
  end

  # The atoms that stand for strings and numbers aren't atoms in the code.
  defp in_guard({{:., dot, [:erlang, :is_atom]}, meta, [value]}, %{literals: [_ | _]} = copy) do
    call = {{:., dot, [:erlang, :is_atom]}, [writ_done: true] ++ clean(meta), [value]}

    if meta[:writ_done] do
      call
    else
      for literal <- copy.literals, reduce: call do
        guard ->
          other = Types.remote(:erlang, :"=/=", [value, literal(literal, copy)])
          Types.remote(:erlang, :andalso, [guard, other])
      end
    end
  end

  defp in_guard({name, meta, args}, _copy) when is_list(meta), do: {name, clean(meta), args}

  defp in_guard(value, copy) when is_binary(value) or is_number(value),
    do: literal(value, copy)

  defp in_guard(other, _copy), do: other

  defp known(call, value, literals, copy) do
    Enum.reduce(literals, call, fn literal, guard ->
      same = Types.remote(:erlang, :"=:=", [value, literal(literal, copy)])
      Types.remote(:erlang, :orelse, [guard, same])
    end)
  end

  defp starts(var, {prefix, decided?}, copy) do
    binary = {{:., [], [:erlang, :is_binary]}, [writ_done: true], [var]}
    # What stands for all strings that start like this can start like the longer prefix too.
    open = for text <- copy.prefixes, String.starts_with?(prefix, text), do: starting(text)

    starting =
      for text <- copy.literals,
          is_binary(text),
          String.starts_with?(text, prefix) or text in open,
          do: text

    guard = known(binary, var, starting, copy)

    if decided? and not Enum.any?(starting, &(&1 in open and not String.starts_with?(&1, prefix))),
      do: guard,
      else: all([guard, Types.remote(:erlang, :<, [var, var])])
  end

  @doc "What stands for a string or number that is told apart from others."
  def literal(value, copy) do
    cond do
      value in copy.literals -> :"writ literal #{inspect(value)}"
      prefix = starts?(value, copy) -> literal(starting(prefix), copy)
      true -> value
    end
  end

  defp starts?(value, copy) do
    if is_binary(value), do: Enum.find(copy.prefixes, &String.starts_with?(value, &1))
  end

  @doc "What stands for a string that starts like this, whatever comes next."
  def starting(prefix), do: prefix <> "…"

  @doc "What stands for those of a type."
  def literals_of(type, copy),
    do: for(value <- copy.literals, Types.type?(type, value), do: literal(value, copy))

  @doc "The string or number that an atom in a copy stands for, or the value itself."
  def original(value, copy), do: Enum.find(copy.literals, value, &(literal(&1, copy) == value))
end
