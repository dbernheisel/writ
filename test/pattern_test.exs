defmodule Writ.PatternTest do
  use ExUnit.Case, async: true

  alias Writ.Protocol.Pattern

  defmodule Event do
    defstruct [:name, :data]
  end

  defp parse!(text) do
    {:ok, pattern} = Pattern.parse(text)
    pattern
  end

  test "a map with fields fits maps that have at least those" do
    pattern = parse!(~S(`%{event: "sold_out", payload: %{id: integer}}`))
    assert Pattern.matches?(pattern, %{event: "sold_out", payload: %{id: 1, at: 2}, more: 3})
    refute Pattern.matches?(pattern, %{event: "sold_out", payload: %{}})
    refute Pattern.matches?(pattern, %{event: "restocked", payload: %{id: 1}})
    refute Pattern.matches?(pattern, %{payload: %{id: 1}})
    refute Pattern.matches?(pattern, :sold_out)
    assert Pattern.describe(pattern) == ~S(%{event: "sold_out", payload: %{id: integer}})
  end

  test "a struct only fits that struct" do
    pattern = parse!("%Writ.PatternTest.Event{name: :closed}")
    assert Pattern.matches?(pattern, %Event{name: :closed})
    refute Pattern.matches?(pattern, %Event{name: :open})
    refute Pattern.matches?(pattern, %{name: :closed})
    assert Pattern.describe(pattern) == "%Writ.PatternTest.Event{name: :closed}"
    assert Pattern.matches?(parse!("%Writ.PatternTest.Event{}"), %Event{})
  end

  if Code.ensure_loaded?(Writ.Law.Check) do
    test "a law tells them apart in the same way" do
      for text <- [
            ~S(%{event: "sold_out", payload: %{id: integer}}),
            "%Writ.PatternTest.Event{name: :closed}",
            "{:ok, %{name: {:a, _}}, :b}",
            "%{}"
          ],
          value <- [
            %{event: "sold_out", payload: %{id: 1}},
            %{event: "sold_out", payload: %{id: "1"}},
            %{event: "sold_out"},
            %Event{name: :closed},
            %{name: :closed},
            {:ok, %{name: {:a, 1}, more: 1}, :b},
            {:ok, %{name: {:a, 1}}, :c},
            :ok
          ] do
        pattern = parse!(text)
        flat = Writ.Law.Check.flat(pattern)
        assert Writ.Law.Check.matches?(flat, value) == Pattern.matches?(pattern, value)
      end
    end
  end

  test "two overlap unless a field tells them apart" do
    closed = parse!("%{name: :closed}")
    assert Pattern.overlap?(closed, parse!("%{data: _}"))
    assert Pattern.overlap?(closed, parse!("%{}"))
    assert Pattern.overlap?(parse!("%{}"), closed)
    assert Pattern.overlap?(closed, parse!("%Writ.PatternTest.Event{}"))
    refute Pattern.overlap?(closed, parse!("%{name: :open}"))
    refute Pattern.overlap?(closed, parse!("{:closed, _}"))
    refute Pattern.overlap?(parse!("%A{}"), parse!("%B{}"))
  end

  test "rejects what isn't a field with a pattern" do
    for text <- [~S(%{"a" => 1}), "%{name: 1 + 1}", "%name{}"],
        do: assert({:error, _} = Pattern.parse(text))
  end

  test "code that makes a map or struct has the pattern of its fields" do
    assert Pattern.of(quote(do: %{name: :closed, data: x})) == parse!("%{name: :closed, data: _}")
    assert Pattern.of(quote(do: %{x | name: :closed})) == :map
  end
end
