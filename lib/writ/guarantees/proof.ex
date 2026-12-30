if Code.ensure_loaded?(Lynx.Case) do
  defmodule Writ.Guarantees.Proof do
    @moduledoc false

    # Turns a guarantee about integers into a Lynx law, for every integer at once. The proof is
    # always the same recipe: open up the functions, take each branch, and leave the arithmetic
    # to Lean. When that isn't enough, the row is sampled instead, so a failure here only means
    # that Lean couldn't tell.

    alias Writ.{Beams, Guarantees}

    # Arguments that aren't integers get a law for each of their values, up to this many.
    @laws 24

    @doc "Whether a proof can be tried: :ok or {:error, reason}."
    def fits(row) do
      {integers, others} = split(row)

      cond do
        integers == [] ->
          {:error, "no argument is an integer"}

        match?(count when count == :infinite or count > @laws, Guarantees.Check.count(others)) ->
          {:error, "too many values besides the integers"}

        Enum.any?(row.always, &(not stated?(&1))) ->
          {:error, "Writ has no proof for this kind of statement"}

        true ->
          :ok
      end
    end

    defp split(row), do: Enum.split_with(row.domains, &match?({_, {:integer, _, _}}, &1))

    defp stated?({:raises, _}), do: false
    defp stated?({:type, type}), do: type in [:integer, :boolean]
    defp stated?(statement), do: not Enum.any?(Guarantees.parts(statement), &Guarantees.any?/1)

    @doc "Proves the row. Returns :ok, or {:error, reason} when Lean couldn't."
    def prove(row, module, owner) do
      with {:ok, functions} <- functions(row, module) do
        {:ok, _} = Application.ensure_all_started(:lynx)
        name = Module.concat(owner, "Line#{row.line}")

        try do
          # Elixir's type checker would tell that a guarantee always holds, as a warning.
          {[{^name, _}], _warnings} =
            Code.with_diagnostics(fn ->
              Code.compile_quoted(law(name, row, module, functions), row.source)
            end)

          [test] = for %{name: test} <- name.__ex_unit__().tests, do: test
          apply(name, test, [%{}])
          :ok
        rescue
          error in [CompileError, ArgumentError, RuntimeError, ExUnit.AssertionError] ->
            {:error, reason(Exception.message(error))}

          error in ExUnit.MultiError ->
            {:error, reason(Exception.message(error))}
        after
          :code.purge(name)
          :code.delete(name)
        end
      end
    end

    defp reason(message) do
      if System.get_env("LYNX_DEBUG", "") != "", do: IO.puts(message)

      cond do
        message =~ "unsupported" or message =~ "cyclic module call" ->
          line = message |> String.split("\n") |> Enum.find(&(&1 =~ ~r/unsupported|cyclic/))
          "Lynx can't translate it: #{line |> String.trim() |> String.slice(0, 160)}"

        message =~ "compiled in memory" ->
          "Lynx can only read modules that are compiled to a file"

        true ->
          "Lean couldn't prove it"
      end
    end

    # What the proof opens up: the functions that the row can reach, outside Elixir and OTP.
    defp functions(row, module) do
      calls =
        [row.call | Enum.flat_map(row.always, &Guarantees.parts/1)]
        |> Enum.flat_map(&Guarantees.calls/1)
        |> Enum.map(fn {other, name, arity} -> {other || module, name, arity} end)

      reach(calls, [], [])
    end

    defp reach([], _above, seen), do: {:ok, seen}

    defp reach([{module, name, arity} = call | rest], above, seen) do
      cond do
        call in above ->
          {:error, "#{Exception.format_mfa(module, name, arity)} calls itself"}

        Beams.stdlib?(module) ->
          reach(rest, above, seen)

        true ->
          with {:ok, below} <- reach(called(call), [call | above], seen),
               do: reach(rest, above, Enum.uniq([call | below]))
      end
    end

    defp called({module, name, arity}) do
      with %{} = definitions <- Beams.loaded(module),
           {_, _, clauses} <- definitions[{name, arity}] do
        {_, calls} =
          Macro.prewalk(for({_, _, _, body} <- clauses, do: body), [], fn
            {{:., _, [other, name]}, _, args} = ast, calls
            when is_atom(other) and is_atom(name) and is_list(args) ->
              {ast, [{other, name, length(args)} | calls]}

            {name, _, args} = ast, calls when is_atom(name) and is_list(args) ->
              call = {name, length(args)}

              calls =
                if is_map_key(definitions, call),
                  do: [{module, name, length(args)} | calls],
                  else: calls

              {ast, calls}

            ast, calls ->
              {ast, calls}
          end)

        Enum.uniq(calls)
      else
        _ -> []
      end
    end

    defp law(name, row, module, functions) do
      {integers, others} = split(row)
      vars = for {name, _} <- integers, do: {name, [], nil}

      requires =
        and_all(
          for {name, {:integer, low, high}} <- integers do
            var = {name, [], nil}

            limits = [
              low && quote(do: unquote(var) >= unquote(low)),
              high && quote(do: unquote(var) <= unquote(high))
            ]

            and_all([quote(do: is_integer(unquote(var))) | Enum.reject(limits, &is_nil/1)])
          end
        )

      laws =
        for {values, index} <- others |> Guarantees.Check.every() |> Enum.with_index() do
          law = :"holds_#{index}"
          fill = &(&1 |> Guarantees.quoted(module) |> fill(values))
          result = fill.(row.call)
          ensures = and_all(Enum.map(row.always, &ensures(&1, result, fill)))

          quote do
            law(unquote(law)(unquote_splicing(vars)),
              requires: unquote(requires),
              ensures: unquote(ensures),
              proof: %Lynx.Lean{
                source: unquote(proof(law, Keyword.keys(integers), functions)),
                file: unquote(row.source),
                indentation: 0,
                span: unquote(row.line)
              }
            )
          end
        end

      quote do
        defmodule unquote(name) do
          @moduledoc false
          use ExUnit.Case, register: false
          use Lynx.Case

          # The recipe names more than a proof needs.
          laws "guarantee", options: ["linter.unusedSimpArgs": false] do
            (unquote_splicing(laws))
          end
        end
      end
    end

    defp and_all(parts), do: Enum.reduce(parts, &quote(do: unquote(&2) and unquote(&1)))

    defp fill(ast, values) do
      Macro.prewalk(ast, fn
        {name, _, nil} = var when is_atom(name) ->
          case Keyword.fetch(values, name) do
            {:ok, value} -> Macro.escape(value)
            :error -> var
          end

        other ->
          other
      end)
    end

    defp ensures({:between, low, high}, result, fill) do
      limits =
        for {limit, compare} <- [{low, :>=}, {high, :<=}], limit != nil do
          filled = fill.(limit)
          holds = {compare, [context: __MODULE__, imports: [{2, Kernel}]], [result, filled]}

          # Every integer is less than nil. Only what a function returns can be something else.
          if match?({:call, _, _, _}, limit),
            do: quote(do: is_integer(unquote(filled)) and unquote(holds)),
            else: holds
        end

      and_all([quote(do: is_integer(unquote(result))) | limits])
    end

    defp ensures({:is, expression}, result, fill),
      do: quote(do: unquote(result) === unquote(fill.(expression)))

    defp ensures({:never, expression}, result, fill),
      do: quote(do: unquote(result) !== unquote(fill.(expression)))

    defp ensures({:one_of, expressions}, result, fill) do
      expressions
      |> Enum.map(&quote(do: unquote(result) === unquote(fill.(&1))))
      |> Enum.reduce(&quote(do: unquote(&2) or unquote(&1)))
    end

    defp ensures({:type, :integer}, result, _fill), do: quote(do: is_integer(unquote(result)))
    defp ensures({:type, :boolean}, result, _fill), do: quote(do: is_boolean(unquote(result)))
    # A law only holds when what it calls returns.
    defp ensures(:returns, result, _fill), do: quote(do: unquote(result) === unquote(result))

    defp proof(law, [first | names], functions) do
      arity = length(names) + 1

      # Lynx leaves these closed otherwise.
      operators =
        for name <- ~w(== =:= =/= /= div rem), do: ", Erlang.erlang.«#{name}/2»"

      opened =
        for {module, name, arity} <- functions,
            do: ", #{lean(module)}.«#{name}/#{arity}»"

      """
      cases #{first} <;> simp [«#{law}:requires/#{arity}»] at requires
      #{for name <- names, do: "cases #{name} <;> simp at requires\n"}
      simp [«#{law}:ensures/#{arity}»#{opened}#{operators}]
      try repeat' split
      all_goals (try simp_all)
      all_goals (try omega)
      all_goals (try grind)
      """
    end

    defp lean(module) do
      case Atom.to_string(module) do
        "Elixir." <> _ = name -> name
        name -> "Erlang." <> name
      end
    end
  end
end
