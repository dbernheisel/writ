defmodule Writ.SourceTest do
  use ExUnit.Case, async: true

  # Which Markdown a module's @writs names. That each kind of module reads it is tested with them.

  defmodule Facts do
    use Writ.Schema,
      fields: [region: [:north, :south], kind: [:hoa, :association], setting: [:remote, :in_room]]
  end

  @fixtures Path.expand("fixtures", __DIR__)

  defp policy(above, options \\ "") do
    name = "Writ.SourceTest.P#{System.unique_integer([:positive])}"

    [{module, _}] =
      Code.compile_string(
        """
        defmodule #{name} do
          #{above}
          use Writ, #{options}
            facts: Writ.SourceTest.Facts,
            approved: [
              region: [:north, :south],
              kind: [:hoa, :association],
              setting: [:remote, :in_room]
            ],
            decisions: [
              practice_window: {:scalar, :non_neg_integer},
              ballot_access: {:scalar, {:enum, [:member_link, :staff_review]}},
              notice_channels: {:collect, {:enum, [:email, :paper, :portal]}}
            ]
        end
        """,
        Path.join(@fixtures, "policy.ex")
      )

    module
  end

  test "@writs does what files: does" do
    both = ~s(["common.md", "north.md"])
    one = policy(~s(@writs "common.md"))
    assert policy("@writs #{both}").revision() == policy("", "files: #{both},").revision()
    assert one.revision() == policy("", ~s(files: ["common.md"],)).revision()
    refute one.revision() == policy("@writs #{both}").revision()

    # The option is for a module that uses Writ twice.
    {module, [unused]} =
      Code.with_diagnostics(fn -> policy(~s(@writs "none.md"), "files: #{both},") end)

    assert module.revision() == policy("@writs #{both}").revision()
    assert unused.message =~ "@writs was set but never used"
  end

  test "a missing or wrong name says what to write" do
    assert_raise ArgumentError,
                 ~s(name the policy's files with @writs ["common.md"] above use Writ),
                 fn ->
                   policy("")
                 end

    for {above, message} <- [
          {"", ~s(name the Markdown file with @writs "file.md" above use Writ.Protocol)},
          {~s(@writs ["a.md", "b.md"]), ~s(use Writ.Protocol takes one Markdown file, got 2)}
        ] do
      assert_raise ArgumentError, message, fn ->
        Code.compile_string("""
        defmodule Writ.SourceTest.Server do
          #{above}
          use Writ.Protocol, process: :cart
        end
        """)
      end
    end
  end

  test "Markdown in the module decides the same as in files" do
    common = File.read!(Path.join(@fixtures, "common.md"))
    north = File.read!(Path.join(@fixtures, "north.md"))
    inline = &"~WRIT\"\"\"\n#{&1}\n\"\"\""
    files = policy(~s(@writs ["common.md", "north.md"]))

    both = policy("import Writ.Sigil\n@writs [#{inline.(common)}, #{inline.(north)}]")
    mixed = policy(~s(import Writ.Sigil\n@writs ["common.md", #{inline.(north)}]))
    moved = policy("import Writ.Sigil\n\n\n\n@writs [#{inline.(common)}, #{inline.(north)}]")

    for facts <- Writ.GuaranteeCase.facts(Facts, :all, as_of: ~D[2026-08-01]),
        decision <- [:practice_window, :ballot_access, :notice_channels] do
      {:ok, expected} = files.decide(decision, facts)

      for module <- [both, mixed] do
        assert {:ok, result} = module.decide(decision, facts)
        assert {result.status, result.value} == {expected.status, expected.value}

        assert Enum.map(result.evidence, & &1.rule) == Enum.map(expected.evidence, & &1.rule)
      end
    end

    assert moved.revision() == both.revision()

    line = fn module ->
      {:ok, %{evidence: [evidence | _]}} =
        module.decide(
          :ballot_access,
          struct!(Facts, region: :south, kind: :hoa, setting: :remote, as_of: ~D[2026-08-01])
        )

      assert evidence.source =~ "policy.ex"
      evidence.line
    end

    # The module, the import, and the sigil come first in the first one.
    row = common |> String.split("\n") |> Enum.find_index(&(&1 =~ "ballot-review"))
    assert line.(both) == row + 4
    assert line.(moved) == row + 7
  end

  test "a mistake in the module's Markdown points at its line" do
    error =
      assert_raise Writ.Diagnostic, fn ->
        policy("import Writ.Sigil\n@writs ~WRIT\"\"\"\n# COMMON\n\n## nothing\n\"\"\"")
      end

    assert {error.source, error.line} ==
             {Path.relative_to_cwd(Path.join(@fixtures, "policy.ex")), 6}
  end

  test "a string is never Markdown" do
    assert_raise ArgumentError, ~r/a string names a file; .* write ~WRIT/, fn ->
      policy(~S(@writs "# COMMON\n\n## practice_window"))
    end
  end

  defmodule InlineGuarantees do
    import Writ.Sigil

    @writs ~WRIT"""
    ## Guarantees

    | Function | For                   | Always               |
    | -------- | --------------------- | -------------------- |
    | abs(n)   | n: integer from -5 to 5 | result is at least 0 |
    """
    use Writ.GuaranteeCase, module: Kernel, report: false, register: false
  end

  test "a table of guarantees can be in the test" do
    [%{name: name}] = InlineGuarantees.__ex_unit__().tests
    assert apply(InlineGuarantees, name, [%{}]) == :ok
    [row] = InlineGuarantees.__writ_plan__().rows
    line = __ENV__.file |> File.stream!() |> Enum.find_index(&(&1 =~ "| abs(n)"))
    assert {row.source, row.line} == {Path.relative_to_cwd(__ENV__.file), line + 1}
  end
end
