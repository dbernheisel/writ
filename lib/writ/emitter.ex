defmodule Writ.Emitter do
  @moduledoc false

  alias Writ.{Answers, ClauseCheck, Contract, Policy, Schema}

  def ast(%Policy{} = policy) do
    cases = Enum.to_list(Policy.cases(policy))
    fields = policy.contract.fields
    decisions = policy.contract.decisions
    schema = policy.schema

    # Dates as {year, month, day} compare in the right order.
    cuts = Enum.map(policy.cuts, &(&1 |> Date.from_gregorian_days() |> Date.to_erl()))
    bands = Enum.with_index(cuts) ++ [{:last, length(cuts)}]

    keys =
      for {decision, _} <- decisions,
          facts <- Schema.contexts(fields),
          {_, band} <- bands,
          do: Policy.key(decision, Schema.key(fields, facts), band)

    returned = returned(decisions, cases)
    statuses = for {decision, all} <- returned, do: {decision, all -- [:decided]}

    values = values(cases)

    interface =
      interface(fields, decisions, schema, policy.date_field) ++
        answers(fields, decisions, returned, values, schema, policy.date_field)

    # Few results are distinct, so each is written once with the cases it answers.
    outcomes =
      cases
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.sort_by(fn {_result, keys} -> hd(keys) end)

    date_bands = Enum.map(bands, &band_clause/1)
    clauses = Enum.map(cases, &resolver_clause/1)

    quote do
      Module.register_attribute(__MODULE__, :writ_seen_resolvers, accumulate: true)
      Module.register_attribute(__MODULE__, :writ_seen_bands, accumulate: true)
      @writ_required_resolvers unquote(Macro.escape(keys))
      @writ_required_bands unquote(Macro.escape(bands))
      @writ_required_outcomes unquote(Macro.escape(outcomes))
      require unquote(Answers)
      @on_definition {unquote(ClauseCheck), :on_definition}
      @before_compile unquote(ClauseCheck)

      @doc "The revision of the compiled policy."
      @spec revision() :: String.t()
      def revision, do: unquote(policy.revision)

      @doc false
      def __writ_decisions__, do: unquote(Macro.escape(decisions))

      @doc false
      def __writ_statuses__, do: unquote(statuses)

      unquote_splicing(interface)

      unquote_splicing(date_bands)
      unquote_splicing(clauses)

      # What Writ.Callers checks callers against. A definition after this point
      # replaces a generated function.
      Module.register_attribute(__MODULE__, :writ_outcomes, persist: true)

      @writ_outcomes unquote(
                       Macro.escape(outcomes(decisions, returned, values, policy.date_field))
                     )
    end
  end

  # The statuses that each decision can really return.
  defp returned(decisions, cases) do
    seen = MapSet.new(cases, fn {_, result} -> {result.decision, result.status} end)

    for {decision, _} <- decisions do
      {decision, Enum.filter([:decided, :uncovered, :not_applicable], &({decision, &1} in seen))}
    end
  end

  # The distinct values each decision really returns.
  defp values(cases) do
    for({_, %{status: :decided} = result} <- cases, do: result)
    |> Enum.group_by(& &1.decision, & &1.value)
    |> Map.new(fn {decision, values} -> {decision, Enum.uniq(values)} end)
  end

  # Everything that each generated answer function can return. {:writ_any, type}
  # stands for values that are too many to list.
  defp outcomes(decisions, returned, values, date_field) do
    for {decision, _} <- decisions,
        name = Answers.name(decision, returned[decision] -- [:decided]),
        arity <- if(date_field, do: [1, 2], else: [2]),
        into: %{} do
      others = returned[decision] -- [:decided]
      values = listed(values[decision] || [])
      decided = if others == [], do: values, else: Enum.map(values, &{:ok, &1})
      {{name, arity}, decided ++ others}
    end
  end

  defp listed(values) do
    cond do
      Enum.all?(values, &is_atom/1) -> values
      Enum.all?(values, &is_integer/1) -> [{:writ_any, :integer}]
      Enum.all?(values, &is_binary/1) -> [{:writ_any, :binary}]
      Enum.all?(values, &is_list/1) -> [{:writ_any, :list}]
      true -> [{:writ_any, :any}]
    end
  end

  defp typespecs(decisions, schema, fields, date_field) do
    pattern = struct_ast(schema, Schema.type_pairs(fields, date_field))

    for {decision, definition} <- decisions do
      output = Contract.output_ast(definition)

      if date_field do
        quote do
          @spec decide(unquote(decision), unquote(pattern)) ::
                  {:ok, Writ.Result.t(unquote(output))}
        end
      else
        quote do
          @spec decide(unquote(decision), unquote(pattern), Date.t()) ::
                  {:ok, Writ.Result.t(unquote(output))}
        end
      end
    end
  end

  defp interface(fields, decisions, schema, date_field) do
    valid = valid(fields)
    members = valid.members
    pattern = struct_ast(schema, members)
    declared_decisions = Keyword.keys(decisions)
    guard = quote(do: decision in unquote(declared_decisions) and unquote(valid.guard))
    typespecs = typespecs(decisions, schema, fields, nil)
    fields_tuple = {:{}, [], Keyword.values(members)}

    explicit =
      quote do
        @doc "Evaluates typed facts against the compiled policy at the supplied date."
        unquote_splicing(typespecs)

        def decide(decision, unquote(pattern), unquote(valid.date)) when unquote(guard) do
          {:ok, writ_resolve({decision, unquote(fields_tuple), writ_band(unquote(valid.day))})}
        end

        @doc "Validates dynamic facts and an effective date before evaluating the compiled policy."
        @spec decide_checked(term(), term(), term()) ::
                {:ok, Writ.Result.t()} | {:error, :invalid_facts | :unknown_decision}
        def decide_checked(decision, facts, effective_date) do
          with true <- decision in unquote(declared_decisions),
               {:ok, {valid, _}} <-
                 Writ.Schema.normalize(unquote(schema), unquote(fields), facts, effective_date) do
            decide(decision, valid, effective_date)
          else
            false -> {:error, :unknown_decision}
            {:error, :invalid_facts} = error -> error
          end
        end
      end

    if date_field do
      day = quote(do: unquote(valid.date) = effective_date)
      dated = struct_ast(schema, members ++ [{date_field, day}])
      dated_typespecs = typespecs(decisions, schema, fields, date_field)

      implicit =
        quote do
          @doc "Evaluates typed facts at the effective date stored on the struct."
          unquote_splicing(dated_typespecs)

          def decide(decision, unquote(dated) = facts) when unquote(guard) do
            decide(decision, facts, effective_date)
          end

          @doc "Validates dynamic facts and their stored effective date."
          @spec decide_checked(term(), term()) ::
                  {:ok, Writ.Result.t()} | {:error, :invalid_facts | :unknown_decision}
          def decide_checked(decision, facts) do
            decide_checked(decision, facts, Writ.Schema.date(facts, unquote(date_field)))
          end
        end

      [explicit, implicit]
    else
      [explicit]
    end
  end

  # What the generated functions take: patterns for the facts and the date, whose variables the
  # guard allows only approved values and real dates for.
  defp valid(fields) do
    variables = Macro.generate_unique_arguments(length(fields) + 3, __MODULE__)
    {variables, [year, month, day]} = Enum.split(variables, length(fields))
    real? = quote(do: unquote(Answers).is_day(unquote(year), unquote(month), unquote(day)))

    %{
      members: Enum.zip(Keyword.keys(fields), variables),
      date:
        quote do
          %Date{
            calendar: Calendar.ISO,
            year: unquote(year),
            month: unquote(month),
            day: unquote(day)
          }
        end,
      day: {:{}, [], [year, month, day]},
      guard:
        Enum.zip(fields, variables)
        |> Enum.reduce(real?, fn {{_, values}, variable}, previous ->
          quote(do: unquote(variable) in unquote(values) and unquote(previous))
        end)
    }
  end

  # explain/2,3 and one function per decision. They can be overridden, so a
  # policy module may define a function with a decision's name itself.
  #
  # Each has a clause for valid facts, one for a facts struct that isn't
  # valid, which says what is wrong with it, and one that builds the facts
  # from any other input. The second has no guard, so that Elixir knows the
  # third never gets a facts struct, and warns about a wrong value in one. All
  # call decide in place, so that Elixir infers which facts a function takes
  # and which values it returns, and warns callers that get either wrong.
  # Getting the result from another module, or calling one clause from the
  # other, would lose those types.
  defp answers(fields, decisions, returned, values, schema, date_field) do
    valid = valid(fields)
    day = Macro.unique_var(:effective_date, __MODULE__)
    date = quote(do: unquote(valid.date) = unquote(day))

    # The date is an argument, or in the facts.
    arguments =
      [{[date], [day], valid.members, []}] ++
        if date_field,
          do: [{[], [], valid.members ++ [{date_field, date}], [{date_field, day}]}],
          else: []

    for {dates, days, members, dated} <- Enum.reverse(arguments) do
      typed = struct_ast(schema, members)
      loose = struct_ast(schema, dated)
      types = Enum.map(days, fn _ -> quote(do: Date.t()) end)

      built =
        quote do
          unquote(loose) = facts = unquote(Answers).facts!(unquote(schema), input)
        end

      decide = fn decision ->
        quote(do: decide(unquote(decision), facts, unquote(day)))
      end

      checked = fn decision ->
        quote do
          unquote(Answers).check!(
            unquote(schema),
            unquote(Keyword.keys(decisions)),
            unquote(fields),
            unquote(decision),
            facts,
            unquote(day)
          )

          unquote(decide.(decision))
        end
      end

      asked = quote(do: decision)
      known = quote(do: decision in unquote(Keyword.keys(decisions)) and unquote(valid.guard))

      explain =
        quote do
          @doc "Returns the full result, with its evidence. Raises on facts outside the approved values."
          @spec explain(atom(), term(), unquote_splicing(types)) :: Writ.Result.t()
          def explain(decision, unquote(typed) = facts, unquote_splicing(dates))
              when unquote(known) do
            {:ok, result} = unquote(decide.(asked))
            result
          end

          def explain(decision, unquote(loose) = facts, unquote_splicing(days)) do
            {:ok, result} = unquote(checked.(asked))
            result
          end

          def explain(decision, input, unquote_splicing(days)) do
            unquote(built)
            {:ok, result} = unquote(checked.(asked))
            result
          end
        end

      functions =
        for {decision, definition} <- decisions do
          answer = answer(decision, definition, returned[decision], values[decision])

          quote do
            @doc unquote(answer.doc)
            @spec unquote(answer.name)(term(), unquote_splicing(types)) :: unquote(answer.type)
            def unquote(answer.name)(unquote(typed) = facts, unquote_splicing(dates))
                when unquote(valid.guard) do
              unquote(answer.unwrap.(decide.(decision)))
            end

            def unquote(answer.name)(unquote(loose) = facts, unquote_splicing(days)) do
              unquote(answer.unwrap.(checked.(decision)))
            end

            def unquote(answer.name)(input, unquote_splicing(days)) do
              unquote(built)
              unquote(answer.unwrap.(checked.(decision)))
            end

            defoverridable [{unquote(answer.name), unquote(1 + length(days))}]
          end
        end

      [explain | functions]
    end
    |> List.flatten()
  end

  # A decision that always has a value answers with it. One that can return
  # another status answers through fetch_, with a branch for each status the
  # policy really returns.
  defp answer(decision, definition, returned, values) do
    output = Contract.output_ast(definition)
    decided = decided_branch(values || [], returned != [:decided])

    name = Answers.name(decision, returned -- [:decided])

    case returned -- [:decided] do
      [] ->
        %{
          name: name,
          doc: "Returns the `#{decision}` value. The policy always has one.",
          type: output,
          unwrap: &{:case, [], [&1, [do: decided]]}
        }

      others ->
        branches =
          Enum.flat_map(returned, fn
            :decided -> decided
            status -> quote(do: ({:ok, %{status: unquote(status)}} -> unquote(status)))
          end)

        %{
          name: name,
          doc:
            "Returns `{:ok, value}` for `#{decision}`, or #{Enum.map_join(others, " or ", &"`#{inspect(&1)}`")}.",
          type: Schema.union([quote(do: {:ok, unquote(output)}) | others]),
          unwrap: &{:case, [], [&1, [do: branches]]}
        }
    end
  end

  # Elixir stops inferring the resolver's results once it has many clauses.
  # The guard states the values again, so callers keep their types.
  defp decided_branch(values, tagged?) do
    value = quote(do: value)
    answer = if tagged?, do: {:ok, value}, else: value

    guard =
      cond do
        Enum.all?(values, &is_atom/1) -> quote(do: unquote(value) in unquote(values))
        Enum.all?(values, &is_integer/1) -> quote(do: is_integer(unquote(value)))
        Enum.all?(values, &is_binary/1) -> quote(do: is_binary(unquote(value)))
        Enum.all?(values, &is_list/1) -> quote(do: is_list(unquote(value)))
        true -> true
      end

    quote do
      {:ok, %{status: :decided, value: unquote(value)}} when unquote(guard) -> unquote(answer)
    end
  end

  defp struct_ast(schema, members), do: {:%, [], [schema, {:%{}, [], members}]}

  defp band_clause({:last, band}), do: quote(do: defp(writ_band(_day), do: unquote(band)))

  defp band_clause({cut, band}) do
    quote do
      defp writ_band(day) when day < unquote(Macro.escape(cut)), do: unquote(band)
    end
  end

  defp resolver_clause({head, result}) do
    quote do
      defp writ_resolve(unquote(Macro.escape(head))), do: unquote(Macro.escape(result))
    end
  end
end
