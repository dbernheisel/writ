defmodule Writ.ClauseCheck do
  @moduledoc false

  # Compares the resolver clauses and date bands that the compiler sees with
  # the ones the policy requires. A resolver clause must take one required case
  # and return, as a literal, the result the policy has for it.

  def on_definition(env, :defp, :writ_resolve, [ast], guards, body) do
    head =
      case {ast, guards} do
        {{:{}, _, [decision, fields, band]}, []} when is_atom(decision) and is_integer(band) ->
          {decision, literal_tuple(fields), band}

        _ ->
          :unexpected_resolver
      end

    Module.put_attribute(env.module, :writ_seen_resolvers, {head, outcome(body)})
  end

  def on_definition(env, :defp, :writ_band, args, guards, do: index) do
    clause =
      case {args, guards} do
        {[{:day, _, context}], [{:<, _, [{:day, _, context}, {:{}, _, [_, _, _]} = limit]}]} ->
          {literal_tuple(limit), index}

        {[{:_day, _, _}], []} ->
          {:last, index}

        _ ->
          :unexpected_date_band
      end

    Module.put_attribute(env.module, :writ_seen_bands, clause)
  end

  # A policy module can replace a generated answer function with its own, which
  # may return anything. Its callers can't be checked against the policy.
  def on_definition(env, _kind, name, args, _guards, _body) do
    with %{} = outcomes <- Module.get_attribute(env.module, :writ_outcomes) do
      defaults = Enum.count(args, &match?({:\\, _, _}, &1))
      arities = (length(args) - defaults)..length(args)

      kept =
        Map.reject(outcomes, fn {{function, arity}, _} ->
          function == name and arity in arities
        end)

      if kept != outcomes, do: Module.put_attribute(env.module, :writ_outcomes, kept)
    end

    :ok
  end

  defmacro __before_compile__(env) do
    expected = Module.get_attribute(env.module, :writ_required_resolvers)
    resolvers = Module.get_attribute(env.module, :writ_seen_resolvers)
    seen = Enum.map(resolvers, &elem(&1, 0))

    if Enum.frequencies(expected) != Enum.frequencies(seen) do
      missing = expected -- seen
      extra = seen -- expected

      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "Writ emitted resolver mismatch (missing #{inspect(missing)}, extra #{inspect(extra)})"
    end

    bands = env.module |> Module.get_attribute(:writ_seen_bands) |> Enum.reverse()

    if bands != Module.get_attribute(env.module, :writ_required_bands) do
      raise CompileError,
        file: env.file,
        line: env.line,
        description: "Writ emitted date-band mismatch (saw #{inspect(bands)})"
    end

    required =
      for {result, keys} <- Module.get_attribute(env.module, :writ_required_outcomes),
          key <- keys,
          into: %{},
          do: {key, {:ok, result}}

    # Clauses accumulate last first. Report the first wrong one.
    wrong =
      resolvers
      |> Enum.reverse()
      |> Enum.find(fn {head, outcome} -> required[head] != outcome end)

    with {head, outcome} <- wrong do
      raise CompileError,
        file: env.file,
        line: env.line,
        description:
          "Writ emitted outcome mismatch for #{inspect(head)} " <>
            "(expected #{describe(required[head])}, saw #{describe(outcome)})"
    end

    quote(do: :ok)
  end

  defp describe({:ok, result}), do: inspect(result)
  defp describe(nil), do: "no required outcome"
  defp describe(:unexpected_outcome), do: "a body that isn't a literal result"

  defp outcome(do: body) do
    {:ok, literal(body)}
  catch
    :not_literal -> :unexpected_outcome
  end

  defp outcome(_body), do: :unexpected_outcome

  # Reads the value of a literal without evaluating any code. Anything that
  # would have to run to give a value isn't a literal.
  defp literal(value) when is_atom(value) or is_number(value) or is_binary(value), do: value
  defp literal(list) when is_list(list), do: Enum.map(list, &literal/1)
  defp literal({left, right}), do: {literal(left), literal(right)}
  defp literal({:{}, _, values}) when is_list(values), do: List.to_tuple(literal(values))
  defp literal({:%{}, _, pairs}) when is_list(pairs), do: Map.new(literal(pairs))

  defp literal({:%, _, [name, {:%{}, _, _} = fields]}),
    do: fields |> literal() |> Map.put(:__struct__, literal(name))

  defp literal({:__aliases__, meta, parts}) do
    if Enum.all?(parts, &is_atom/1),
      do: Keyword.get(meta, :alias) || Module.concat(parts),
      else: throw(:not_literal)
  end

  defp literal({:-, _, [number]}) when is_number(number), do: -number
  defp literal(_ast), do: throw(:not_literal)

  defp literal_tuple({:{}, _, values}), do: List.to_tuple(values)
  defp literal_tuple(literal) when is_tuple(literal), do: literal
  defp literal_tuple(_), do: :unexpected_fields
end
