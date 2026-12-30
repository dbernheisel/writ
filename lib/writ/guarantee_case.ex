defmodule Writ.GuaranteeCase do
  @moduledoc """
  Tests what a module's functions always do, from a table in Markdown.

      ## Guarantees

      | Function            | For                                      | Always                  |
      | ------------------- | ---------------------------------------- | ----------------------- |
      | refund(paid, asked) | paid: integer from 0, asked: integer     | result is from 0 to paid |
      | may?(role, action)  | role: :admin, :clerk, action: action     | same as may_v2?(role, action) |

  Each row is a test:

      defmodule MyApp.BillingTest do
        @writs "../docs/billing.md"
        use Writ.GuaranteeCase, module: MyApp.Billing, async: true

        def values(:action), do: MyApp.Billing.actions()
      end

  [Guarantees](guarantees.md) lists what the cells can say. The table is read, never run as
  code, and a cell that doesn't fit is an error at its line when the test is compiled.

  ## How a row is checked

  Writ uses the strongest check that fits, and prints which it was:

    * **all cases** - the arguments have at most `:limit` combinations, so each one is run.
    * **proven** - the other arguments are integers, and Lean proved the row for every one of
      them that `For` allows, as Lynx translates the code. That needs [Lynx](https://hexdocs.pm/lynx).
    * **sampled** - neither fits, so the row is run on random values, which can miss a mistake. That needs
      [StreamData](https://hexdocs.pm/stream_data). Without it such a row fails.

  A row that a proof is tried for is sampled first, since a value for which it fails says more than a
  failed proof.

  ## What to define

  `values(name)` gives the values for a name in the For column that isn't a type: a list, a range,
  or a StreamData generator. `facts/3` lists every struct that a policy's fields allow:

      def values(:sale), do: facts(Sale, [:region, :nexus], sold_on: ~D[2026-08-01])

  ## Options

    * `:module` - the module that has the functions. Required.
    * `:file` - the Markdown file, relative to the test, when `@writs` doesn't name it.
    * `:limit` - how many combinations are run one by one at most. Defaults to `10_000`.
    * `:runs` - how many random values a sampled row gets. Defaults to `1_000`.
    * `:prove` - `true` to prove a row where that fits, `false` to only sample it, or `:required`
      to fail each row that is neither proven nor run on all cases. Defaults to `true`.
    * `:report` - `false` to print nothing about rows that pass. Defaults to `true`.

  Other options go to `ExUnit.Case`.
  """

  alias Writ.{Diagnostic, Guarantees, Source}
  alias Writ.Guarantees.{Check, Proof, Sample}

  # Each exists only with the dependency it needs, StreamData or Lynx.
  @compile {:no_warn_undefined, [Proof, Sample]}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      {writ, case_opts} =
        Keyword.split(opts, [:module, :file, :limit, :runs, :prove, :report])

      use ExUnit.Case, case_opts
      import Writ.GuaranteeCase, only: [facts: 1, facts: 2, facts: 3]

      {writ_path, writ_plan, writ_tests} = Writ.GuaranteeCase.plan!(writ, __ENV__)
      @external_resource writ_path
      @writ_plan writ_plan
      def __writ_plan__, do: @writ_plan

      for {name, index} <- writ_tests do
        # Lean can need longer than ExUnit gives a test.
        @tag timeout: 600_000
        test name do
          with {:error, message} <- Writ.GuaranteeCase.run(__MODULE__, unquote(index)),
               do: flunk(message)
        end
      end
    end
  end

  @doc """
  Every struct that the fields allow, as for `Writ.fields!/2`. `extra` has the values of other
  fields.
  """
  def facts(schema, selection \\ :all, extra \\ []) do
    for facts <- schema |> Writ.fields!(selection) |> Writ.Schema.contexts(),
        do: struct!(schema, facts |> Map.new() |> Map.merge(Map.new(extra)))
  end

  @doc false
  def plan!(opts, env) do
    module = opts[:module] || raise ArgumentError, "guarantees need a module:"
    source = Source.one!(opts, env, "Writ.GuaranteeCase")

    unless Keyword.get(opts, :prove, true) in [true, false, :required],
      do: raise(ArgumentError, "expected prove: true, false, or :required")

    Code.ensure_compiled!(module)
    path = Source.name(source)
    rows = Guarantees.parse!(path, Source.read!(source))
    Enum.each(rows, &exported!(&1, module, env.module))

    defaults = %{limit: 10_000, runs: 1_000, prove: true, report: true}
    plan = opts |> Map.new() |> Map.delete(:file) |> then(&Map.merge(defaults, &1))
    tests = for {row, index} <- Enum.with_index(rows), do: {title(row, rows), index}
    {path, Map.put(plan, :rows, rows), tests}
  end

  defp title(row, rows) do
    if Enum.count(rows, &(&1.title == row.title)) == 1,
      do: String.to_atom(row.title),
      else: String.to_atom("#{row.title} (line #{row.line})")
  end

  defp exported!(row, tested, owner) do
    for expression <- [row.call | Enum.flat_map(row.always, &Guarantees.parts/1)],
        {module, name, arity} <- Guarantees.calls(expression),
        module = module || tested,
        # The test module isn't compiled yet.
        module != owner,
        not (Code.ensure_loaded?(module) and function_exported?(module, name, arity)) do
      call = Exception.format_mfa(module, name, arity)
      Diagnostic.fail!(:invalid_row, "#{call} is undefined or private", row.source, row.line)
    end
  end

  @doc false
  def run(owner, index) do
    plan = owner.__writ_plan__()
    row = Enum.at(plan.rows, index)

    case resolve(row, owner) do
      {:ok, row} -> row |> check(plan, owner) |> report(row, plan)
      {:error, why} -> {:error, "#{row.source}:#{row.line}: #{why}"}
    end
  end

  # The names of the For column, as the test module's values/1 gives them.
  defp resolve(row, owner) do
    {:ok, %{row | domains: for({name, domain} <- row.domains, do: {name, named(domain, owner)})}}
  catch
    {:writ_values, why} -> {:error, why}
  end

  defp named({:list, domain, longest}, owner), do: {:list, named(domain, owner), longest}

  defp named({:named, name}, owner) do
    values =
      try do
        owner.values(name)
      rescue
        error in [UndefinedFunctionError, FunctionClauseError] ->
          known = %{error | args: nil} |> Map.take([:module, :function, :arity])

          if known == %{module: owner, function: :values, arity: 1},
            do:
              throw(
                {:writ_values, "#{name} isn't a type, and values(#{inspect(name)}) isn't defined"}
              ),
            else: reraise(error, __STACKTRACE__)
      end

    case values do
      [] ->
        throw({:writ_values, "values(#{inspect(name)}) is empty, so nothing would be checked"})

      values when is_list(values) ->
        {:values, Enum.uniq(values)}

      %Range{first: low, last: high, step: 1} when low <= high ->
        {:integer, low, high}

      %{__struct__: StreamData} = data ->
        {:generator, data}

      _ ->
        throw(
          {:writ_values,
           "values(#{inspect(name)}) should be a list, an increasing range, or a StreamData generator"}
        )
    end
  end

  defp named(domain, _owner), do: domain

  defp check(row, plan, owner) do
    count = Check.count(row.domains)

    if count != :infinite and count <= plan.limit do
      with :ok <- Check.all(row, plan.module), do: {:ok, "checked all #{count} cases"}
    else
      sampled =
        if Code.ensure_loaded?(Sample),
          do: Sample.sample(row, plan.module, plan.runs),
          else: :skipped

      with :ok <- if(sampled == :skipped, do: :ok, else: sampled) do
        case prove(row, plan, owner) do
          :ok -> {:ok, "proven for all values"}
          {:error, why} -> unproven(sampled, count, why, plan)
        end
      end
    end
  end

  defp prove(_row, %{prove: false}, _owner), do: {:error, "prove: false"}

  defp prove(row, plan, owner) do
    if Code.ensure_loaded?(Proof),
      do: with(:ok <- Proof.fits(row), do: Proof.prove(row, plan.module, owner)),
      else: {:error, "Lynx isn't installed"}
  end

  defp unproven(_sampled, _count, why, %{prove: :required}),
    do: {:error, "not proven: #{why}. It's required by prove: :required"}

  defp unproven(:skipped, count, why, plan) do
    {:error,
     "not checked. It has #{cases(count, plan)}, it isn't proven (#{why}), and sampling it needs " <>
       "{:stream_data, \"~> 1.2\", only: :test} in mix.exs"}
  end

  defp unproven(:ok, count, why, plan),
    do:
      {:ok,
       "sampled with #{plan.runs} random values, not proven: #{why}; it has #{cases(count, plan)}"}

  defp cases(:infinite, _plan), do: "endless cases"
  defp cases(count, plan), do: "#{count} cases, more than the limit of #{plan.limit}"

  defp report({:ok, how}, row, plan) do
    if plan.report, do: IO.puts("#{row.source}:#{row.line}: #{row.title} · #{how}")
    :ok
  end

  defp report({:error, why}, row, _plan),
    do: {:error, "#{row.source}:#{row.line}: #{row.title}\n\n#{why}"}
end
