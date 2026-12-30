# Writ itself doesn't have the :writ compiler, which the modules' protocols ask for.
{_, warnings} =
  Code.with_diagnostics(fn ->
    Code.require_file("../examples/protocols/orders.ex", __DIR__)
  end)

[_, _] = warnings
true = Enum.all?(warnings, &(&1.message =~ "isn't checked against"))

Code.require_file("../examples/guarantees/billing.ex", __DIR__)

defmodule Writ.ExamplePages.PackingTest do
  use Writ.ProtocolCase, server: Writ.Examples.Packing

  setup_all do
    start_supervised!({Phoenix.PubSub, name: Writ.Examples.PubSub})
    :ok
  end

  def start(_processes), do: Writ.Examples.Packing.start_link()

  def message(:placed), do: {:placed, "A1", 2_500}
  def message(:shipped), do: {:shipped, "A1"}
  def message(:cancelled), do: {:cancelled, "A1", 2_500}
end

defmodule Writ.ExamplePagesTest do
  # The PubSub and its topic are shared.
  use ExUnit.Case, async: false

  @billing File.read!("examples/guarantees/billing.md")

  setup_all do
    start_supervised!({Phoenix.PubSub, name: Writ.Examples.PubSub})
    :ok
  end

  doctest_file("docs/order_events.md")
  doctest_file("docs/billing.md")

  defp squeeze(text), do: String.replace(text, ~r/\s+/, " ")

  # The code that a page shows, other than what it runs and its test module.
  for {page, source} <- [
        {"docs/order_events.md", "examples/protocols/orders.ex"},
        {"docs/billing.md", "examples/guarantees/billing.ex"}
      ] do
    test "#{page} shows the code as it is" do
      source = unquote(source) |> File.read!() |> squeeze()
      blocks = Regex.scan(~r/```elixir\n(.*?)```/s, File.read!(unquote(page)))
      shown = for [_, code] <- blocks, not (code =~ ~r/\A(iex>|defmodule)/), do: squeeze(code)

      assert shown != []
      for code <- shown, do: assert(String.contains?(source, String.trim(code)))
    end
  end

  test "the billing page shows the rows as they are" do
    cells = fn row -> row |> String.split("|", trim: true) |> Enum.map(&String.trim/1) end
    rows = fn text -> for "|" <> _ = row <- String.split(text, "\n"), do: cells.(row) end

    billing = rows.(@billing)
    [_, _ | shown] = rows.(File.read!("docs/billing.md"))
    assert length(shown) == 5
    for row <- shown, do: assert(row in billing)
  end

  test "Elixir's type checker answers as docs/how_it_works.md says" do
    page = File.read!("docs/how_it_works.md")
    [_, question] = Regex.run(~r/```elixir\n(case.*?)```/s, page)

    code = """
    defmodule Writ.ExamplePages.Question do
      def ask do
        #{question}
      end

      defp unknown, do: Process.get(:unknown)
    end
    """

    {_, warnings} = Code.with_diagnostics(fn -> Code.compile_string(code) end)
    assert [second, first] = warnings |> Enum.map(& &1.message) |> Enum.sort(:desc)
    assert first =~ ~r/the following clause will never match:\s+{:placed, _id, _cents} ->/
    assert second =~ ~r/the following clause will never match:\s+{:shipped, _id} ->/
  end
end
