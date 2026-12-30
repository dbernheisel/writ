# Lynx reads a module's code from its file, so these are compiled to one.
billing = File.read!(Path.expand("fixtures/billing.ex", __DIR__))
ebin = Path.join(System.tmp_dir!(), "writ_guarantees_#{System.pid()}")
File.mkdir_p!(ebin)
Code.prepend_path(ebin)
ExUnit.after_suite(fn _ -> File.rm_rf!(ebin) end)

compile = fn source ->
  debug_info = Code.get_compiler_option(:debug_info)
  Code.put_compiler_option(:debug_info, true)

  for {module, binary} <- Code.compile_string(source) do
    File.write!(Path.join(ebin, "#{module}.beam"), binary)
    :code.purge(module)
    :code.delete(module)
  end

  Code.put_compiler_option(:debug_info, debug_info)
end

compile.(billing)

mistakes = [
  {"      :uncovered -> :review\n", ""},
  {"when asked > paid, do: paid", "when asked > paid, do: asked"},
  {"def next(:open, :void), do: :void",
   "def next(:open, :void), do: :void\n  def next(:void, :pay), do: :paid"},
  {"{:clerk, :send} -> true", "{:clerk, :void} -> true"},
  {"def status(3), do: :void", "def status(3), do: :paid"}
]

mistakes
|> Enum.reduce(billing, fn {right, wrong}, source ->
  true = source =~ right
  String.replace(source, right, wrong)
end)
|> String.replace("Fixtures.Billing", "Fixtures.BadBilling")
|> compile.()

defmodule Writ.GuaranteeCase.BillingTest do
  @writs "../examples/guarantees/billing.md"
  use Writ.GuaranteeCase,
    module: Writ.Fixtures.Billing,
    report: false,
    async: true

  def values(:event), do: [:send, :pay, :void, :refund]
end

defmodule Writ.GuaranteeCase.BadBilling do
  use Writ.GuaranteeCase,
    module: Writ.Fixtures.BadBilling,
    file: "../examples/guarantees/billing.md",
    report: false,
    register: false

  def values(:event), do: [:send, :pay, :void, :refund]
end

defmodule Writ.GuaranteeCaseTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Writ.{Diagnostic, Guarantees}
  alias Writ.Fixtures.{BadBilling, Billing}
  alias Writ.Guarantees.{Check, Proof}

  defmodule Capped do
    def fee(_kind), do: 1_000_000
    def cap(:gift), do: nil
    def cap(:card), do: 2_000_000
  end

  defmodule Owner do
    def values(:kind), do: [:member, :guest]
    def values(:cents), do: 0..5
    def values(:empty), do: []
    def values(:even), do: StreamData.map(StreamData.integer(), &(&1 * 2))
    def __writ_plan__, do: Process.get(:plan)
  end

  defp parse!(rows) do
    Guarantees.parse!("rules.md", """
    # Rules

    ## Guarantees

    | Function | For | Always |
    | --- | --- | --- |
    #{rows}
    """)
  end

  # Runs one row, and returns what is printed or the failure.
  defp run(row, opts \\ []) do
    defaults = %{module: Billing, limit: 10_000, runs: 1_000, prove: false, report: true}
    Process.put(:plan, defaults |> Map.merge(Map.new(opts)) |> Map.put(:rows, parse!(row)))
    parent = self()

    printed =
      capture_io(fn -> send(parent, {:result, Writ.GuaranteeCase.run(Owner, 0)}) end)

    receive do
      {:result, :ok} -> printed
      {:result, {:error, message}} -> {:failed, message}
    end
  end

  describe "a module with mistakes" do
    for {row, expected} <- [
          {0, ["refund(0, 1) returned 1", "should be from 0 to 0"]},
          {1,
           [
             "202 of all 606 cases fail",
             ~S|tax("NORTH", :unknown, 0) raised CaseClauseError|,
             "and 197 more"
           ]},
          {3, ["run(:void, [:pay]) returned :paid", "should be :void"]},
          {4,
           [
             "2 of all 15 cases fail",
             "may_v2?(:clerk, :send) returned false\n  should be true, as may?(:clerk, :send) is"
           ]},
          {5, ["1 of all 5 cases fail", "status(code(:void)) returned :paid"]}
        ] do
      test "fails row #{row}" do
        assert {:error, message} =
                 Writ.GuaranteeCase.run(Writ.GuaranteeCase.BadBilling, unquote(row))

        for part <- unquote(expected), do: assert(message =~ part)
        refute message =~ "proven"
      end
    end

    test "passes the row that no mistake touches" do
      assert Writ.GuaranteeCase.run(Writ.GuaranteeCase.BadBilling, 6) == :ok
    end
  end

  describe "proofs" do
    @describetag timeout: 600_000

    test "cover every integer" do
      assert run(
               "| refund(paid, asked) | paid: integer from 0, asked: integer | result is from 0 to paid |",
               prove: true
             ) =~ "proven for all values"

      assert run(
               "| fee(cents, kind) | cents: integer from 0, kind: kind | result is from 0 to cents + 50 |",
               prove: true
             ) =~ "proven for all values"
    end

    test "say when they don't succeed" do
      square = "| square(value) | value: integer | result is at least 0 |"

      assert run(square, prove: true) =~
               "sampled with 1000 random values, not proven: Lean couldn't"

      assert {:failed, message} = run(square, prove: :required)
      assert message =~ "not proven: Lean couldn't prove it"

      assert run("| countdown(days) | days: integer from 0 | result is 0 |",
               prove: true,
               runs: 50
             ) =~
               "sampled with 50 random values, not proven: Writ.Fixtures.Billing.countdown/1 calls itself"
    end

    # Sampling finds it first, so the proof is asked for directly.
    test "never succeed for what isn't so" do
      for row <- [
            "| refund(paid, asked) | paid: integer from 0, asked: integer | result is from 0 to paid |",
            "| fee(cents, :guest) | cents: integer | result is from 0 to cents + 50 |"
          ] do
        [row] = parse!(row)
        assert Proof.fits(row) == :ok
        assert Proof.prove(row, BadBilling, Owner) == {:error, "Lean couldn't prove it"}
      end
    end
  end

  test "samples what is endless, and shrinks what it finds" do
    assert run("| label(name) | name: string | result is string |") =~
             "sampled with 1000 random values, not proven: prove: false; it has endless cases"

    assert {:failed, message} = run("| square(value) | value: integer | result is at most 100 |")
    assert message =~ ~r/square\(-?1\d\) returned/

    assert {:failed, message} = run("| label(name) | name: string | result is \"Customer: \" |")
    assert message =~ "rules.md:7: label(name)"

    assert run("| square(value) | value: even | result is at least 0 |") =~ "sampled"
  end

  test "samples more cases than the limit, and says so" do
    row = "| fee(cents, kind) | cents: cents, kind: kind | result is from 0 to 55 |"
    assert run(row) =~ "checked all 12 cases"
    assert run(row, limit: 11) =~ "it has 12 cases, more than the limit of 11"
    assert run(row, limit: 11, prove: :required) =~ "proven for all values"

    assert {:failed, message} =
             run("| label(name) | name: string | result is string |", prove: :required)

    assert message =~ "not proven: no argument is an integer. It's required by prove: :required"
  end

  test "checks each kind of statement" do
    for {row, true?} <- [
          {"| code(status) | status: :draft, :open | result is from 0 to 1 |", true},
          {"| code(status) | status: :draft, :open | result is at least 1 |", false},
          {"| code(status) | status: :draft, :open | result is one of 0, 1 |", true},
          {"| code(status) | status: :draft, :open | result is one of 0, 2 |", false},
          {"| code(status) | status: :draft, :open | result is never 2 and result is an integer |",
           true},
          {"| code(status) | status: :draft, :open | result is never 1 |", false},
          {"| code(status) | status: :nothing | raises FunctionClauseError |", true},
          {"| code(status) | status: :draft | raises FunctionClauseError |", false},
          {"| code(status) | status: :nothing | doesn't raise |", false},
          {"| code(status) | status: :draft | doesn’t raise |", true},
          {"| tax(\"NORTH\", :physical, cents) | cents: 100 | result is {:ok, 8} |", true},
          {"| tax(\"NORTH\", :physical, cents) | cents: 100 | result is {:ok, 8.0} |", false},
          {"| tax(\"NORTH\", :physical, cents) | cents: 100 | result is {:ok, _, _} |", false},
          # An atom is larger than any number, but isn't one.
          {"| may?(role, :pay) | role: :admin | result is at least 0 |", false},
          {"| square(value) | value: `integer from -3 to 3` | result is value * value |", true},
          {"| total(cents) | cents: list of up to 2 1, 2 | result is at most 4 |", true}
        ] do
      result = run(row)
      assert is_binary(result) == true?, "#{row}: #{inspect(result)}"
    end
  end

  test "a limit that isn't a number doesn't hold" do
    assert is_binary(
             run("| fee(kind) | kind: :card | result is at most cap(kind) |", module: Capped)
           )

    for row <- ["result is at most cap(kind)", "result is from 0 to cap(kind)"] do
      assert {:failed, message} = run("| fee(kind) | kind: :gift | #{row} |", module: Capped)
      assert message =~ "can't be compared: cap(:gift) is nil, not a number"
    end
  end

  test "a row without its first | is an error, not left out" do
    error =
      assert_raise Diagnostic, fn ->
        parse!("| f(1) | | result is 0 |\nf(2) | | result is 0 |")
      end

    assert error.line == 8
    assert error.detail =~ "a table's rows start with |"
  end

  test "counts and lists every combination" do
    domains = [
      a: {:values, [1, 2]},
      b: {:integer, 0, 2},
      c: {:list, {:values, [:x, :y]}, 2}
    ]

    assert Check.count(domains) == 42
    assert domains |> Check.every() |> Enum.uniq() |> length() == 42
    assert Check.count(a: {:list, {:values, Enum.to_list(1..9)}, 1_000_000}) > 1_000_000_000
    assert Check.count(a: {:integer, 0, nil}, b: {:values, [1]}) == :infinite
  end

  test "names that values/1 has to give" do
    assert {:failed, message} = run("| square(value) | value: nothing | result is 0 |")
    assert message =~ "rules.md:7: nothing isn't a type, and values(:nothing) isn't defined"
    assert {:failed, message} = run("| square(value) | value: empty | result is 0 |")
    assert message =~ "values(:empty) is empty, so nothing would be checked"
  end

  test "reports a cell that doesn't fit at its line" do
    for {row, message} <- [
          {"| refund(paid) | | result is 0 |", "For doesn't say what paid can be"},
          {"| f(a) | a: integer, b: integer | result is 0 |", "For has b, but f(a) doesn't"},
          {"| f(a) | a: integer, a: integer | result is 0 |", "For has a twice"},
          {"| f(a) | a: integer | result is b |", "Always has b, but f(a) doesn't"},
          {"| f(a) | a: integer above 3 | result is 0 |", "expected integer, integer from A"},
          {"| f(a) | a: integer from 3 to 1 | result is 0 |", "expected integer, integer from A"},
          {"| f(a) | a: Enum.map(1) | result is 0 |", "expected integer, boolean, string"},
          {"| f(a) | a is integer | result is 0 |", "expected what each argument can be"},
          {"| f(a) | a: integer | it works |", "expected result is X"},
          {"| f(a) | a: integer | result is fn -> 1 end |", "expected values, arguments"},
          {"| f(a) | a: integer | result is from :a to :b |", "expected a number"},
          {"| f | | result is 0 |", "expected a function such as"},
          {"| f(a) | a: integer |", "expected three cells"}
        ] do
      error = assert_raise Diagnostic, fn -> parse!(row) end
      assert {error.source, error.line} == {"rules.md", 7}
      assert error.detail =~ message
    end

    assert_raise Diagnostic, "rules.md: expected a ## Guarantees section", fn ->
      Guarantees.parse!("rules.md", "# Rules\n```\n## Guarantees\n```\n")
    end
  end

  test "a function that doesn't exist is an error when the test compiles" do
    path = Path.join(System.tmp_dir!(), "writ_missing_#{System.unique_integer([:positive])}.md")
    on_exit(fn -> File.rm(path) end)

    File.write!(path, """
    ## Guarantees
    | Function | For | Always |
    | --- | --- | --- |
    | code(status) | status: :draft | same as cod(status) |
    """)

    error =
      assert_raise Diagnostic, fn ->
        Writ.GuaranteeCase.plan!([module: Billing, file: path], __ENV__)
      end

    assert error.line == 4
    assert error.detail == "Writ.Fixtures.Billing.cod/1 is undefined or private"
  end

  test "lists the structs that a policy's fields allow" do
    defmodule Sale do
      defstruct [:region, :nexus, :cents]
    end

    assert [%{region: "NORTH", nexus: :none, cents: 5} | _] =
             all =
             Writ.GuaranteeCase.facts(Sale, [region: ["NORTH", "SOUTH"], nexus: [:none, :some]],
               cents: 5
             )

    assert length(all) == 4
  end
end
