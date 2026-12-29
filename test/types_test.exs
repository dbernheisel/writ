defmodule Writ.TypesTest do
  use ExUnit.Case, async: true

  alias Writ.Types

  setup_all do
    checker = Types.start!()
    on_exit(fn -> if Process.alive?(elem(checker, 0)), do: Types.stop(checker) end)
    %{checker: checker}
  end

  defp answer(value, patterns, checker) do
    {:ok, _, answers, _} = Types.settle(Types.ask(value, patterns, :it), checker)
    answers.it
  end

  test "answers whether a value matches", %{checker: checker} do
    ok = {:ok, Types.unknown()}
    assert answer(ok, [{:ok, Types.any()}], checker) == :yes
    assert answer(ok, [{:error, Types.any()}], checker) == :no
    assert answer(Types.unknown(), [{:ok, Types.any()}], checker) == :maybe
    assert answer(Types.value(:boolean), [true, false], checker) == :yes
    assert answer(Types.value(:boolean), [true], checker) == :maybe
    assert answer(Types.other([nil]), [nil], checker) == :no
  end

  test "knows each type that a protocol can name", %{checker: checker} do
    for type <- Types.types() do
      var = Types.var()
      other = if type == :map, do: :list, else: :map

      assert {type, answer(Types.value(type), [{:guarded, var, Types.guard(type, var)}], checker)} ==
               {type, :yes}

      assert {type,
              answer(Types.value(other), [{:guarded, var, Types.guard(type, var)}], checker)} ==
               {type, :no}
    end
  end

  test "a question doesn't change the answer to the next one", %{checker: checker} do
    ask =
      Types.ask_all({:ok, Types.unknown()},
        no: [:error],
        yes: [{:ok, Types.any()}],
        again: [:error]
      )

    assert {:ok, _, %{no: :no, yes: :yes, again: :no}, _} = Types.settle(ask, checker)
  end

  # The checker says of any clause that it can't match when there is no value.
  @tag timeout: 10_000
  test "settles a case on something that never returns", %{checker: checker} do
    nothing = Types.cases({:{}, [], [Types.crash(:gone)]}, [{Types.any(), :never}])
    assert {:ok, _, %{}, [_ | _]} = Types.settle(nothing, checker)
  end

  test "removes what can't run, which settles what depends on it", %{checker: checker} do
    inner = Types.cases(:left, [{:right, :wrong}, {:left, :right}])
    assert answer(inner, [:right], checker) == :yes
  end
end
