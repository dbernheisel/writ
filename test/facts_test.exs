Code.require_file("../examples/sales_tax/2026/sales_tax.exs", __DIR__)

defmodule Writ.FactsTest do
  use ExUnit.Case, async: true

  alias Writ.Examples.SalesTax2026.{Holiday, HolidayFacts}

  defmodule ItemFacts do
    use Writ.Facts

    facts_from %{item: item, on: day} do
      fact :region, [:north, :south], item.region
      fact :gift, :boolean, gift?(item)
      band :size, item.cents, [:small, 100, :medium, 200, :large]
      effective_on day
    end

    defp gift?(item), do: item[:gift] == true
  end

  defmodule UndatedFacts do
    use Writ.Facts

    facts_from region do
      fact :region, [:north], region
    end
  end

  @approved [region: [:north, :south], gift: [false, true], size: [:small, :medium, :large]]
  @decisions [fee: {:scalar, :non_neg_integer}, refund: {:scalar, :boolean}]
  @source """
  # COMMON

  ## fee

  | Rule | Gift | Size | From | Until | Output | Evidence |
  | --- | --- | --- | --- | --- | --- | --- |
  | fee-small | * | small | * | * | 0 | example |
  | fee-medium | * | medium | * | * | 5 | example |
  | fee-large-old | * | large | * | 2027-01-01 | 9 | example |
  | fee-large | * | large | 2027-01-01 | * | 12 | example |

  ## refund

  | Rule | Gift | Size | From | Until | Output | Evidence |
  | --- | --- | --- | --- | --- | --- | --- |
  | refund-gift | true | * | * | * | not_applicable | example |
  | refund-large | false | large | * | * | uncovered | example |
  | refund-small | false | small | * | * | false | example |
  | refund-medium | false | medium | * | * | true | example |
  """

  defmodule Policy do
    policy =
      Writ.compile!(ItemFacts, [{"items.md", Module.get_attribute(Writ.FactsTest, :source)}],
        approved: Module.get_attribute(Writ.FactsTest, :approved),
        decisions: Module.get_attribute(Writ.FactsTest, :decisions)
      )

    Code.eval_quoted(Writ.Emitter.ast(policy), [], __ENV__)
  end

  # mix test turns off type inference, so the callers are compiled in an Elixir
  # of their own. Returns each caller's warnings, in order.
  defp caller_warnings(dir, bodies) do
    callers =
      for {body, index} <- Enum.with_index(bodies) do
        "defmodule Caller#{index} do\n#{body}\nend\n"
      end

    File.write!(Path.join(dir, "callers.ex"), """
    defmodule Writ.FactsTest.ItemFacts do
      defstruct [:region, :gift, :size, :as_of]
      @type t :: %__MODULE__{}
    end

    #{Writ.emit_source(policy(), Typed)}
    #{callers}
    """)

    script = """
    {:ok, _, found} =
      Kernel.ParallelCompiler.compile(["callers.ex"], return_diagnostics: true)

    warnings =
      for %{message: message, stacktrace: stack} <- found.compile_warnings ++ found.runtime_warnings,
          do: {stack |> hd() |> elem(0), message}

    File.write!("warnings", :erlang.term_to_binary(warnings))
    """

    ebin = Path.dirname(to_string(:code.which(Writ)))

    {output, status} =
      System.cmd("elixir", ["-pa", ebin, "-e", script], cd: dir, stderr_to_stdout: true)

    assert status == 0, output
    warnings = dir |> Path.join("warnings") |> File.read!() |> :erlang.binary_to_term()

    for index <- 0..(length(bodies) - 1) do
      caller = Module.concat(["Caller#{index}"])
      for {^caller, message} <- warnings, into: "", do: message
    end
  end

  defp input(cents, extra \\ %{}, day \\ ~D[2026-12-27]),
    do: %{item: Map.merge(%{region: :north, cents: cents}, extra), on: day}

  describe "facts_from" do
    test "builds the struct, its domain and one function per fact" do
      assert Writ.fields!(ItemFacts) == @approved
      facts = ItemFacts.new(input(150, %{gift: true}))
      assert %ItemFacts{region: :north, gift: true, size: :medium, as_of: ~D[2026-12-27]} = facts
      assert ItemFacts.size(input(150)) == :medium
      assert ItemFacts.gift(input(150)) == false
    end

    test "a cut point starts the next band and the ends have no limit" do
      for {cents, size} <- [
            {-1, :small},
            {99, :small},
            {100, :medium},
            {199, :medium},
            {200, :large},
            {10_000_000, :large}
          ] do
        assert ItemFacts.size(input(cents)) == size
      end
    end

    test "a number that isn't an integer has no band, so the policy rejects it" do
      for cents <- [nil, 99.5, "99"] do
        facts = ItemFacts.new(input(cents))
        assert facts.size == nil
        assert Policy.decide_checked(:fee, facts) == {:error, :invalid_facts}
      end
    end

    test "the date is optional" do
      refute Map.has_key?(UndatedFacts.new(:north), :as_of)
    end

    test "rejects bands that aren't increasing, distinct and alternating" do
      for bands <- [
            "[:a, 20, :b, 10, :c]",
            "[:a, 10, :b, 10, :c]",
            "[:a, 10, :a]",
            "[:a, 10]",
            "[:a]",
            "[:a, 1.5, :b]",
            ":a"
          ] do
        assert_raise ArgumentError, ~r/band :size must alternate/, fn ->
          compile_facts("band :size, n, #{bands}")
        end
      end
    end

    test "rejects unknown entries, reserved names, repeats and invalid values" do
      assert_raise CompileError, ~r/expected fact name, values, expression/, fn ->
        compile_facts("n + 1")
      end

      assert_raise CompileError, ~r/can't be named :new/, fn ->
        compile_facts("fact :new, [:a], n")
      end

      assert_raise CompileError, ~r/effective_on can be given once/, fn ->
        compile_facts("fact :a, [:b], n\neffective_on n\neffective_on n")
      end

      assert_raise ArgumentError, ~r/unique keys/, fn ->
        compile_facts("fact :a, [:b], n\nfact :a, [:c], n")
      end

      assert_raise ArgumentError, ~r/invalid finite domain/, fn ->
        compile_facts("fact :as_of, [:b], n")
      end
    end
  end

  describe "answer functions" do
    test "a decision that always has a value answers with it" do
      assert Policy.fee(input(99)) == 0
      assert Policy.fee(input(200)) == 9
      assert Policy.fee(input(200), ~D[2027-01-01]) == 12
      assert Policy.fee(ItemFacts.new(input(150))) == 5
      refute function_exported?(Policy, :fetch_fee, 1)
    end

    test "a decision with other statuses answers through fetch_" do
      assert Policy.fetch_refund(input(99)) == {:ok, false}
      assert Policy.fetch_refund(input(100)) == {:ok, true}
      assert Policy.fetch_refund(input(200)) == :uncovered
      assert Policy.fetch_refund(input(99, %{gift: true})) == :not_applicable
      refute function_exported?(Policy, :refund, 1)
    end

    test "explain gives the same result as decide" do
      for cents <- [99, 100, 200], gift <- [true, false], decision <- [:fee, :refund] do
        input = input(cents, %{gift: gift})

        assert {:ok, Policy.explain(decision, input)} ==
                 Policy.decide(decision, ItemFacts.new(input))
      end
    end

    test "invalid facts raise and say which" do
      assert_raise ArgumentError,
                   ~r/can't decide fee from these facts: region is :west, size is nil/,
                   fn ->
                     Policy.fee(input(nil, %{region: :west}))
                   end

      assert_raise ArgumentError, ~r/effective date is missing/, fn ->
        Policy.fee(input(99, %{}, nil))
      end

      assert_raise ArgumentError, ~r/unknown decision :other/, fn ->
        Policy.explain(:other, input(99))
      end
    end

    test "the date guard agrees with the calendar" do
      require Writ.Answers

      for year <- [-400, -100, -4, -1, 0, 1, 1900, 2000, 2023, 2024, 2100, 9999],
          month <- 0..13,
          day <- 0..32 do
        assert Writ.Answers.is_day(year, month, day) == Calendar.ISO.valid_date?(year, month, day),
               "#{year}-#{month}-#{day}"
      end

      refute Writ.Answers.is_day(2026, 1, "1")
      refute Writ.Answers.is_day(2026, 1, 1.0)
    end

    test "impossible dates and wrong facts in a struct raise" do
      facts = ItemFacts.new(input(99))
      impossible = %{~D[2026-02-01] | day: 30}

      for call <- [
            fn -> Policy.fee(facts, impossible) end,
            fn -> Policy.fee(%{facts | as_of: impossible}) end,
            fn -> Policy.explain(:fee, facts, impossible) end
          ] do
        assert_raise ArgumentError, ~r/isn't a valid ISO date/, call
      end

      assert_raise ArgumentError, ~r/region is :west/, fn ->
        Policy.fee(Map.put(facts, :region, :west))
      end

      assert_raise FunctionClauseError, fn -> Policy.decide(:fee, facts, impossible) end
      assert Policy.decide_checked(:fee, facts, impossible) == {:error, :invalid_facts}
    end

    test "a policy without a date field needs a date" do
      source = """
      # COMMON

      ## open

      | Rule | From | Until | Output | Evidence |
      | --- | --- | --- | --- | --- |
      | open-all | * | * | true | example |
      """

      policy =
        Writ.compile!(UndatedFacts, [{"open.md", source}],
          approved: [region: [:north]],
          decisions: [open: {:scalar, :boolean}]
        )

      [{module, _}] = Code.compile_string(Writ.emit_source(policy, Writ.FactsTest.Undated))
      assert apply(module, :open, [:north, ~D[2026-12-27]]) == true
      refute function_exported?(module, :open, 1)
      refute function_exported?(module, :explain, 2)
    end

    test "a plain struct policy takes only its struct" do
      assert_raise ArgumentError, ~r/expected facts as a/, fn ->
        Writ.Answers.facts!(URI, %{host: "example"})
      end
    end

    test "a module's own function replaces the generated one" do
      policy = policy()

      warnings =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          Code.compile_quoted(
            quote do
              defmodule Writ.FactsTest.Overridden do
                unquote(Writ.Emitter.ast(policy))
                def fee(:mine), do: :own
              end
            end
          )
        end)

      assert warnings == ""
      assert apply(Writ.FactsTest.Overridden, :fee, [:mine]) == :own
      assert apply(Writ.FactsTest.Overridden, :fee, [input(99), ~D[2026-12-27]]) == 0
    end

    @tag :tmp_dir
    test "the compiler checks callers against the policy", %{tmp_dir: dir} do
      facts = "%Writ.FactsTest.ItemFacts{region: :typo, size: :small, gift: true, as_of: day}"

      bad_facts =
        for call <- [
              "fee(#{facts})",
              "fee(#{facts}, day)",
              "fetch_refund(#{facts})",
              "explain(:fee, #{facts})"
            ],
            do: {"def run(day), do: Typed.#{call}", "incompatible types"}

      # Booleans belong to the policy's other decision.
      impossible =
        for {call, value} <- [
              {"fee(input)", ":uncovered"},
              {"fee(input)", "true"},
              {"fee(input, ~D[2026-12-27])", "true"},
              {"fetch_refund(input)", "{:ok, 5}"},
              {"fetch_refund(input)", ":other"}
            ] do
          {"""
           def run(input) do
             case Typed.#{call} do
               #{value} -> 1
               _ -> 2
             end
           end
           """, "will never match"}
        end

      correct = """
      def fee(day) do
        Typed.fee(%Writ.FactsTest.ItemFacts{region: :north, size: :small, gift: true, as_of: day})
      end

      def built(input), do: Typed.fee(%{item: input, on: ~D[2026-12-27]}) + 1

      def refund(input) do
        case Typed.fetch_refund(input) do
          {:ok, true} -> 1
          {:ok, false} -> 2
          :uncovered -> 3
          :not_applicable -> 4
        end
      end
      """

      wrong = bad_facts ++ impossible
      [clean | warnings] = caller_warnings(dir, [correct | Enum.map(wrong, &elem(&1, 0))])
      assert clean == ""

      for {{body, expected}, warning} <- Enum.zip(wrong, warnings) do
        assert warning =~ expected, "expected a warning for:\n#{body}\ngot: #{inspect(warning)}"
      end
    end

    test "decisions can't take the names of the policy's functions" do
      for decisions <- [
            [explain: {:scalar, :boolean}],
            [fee: {:scalar, :boolean}, fetch_fee: {:scalar, :boolean}]
          ] do
        assert_raise ArgumentError, ~r/would clash/, fn ->
          Writ.compile(ItemFacts, [{"items.md", @source}],
            approved: @approved,
            decisions: decisions
          )
        end
      end
    end
  end

  test "the 2026 example's price bands keep their boundaries" do
    for {cents, band} <- [
          {0, :under_100},
          {9_999, :under_100},
          {10_000, :at_100_through_175},
          {17_500, :at_100_through_175},
          {17_501, :over_175_through_2500},
          {250_000, :over_175_through_2500},
          {250_001, :over_2500}
        ] do
      assert HolidayFacts.price_band(holiday(cents)) == band
    end

    assert Holiday.fetch_holiday_treatment(holiday(9_999)) == {:ok, :holiday_exempt}
    assert Holiday.fetch_holiday_treatment(holiday(10_000)) == {:ok, :ordinary}
  end

  defp holiday(cents),
    do: %{
      region: "TX",
      tax_code: :school_supplies,
      purpose: :personal,
      cents: cents,
      on: ~D[2026-08-08]
    }

  defp policy,
    do:
      Writ.compile!(ItemFacts, [{"items.md", @source}],
        approved: @approved,
        decisions: @decisions
      )

  defp compile_facts(entries) do
    name = "Writ.FactsTest.Bad#{System.unique_integer([:positive])}"

    Code.compile_string("""
    defmodule #{name} do
      use Writ.Facts
      facts_from n do
        #{entries}
      end
    end
    """)
  end
end
