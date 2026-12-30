defmodule Writ.Types do
  @moduledoc false

  # Asks Elixir's type checker questions about code.
  #
  # A question is a `case` written into a copy of the code: does this value
  # match these patterns? The type checker already reports a clause that can
  # never match, and a clause that the ones before it leave nothing for. So
  # its warnings on that case are the answer:
  #
  #   * :no when none of the patterns can match
  #   * :yes when they take every value it can be
  #   * :maybe otherwise
  #
  # The same warnings show which of the code's own clauses can't run for the
  # values in question. They're removed, which can settle more of the rest.
  #
  # This is the only module that knows Elixir's checker, which has no public
  # API. start!/0 asks it questions with known answers first, so a version
  # that works differently stops here instead of giving wrong answers.

  @elixir_only "Writ reads code with the type checker of Elixir 1.20, and this version of Elixir (#{System.version()}) answers differently"

  @doc "A checker to ask with. It keeps what it reads of other modules, so use one for many questions."
  def start! do
    unless Code.ensure_loaded?(Module.Types) and
             function_exported?(Module.Types, :warnings, 6) and
             Code.ensure_loaded?(Module.ParallelChecker) and
             function_exported?(Module.ParallelChecker, :start_link, 1),
           do: raise(@elixir_only)

    {:ok, checker} = Module.ParallelChecker.start_link([])
    unless known?(checker) and :writ_unknown in read(checker), do: raise(@elixir_only)
    checker
  end

  def stop(checker), do: Module.ParallelChecker.stop(checker)

  def with_checker(fun) do
    checker = start!()

    try do
      fun.(checker)
    after
      stop(checker)
    end
  end

  # The modules whose types the checker has looked for. It also lists those of Elixir, before it
  # has read them.
  defp read({_pid, table}) do
    for {module, how} when is_atom(module) and how != :uncached <- :ets.tab2list(table),
        do: module
  end

  # The ones without a certain answer matter most: a checker that says yes to them would make
  # Writ accept what isn't handled.
  defp known?(checker) do
    item = var()

    questions = [
      {:yes, {:ok, unknown()}, {:ok, any()}, nil},
      {:no, {:ok, unknown()}, {:error, any()}, nil},
      {:maybe, unknown(), {:ok, any()}, nil},
      {:yes, value(:integer), item, guard(:integer, item)},
      {:yes, value(:integer), item, guard(:number, item)},
      {:no, value(:integer), item, guard(:atom, item)},
      {:maybe, value(:integer), item, remote(:erlang, :>, [item, 0])},
      {:maybe, value(:integer), 1, nil},
      {:maybe, value(:string), "one", nil},
      {:maybe, value(:list), [{:|, [], [any(), any()]}], nil},
      {:maybe, value(:list), [], nil},
      {:maybe, value(:atom), :one, nil},
      {:maybe, value(:map), {:%{}, [], [one: any()]}, nil},
      {:maybe, unknown(), item, remote(:erlang, :<, [item, item])}
    ]

    asked =
      for {{_, subject, pattern, guard}, index} <- Enum.with_index(questions),
          do: ask(subject, [if(guard, do: {:guarded, pattern, guard}, else: pattern)], index)

    expected = for {{answer, _, _, _}, index} <- Enum.with_index(questions), do: {index, answer}

    case settle(aside(asked, :ok), checker) do
      {:ok, _, answers, _} -> Enum.all?(expected, fn {id, answer} -> answers[id] == answer end)
      _ -> false
    end
  end

  @doc "An expression that could be anything."
  def unknown, do: {{:., [], [:writ_unknown, :value]}, [], []}

  @types [
    pid: :is_pid,
    reference: :is_reference,
    boolean: :is_boolean,
    integer: :is_integer,
    float: :is_float,
    number: :is_number,
    string: :is_binary,
    atom: :is_atom,
    list: :is_list,
    map: :is_map
  ]

  @doc "The words for types that a protocol can use, such as `pid`."
  def types, do: Keyword.keys(@types)

  @doc "The guard that tells a type, applied to an expression."
  def guard(type, expression), do: remote(:erlang, Keyword.fetch!(@types, type), [expression])

  @doc "Whether a value has a type."
  def type?(type, value), do: apply(:erlang, Keyword.fetch!(@types, type), [value])

  @doc "An expression of a type."
  def value(type), do: narrow(&guard(type, &1))

  @doc "An expression that is anything but the given literals."
  def other(literals) do
    narrow(fn var ->
      literals
      |> Enum.map(&remote(:erlang, :"=/=", [var, &1]))
      |> Enum.reduce(&remote(:erlang, :andalso, [&2, &1]))
    end)
  end

  defp narrow(guard) do
    var = var()
    cases(unknown(), [{var, guard.(var), var}])
  end

  @doc "An expression that never returns."
  def crash(why), do: remote(:erlang, :error, [why])

  def remote(module, function, args), do: {{:., [], [module, function]}, [], args}

  @doc "A variable of its own, and a pattern that takes anything."
  def var(name \\ :writ), do: {name, [version: unique()], nil}
  def any, do: var(:_)

  # Negative, so that none is the same as one that the compiler gave.
  defp unique, do: -System.unique_integer([:positive])

  @doc "`case subject do clauses end`, with clauses as `{pattern, body}` or `{pattern, guard, body}`."
  def cases(subject, clauses, meta \\ []) do
    clauses =
      for clause <- clauses do
        case clause do
          {pattern, body} -> {:->, meta, [[pattern], body]}
          {pattern, nil, body} -> {:->, meta, [[pattern], body]}
          {pattern, guard, body} -> {:->, meta, [[{:when, [], [pattern, guard]}], body]}
        end
      end

    {:case, Keyword.put(meta, :version, unique()), [subject, [do: clauses]]}
  end

  @doc "Asks whether `subject` matches one of `patterns`, each with a guard or without: `{pattern, guard}`."
  def ask(subject, patterns, id) do
    var = var()

    hits =
      for pattern <- patterns do
        case pattern do
          {:guarded, pattern, guard} -> {pattern, guard, true}
          pattern -> {pattern, true}
        end
      end

    {:case, meta, args} = cases(var, hits ++ [{any(), false}])
    {:__block__, [], [{:=, [], [var, subject]}, {:case, [{:writ_ask, id} | meta], args}]}
  end

  @doc "Asks several things about a value, as `{id, patterns}`, and gives the value."
  def ask_all(value, questions) do
    var = var()
    asks = for {id, patterns} <- questions, do: ask(var, patterns, id)
    {:__block__, [], [{:=, [], [var, value]}, aside(asks, var)]}
  end

  @doc """
  Code to check next to an expression, without changing what it's worth.

  A question that is answered with :no keeps the checker from saying anything about what comes
  after it, though not about another branch. So each gets its own. Code after the expression
  isn't in a branch of its own, and can't be asked about in the same run.
  """
  def aside(asides, expression) do
    asides = for {aside, index} <- Enum.with_index(asides), do: {index, aside}
    cases(unknown(), asides ++ [{any(), expression}])
  end

  @doc """
  The types of the values that were asked about in code from settle/3, by question, for those
  whose answer isn't :maybe.
  """
  def types(ast, checker) do
    with {:ok, warnings} <- check(ast, checker) do
      for {_, _, id, type} <- warnings, id != nil, into: %{}, do: {id, describe(type)}
    else
      :error -> %{}
    end
  end

  defp describe(type) do
    text = type |> Module.Types.Descr.to_quoted_string() |> String.replace(~r/\s+/, " ")
    text = text |> String.replace("{ ", "{") |> String.replace(" }", "}")

    # Every type that was inferred is a dynamic one.
    case Regex.run(~r/\Adynamic\((.*)\)\z/, text) do
      [_, text] -> String.trim(text)
      nil -> text
    end
  end

  @doc """
  Removes the clauses that can't run and answers the questions in what is left, as
  `{:ok, ast, answers, removed}`. A question in code that can't run has no answer. Gives `:error`
  when the checker can't read the code.

  `expand` can open up more of the code once some of it is gone. It returns `{:expanded, ast}` or
  `:done`.
  """
  def settle(ast, checker, expand \\ fn _ -> :done end) do
    settle(ast, checker, expand, [], true)
  end

  # Code that wasn't there before is `new?`.
  defp settle(ast, checker, expand, removed, new?) do
    checked = check(ast, checker)
    if new?, do: note(ast, checker)

    with {:ok, warnings} <- checked do
      {never, spare} = Enum.split_with(warnings, &(elem(&1, 0) == :never))
      never = MapSet.new(never, &elem(&1, 1))
      spare = MapSet.new(spare, &elem(&1, 1))

      with {^ast, []} <- prune(ast, MapSet.union(never, spare)),
           :done <- expand.(ast) do
        {:ok, ast, answers(ast, never, spare), removed}
      else
        {:expanded, ast} -> settle(ast, checker, expand, removed, true)
        {pruned, more} -> settle(pruned, checker, expand, more ++ removed, false)
      end
    end
  end

  # What the checker reads of other modules is the type of each function that is called there.
  # Which module it is doesn't always show, but then it's one that the checker has read by now.
  defp note(ast, {_, table} = checker) do
    {_, {called, unsure}} =
      Macro.prewalk(ast, {%{}, %{}}, fn
        {{:., _, [:erlang, :apply]}, _, [_, _, _]} = ast, {called, unsure} ->
          {ast, {called, Map.put(unsure, :any, true)}}

        {{:., _, [module, name]}, _, args} = ast, {called, unsure}
        when is_atom(name) and is_list(args) ->
          if is_atom(module),
            do: {ast, {Map.put(called, {module, name, length(args)}, true), unsure}},
            else: {ast, {called, Map.put(unsure, {name, length(args)}, true)}}

        # &Module.name/1
        {:/, _, [{{:., _, [module, name]}, _, _}, arity]} = ast, {called, unsure}
        when is_atom(module) and is_atom(name) and is_integer(arity) ->
          {ast, {Map.put(called, {module, name, arity}, true), unsure}}

        {:%, _, [struct, _]} = ast, acc when is_atom(struct) ->
          Writ.Cache.note({:code, {struct, :__struct__, 0}})
          {ast, acc}

        ast, acc ->
          {ast, acc}
      end)

    for {{module, _, _} = function, _} <- called, theirs?(module), do: note(function)

    if unsure != %{} do
      for module <- read(checker), theirs?(module) do
        if unsure[:any],
          do: note({module, :*, 0}),
          else:
            for(
              {{name, arity} = function, _} <- unsure,
              :ets.member(table, {module, function}),
              do: note({module, name, arity})
            )
      end
    end
  end

  defp note(function), do: Writ.Cache.note({:types, function})

  # Those of Elixir and OTP don't change.
  defp theirs?(module),
    do: module not in [:writ_unknown, :erlang] and not Writ.Beams.stdlib?(module)

  # A clause is known by its case, which has a version, and its head.
  defp check(ast, checker) do
    ast = Macro.postwalk(ast, &readable/1)
    definition = {{:writ_probe, 0}, :def, [line: 1], [{[line: 1], [], [], ast}]}

    warnings =
      Module.Types.warnings(Writ.Probe, "nofile", [], [definition], :all, checker)

    {:ok,
     Enum.flat_map(warnings, fn
       {Module.Types.Pattern, {:redundant, {{:case, meta, _, type}, head}, _, _, _, _}, _} ->
         [{:spare, {meta[:version], head}, meta[:writ_ask], type}]

       {Module.Types.Pattern, {:badpattern, _, _, {{:case, meta, _, type}, head}, _}, _} ->
         [{:never, {meta[:version], head}, meta[:writ_ask], type}]

       _ ->
         []
     end)}
  rescue
    # The checker raises on code that it didn't expect, such as a struct that isn't there.
    RuntimeError -> :error
  end

  # The checker says nothing about a case on a literal, but does on one in a block.
  defp readable({:case, meta, [subject, clauses]} = ast) do
    if Macro.quoted_literal?(subject),
      do: {:case, meta, [{:__block__, [], [subject]}, clauses]},
      else: ast
  end

  # Something that can't match in the body of a `try` keeps the checker from saying anything about
  # its other blocks. As branches of a case they're read apart.
  defp readable({:try, _, [blocks]}) do
    body =
      if blocks[:else],
        do: {:case, [version: unique()], [blocks[:do], [do: blocks[:else]]]},
        else: blocks[:do]

    rescued =
      for {:->, _, [[head], body]} <- blocks[:rescue] || [] do
        var = with {:in, _, [var, _]} <- head, do: var

        if match?({_, _, context} when is_atom(context), var),
          do: {:__block__, [], [{:=, [], [var, unknown()]}, body]},
          else: body
      end

    caught =
      for {:->, _, [head, body]} <- blocks[:catch] || [] do
        {pattern, guard} =
          case head do
            [{:when, _, args}] -> {Enum.take(args, 2), List.last(args)}
            args -> {args, nil}
          end

        cases({:{}, [], [unknown(), unknown()]}, [{{:{}, [], pattern}, guard, body}])
      end

    all = Enum.with_index([body | rescued ++ caught], fn body, index -> {index, body} end)
    result = var()

    {:__block__, [],
     [{:=, [], [result, cases(unknown(), all)]}] ++ List.wrap(blocks[:after]) ++ [result]}
  end

  defp readable(ast), do: ast

  defp prune(ast, gone) do
    Macro.prewalk(ast, [], fn
      {:case, meta, [subject, [do: clauses]]} = ast, removed ->
        with false <- Keyword.has_key?(meta, :writ_ask),
             # When there's no value at all, the checker says that of this clause as well.
             false <- match?([{:->, [writ_nothing: true], _}], clauses),
             {[_ | _] = drop, kept} <-
               Enum.split_with(clauses, fn {:->, _, [head, _]} ->
                 {meta[:version], head} in gone
               end) do
          # What nothing gets through never returns.
          kept =
            if kept == [],
              do: [{:->, [writ_nothing: true], [[any()], crash(:writ_nothing)]}],
              else: kept

          drop = for {:->, at, [head, _]} <- drop, do: {meta[:version], head, at}
          {{:case, meta, [subject, [do: kept]]}, drop ++ removed}
        else
          _ -> {ast, removed}
        end

      ast, removed ->
        {ast, removed}
    end)
  end

  defp answers(ast, never, spare) do
    {_, answers} =
      Macro.prewalk(ast, %{}, fn
        {:case, meta, [_, [do: clauses]]} = ast, answers ->
          case Keyword.fetch(meta, :writ_ask) do
            {:ok, id} ->
              heads = for {:->, _, [head, _]} <- clauses, do: {meta[:version], head}
              {hits, [rest]} = Enum.split(heads, -1)

              answer =
                cond do
                  rest in spare -> :yes
                  Enum.all?(hits, &(&1 in never)) -> :no
                  true -> :maybe
                end

              {ast, Map.put(answers, id, answer)}

            :error ->
              {ast, answers}
          end

        ast, answers ->
          {ast, answers}
      end)

    answers
  end
end
