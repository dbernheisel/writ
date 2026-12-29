defmodule Writ.Answers do
  @moduledoc false

  # What a compiled policy's answer functions share: they take the facts, or
  # the input that a Writ.Facts module builds them from, and raise on facts
  # outside the approved values.

  alias Writ.Schema

  @doc """
  Whether a year, month, and day are a date in the ISO calendar.

  As a guard, it lets the generated functions decide on valid facts without calling anything
  else. `check!/6` and `facts!/2` then only run on other input, so a prover such as Lynx can
  leave them out.
  """
  defguard is_day(year, month, day)
           when is_integer(year) and is_integer(month) and is_integer(day) and
                  month >= 1 and month <= 12 and day >= 1 and
                  (day <= 28 or (day <= 30 and month != 2) or
                     (day == 31 and month in [1, 3, 5, 7, 8, 10, 12]) or
                     (day == 29 and month == 2 and rem(year, 4) == 0 and
                        (rem(year, 100) != 0 or rem(year, 400) == 0)))

  def facts!(schema, %{__struct__: schema} = facts), do: facts

  def facts!(schema, input) do
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__writ_fields__, 0) and
         function_exported?(schema, :new, 1) do
      schema.new(input)
    else
      raise ArgumentError, "expected facts as a #{inspect(schema)} struct"
    end
  end

  # Only for facts that a generated function doesn't take: it says what is wrong with them.
  def check!(schema, decisions, fields, decision, facts, date) do
    if decision not in decisions,
      do: raise(ArgumentError, "unknown decision #{inspect(decision)}")

    case Schema.normalize(schema, fields, facts, date) do
      {:ok, _} -> :ok
      {:error, :invalid_facts} -> invalid!(decision, fields, facts)
    end
  end

  defp invalid!(decision, fields, facts) do
    invalid =
      for {name, values} <- fields, Map.get(facts, name) not in values do
        "#{name} is #{inspect(Map.get(facts, name))}"
      end

    reason =
      case invalid do
        [] -> "the effective date is missing or isn't a valid ISO date"
        problems -> Enum.join(problems, ", ")
      end

    raise ArgumentError, "can't decide #{decision} from these facts: #{reason}"
  end

  # A decision that always has a value answers with it. One that can return
  # another status answers through fetch_.
  def name(decision, []), do: decision
  def name(decision, _statuses), do: :"fetch_#{decision}"
end
