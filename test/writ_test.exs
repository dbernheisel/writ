defmodule WritTest do
  use ExUnit.Case
  doctest Writ

  test "greets the world" do
    assert Writ.hello() == :world
  end
end
