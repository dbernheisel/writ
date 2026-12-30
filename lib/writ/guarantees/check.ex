defmodule Writ.Guarantees.Check do
  @moduledoc false

  # Runs a guarantee on values: on all of them when they are few enough, or on a sample.

  alias Writ.{Guarantees, Types}

  @doc "How many combinations the arguments have, or :infinite."
  def count(domains),
    do: Enum.reduce(domains, 1, fn {_, domain}, all -> times(all, size(domain)) end)

  defp size({:values, values}), do: length(values)
  defp size({:integer, low, high}) when low != nil and high != nil, do: high - low + 1
  defp size({:list, _domain, 0}), do: 1

  defp size({:list, domain, longest}) when is_integer(longest) do
    case size(domain) do
      :infinite -> :infinite
      one -> Enum.reduce_while(1..longest, {1, 1}, &add(&1, &2, one)) |> elem(0)
    end
  end

  defp size(_domain), do: :infinite

  # Past any limit the exact number doesn't matter, and it could be enormous.
  defp add(_length, {sum, power}, one) when power < 1_000_000_000,
    do: {:cont, {sum + power * one, power * one}}

  defp add(_length, done, _one), do: {:halt, done}

  defp times(0, _other), do: 0
  defp times(_other, 0), do: 0
  defp times(left, right) when :infinite in [left, right], do: :infinite
  defp times(left, right), do: left * right

  @doc "Every combination, as a stream of keyword lists."
  def every([]), do: [[]]

  def every([{name, domain} | rest]),
    do:
      Stream.flat_map(values(domain), fn value ->
        Stream.map(every(rest), &[{name, value} | &1])
      end)

  defp values({:values, values}), do: values
  defp values({:integer, low, high}), do: low..high
  # Short lists first, since they say the most when they fail.
  defp values({:list, domain, longest}), do: Stream.flat_map(0..longest, &lists(domain, &1))

  defp lists(_domain, 0), do: [[]]

  defp lists(domain, length) do
    Stream.flat_map(values(domain), fn value ->
      Stream.map(lists(domain, length - 1), &[value | &1])
    end)
  end

  @doc "Runs the guarantee on every combination. Returns :ok or {:error, message}."
  def all(row, module) do
    {failures, total} =
      Enum.reduce(every(row.domains), {[], 0}, fn values, {failures, total} ->
        case one(row, module, values) do
          :ok -> {failures, total + 1}
          {:error, why} -> {[why | failures], total + 1}
        end
      end)

    case Enum.reverse(failures) do
      [] ->
        :ok

      failures ->
        more = length(failures) - 5
        rest = if more > 0, do: ["and #{more} more"], else: []
        head = "#{length(failures)} of all #{total} cases fail:"
        {:error, Enum.join([head | Enum.take(failures, 5)] ++ rest, "\n\n")}
    end
  end

  @doc "Whether the guarantee holds for these values: :ok or {:error, message}."
  def one(row, module, values) do
    result = attempt(fn -> evaluate(row.call, module, values) end)

    with :ok <- all_hold(row.always, result, module, values) do
      :ok
    else
      why -> {:error, "#{shown(row.call, values)} #{did(result)}\n  #{why}"}
    end
  end

  defp all_hold(statements, result, module, values) do
    Enum.find_value(statements, :ok, fn statement ->
      case holds(statement, result, module, values) do
        :ok -> nil
        why -> why
      end
    end)
  end

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    error -> {:raised, error}
  catch
    kind, reason -> {kind, reason}
  end

  defp did({:ok, value}), do: "returned #{inspect(value)}"

  defp did({:raised, error}),
    do: "raised #{inspect(error.__struct__)}: #{Exception.message(error)}"

  defp did({:throw, value}), do: "threw #{inspect(value)}"
  defp did({:exit, reason}), do: "exited with #{inspect(reason)}"

  ## Statements

  defp holds({:raises, error}, {:raised, %error{}}, _module, _values), do: :ok
  defp holds({:raises, error}, _result, _module, _values), do: "should raise #{inspect(error)}"
  defp holds(:returns, {:ok, _}, _module, _values), do: :ok
  defp holds(_statement, {kind, _}, _module, _values) when kind != :ok, do: "should return"

  defp holds({:type, type}, {:ok, value}, _module, _values),
    do: if(Types.type?(type, value), do: :ok, else: "should be #{type}")

  defp holds({:between, low, high}, {:ok, value}, module, values) do
    with {:ok, low} <- limit(low, module, values),
         {:ok, high} <- limit(high, module, values) do
      cond do
        is_number(value) and (low == nil or value >= low) and (high == nil or value <= high) ->
          :ok

        high == nil ->
          "should be at least #{inspect(low)}"

        low == nil ->
          "should be at most #{inspect(high)}"

        true ->
          "should be from #{inspect(low)} to #{inspect(high)}"
      end
    end
  end

  defp holds({:one_of, expressions}, {:ok, value}, module, values) do
    if Enum.any?(expressions, &(fits(&1, value, module, values) == true)),
      do: :ok,
      else: "should be one of #{Enum.map_join(expressions, ", ", &shown(&1, values))}"
  end

  defp holds({:never, expression}, {:ok, value}, module, values) do
    case fits(expression, value, module, values) do
      false -> :ok
      true -> "should never be #{shown(expression, values)}"
      why -> why
    end
  end

  defp holds({:is, expression}, {:ok, value}, module, values) do
    case fits(expression, value, module, values) do
      true ->
        :ok

      false ->
        # A call says more with what it returned.
        with true <- Guarantees.calls(expression) != [] and not Guarantees.any?(expression),
             {:ok, expected} <- expected(expression, module, values) do
          "should be #{inspect(expected)}, as #{shown(expression, values)} is"
        else
          _ -> "should be #{shown(expression, values)}"
        end

      why ->
        why
    end
  end

  # Anything can be compared in Elixir, and every number is less than nil.
  defp limit(nil, _module, _values), do: {:ok, nil}

  defp limit(expression, module, values) do
    case expected(expression, module, values) do
      {:ok, value} when not is_number(value) ->
        "can't be compared: #{shown(expression, values)} is #{inspect(value)}, not a number"

      other ->
        other
    end
  end

  defp expected(expression, module, values) do
    case attempt(fn -> evaluate(expression, module, values) end) do
      {:ok, value} -> {:ok, value}
      other -> "can't be compared: #{shown(expression, values)} #{did(other)}"
    end
  end

  # true, false, or why it can't be told.
  defp fits(:any, _value, _module, _values), do: true

  defp fits({:tuple, items}, value, module, values) when is_tuple(value),
    do: fits({:list, items}, Tuple.to_list(value), module, values)

  defp fits({:tuple, _items}, _value, _module, _values), do: false

  defp fits({:list, items}, value, module, values) when is_list(value) do
    if List.improper?(value) or length(items) != length(value) do
      false
    else
      items
      |> Enum.zip(value)
      |> Enum.reduce_while(true, fn {item, value}, true ->
        case fits(item, value, module, values) do
          true -> {:cont, true}
          other -> {:halt, other}
        end
      end)
    end
  end

  defp fits({:list, _items}, _value, _module, _values), do: false

  defp fits(expression, value, module, values) do
    with {:ok, expected} <- expected(expression, module, values), do: value === expected
  end

  ## Expressions

  defp evaluate({:value, value}, _module, _values), do: value
  defp evaluate({:var, name}, _module, values), do: Keyword.fetch!(values, name)

  defp evaluate({:list, items}, module, values),
    do: Enum.map(items, &evaluate(&1, module, values))

  defp evaluate({:tuple, items}, module, values),
    do: {:list, items} |> evaluate(module, values) |> List.to_tuple()

  defp evaluate({:op, op, left, right}, module, values),
    do: apply(:erlang, op, [evaluate(left, module, values), evaluate(right, module, values)])

  defp evaluate({:call, other, name, args}, module, values),
    do: apply(other || module, name, Enum.map(args, &evaluate(&1, module, values)))

  # The expression with the arguments filled in.
  defp shown({:value, value}, _values), do: inspect(value)
  defp shown({:var, name}, values), do: inspect(Keyword.fetch!(values, name))
  defp shown(:any, _values), do: "_"
  defp shown({:list, items}, values), do: "[#{Enum.map_join(items, ", ", &shown(&1, values))}]"
  defp shown({:tuple, items}, values), do: "{#{Enum.map_join(items, ", ", &shown(&1, values))}}"

  defp shown({:op, op, left, right}, values),
    do: "#{shown(left, values)} #{op} #{shown(right, values)}"

  defp shown({:call, module, name, args}, values) do
    prefix = if module, do: "#{inspect(module)}.", else: ""
    "#{prefix}#{name}(#{Enum.map_join(args, ", ", &shown(&1, values))})"
  end
end
