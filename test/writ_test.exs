defmodule WritTest do
  use ExUnit.Case, async: true

  defmodule Facts do
    use Writ.Schema,
      fields: [region: [:north, :south], kind: [:hoa, :association], setting: [:remote, :in_room]]
  end

  @approved [region: [:north, :south], kind: [:hoa, :association], setting: [:remote, :in_room]]
  @decisions [
    practice_window: {:scalar, :non_neg_integer},
    ballot_access: {:scalar, {:enum, [:member_link, :staff_review]}},
    notice_channels: {:collect, {:enum, [:email, :paper, :portal]}}
  ]
  @opts [approved: @approved, decisions: @decisions]
  @common File.read!(Path.join(__DIR__, "fixtures/common.md"))
  @north File.read!(Path.join(__DIR__, "fixtures/north.md"))
  @sources [{"fixtures/common.md", @common}, {"fixtures/north.md", @north}]

  defmodule Compiled do
    @writs ["fixtures/common.md", "fixtures/north.md"]
    use Writ,
      facts: Facts,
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

  defmodule ExpandedFacts do
    use Writ.Schema,
      fields: [
        region: [:north, :south],
        kind: [:hoa, :association, :cooperative],
        setting: [:remote, :in_room]
      ]
  end

  test "reference, emitted module, and checked entry point agree on all enum combinations around changes" do
    policy = Writ.compile!(Facts, @sources, @opts)

    for region <- [:north, :south],
        kind <- [:hoa, :association],
        setting <- [:remote, :in_room],
        date <- [~D[2027-06-30], ~D[2027-07-01], ~D[2027-07-02]],
        decision <- Keyword.keys(@decisions) do
      facts = %Facts{region: region, kind: kind, setting: setting, as_of: date}
      expected = Writ.decide(policy, decision, facts)

      assert Compiled.decide(decision, facts) == expected
      assert Compiled.decide_checked(decision, facts) == expected
    end

    assert Compiled.revision() == policy.revision
  end

  test "effective dates and agreeing rows surface evidence" do
    assert {:ok, %{status: :decided, value: 5, evidence: [%{rule: "north-old"}]}} =
             Compiled.decide(:practice_window, facts(~D[2027-06-30]))

    assert {:ok,
            %{
              status: :decided,
              value: 7,
              evidence: [%{rule: "north-guide"}, %{rule: "north-new"}]
            }} =
             Compiled.decide(:practice_window, facts(~D[2027-07-01]))
  end

  test "explicit gaps, inapplicability, zero, fallback and collected evidence are distinct" do
    assert {:ok, %{status: :decided, value: 0}} =
             Compiled.decide(:practice_window, %{facts() | setting: :in_room})

    assert {:ok, %{status: :uncovered, value: nil}} =
             Compiled.decide(:practice_window, %{facts() | region: :south})

    assert {:ok, %{status: :not_applicable, value: nil}} =
             Compiled.decide(:practice_window, %{facts() | kind: :association})

    assert {:ok, %{status: :decided, value: :staff_review, evidence: [%{rule: "ballot-review"}]}} =
             Compiled.decide(:ballot_access, %{facts() | region: :south})

    assert {:ok, %{status: :decided, value: [:email, :portal], evidence: evidence}} =
             Compiled.decide(:notice_channels, facts())

    assert Enum.map(evidence, & &1.rule) == [
             "north-remote-email",
             "north-remote-portal",
             "remote-email"
           ]
  end

  test "drafts can be compared without replacing the compiled revision" do
    draft =
      @north
      |> String.replace("| 7 |", "| 9 |")
      |> then(&Writ.compile!(Facts, put_north(&1), @opts))

    assert {:ok, %{value: 9, revision: new}} = Writ.decide(draft, :practice_window, facts())
    assert {:ok, %{value: 7, revision: old}} = Compiled.decide(:practice_window, facts())
    refute old == new
    assert Writ.compile!(Facts, Enum.reverse(@sources), @opts).revision == old
  end

  test "compilation rejects accidental coverage gaps and points to a witness" do
    damaged = String.replace(@common, ~r/^\| practice-review .+\R/m, "")

    assert {:error, diagnostic} =
             Writ.compile(Facts, [{"common.md", damaged}, {"north.md", @north}], @opts)

    assert diagnostic.code == :coverage_gap
    assert Exception.message(diagnostic) =~ "practice_window (region=south, kind=hoa"
  end

  test "conflicting outputs report the input and both rows" do
    damaged =
      String.replace(@north, "| 7 | updated North handbook", "| 9 | updated North handbook")

    assert {:error, diagnostic} = Writ.compile(Facts, put_north(damaged), @opts)
    assert diagnostic.code == :conflicting_rules
    assert Exception.message(diagnostic) =~ "as_of=2027-07-01"
    assert Exception.message(diagnostic) =~ "north-guide=9"
    assert Exception.message(diagnostic) =~ "north-new=7"
  end

  test "the policy must acknowledge a new enum even when a wildcard would cover it" do
    assert {:error, diagnostic} = Writ.compile(ExpandedFacts, @sources, @opts)
    assert diagnostic.code == :domain_drift
    assert Exception.message(diagnostic) =~ "added [:cooperative]"

    approved = Keyword.update!(@approved, :kind, &(&1 ++ [:cooperative]))
    policy = Writ.compile!(ExpandedFacts, @sources, Keyword.put(@opts, :approved, approved))

    facts = %ExpandedFacts{
      region: :north,
      kind: :cooperative,
      setting: :remote,
      as_of: ~D[2027-07-01]
    }

    assert {:ok, %{status: :uncovered}} = Writ.decide(policy, :practice_window, facts)
  end

  test "the runtime boundary rejects unknown decisions, invalid structs, enum values and dates" do
    policy = Writ.compile!(Facts, @sources, @opts)

    for invalid <- [
          Map.from_struct(facts()),
          %{facts() | kind: :other},
          %{facts() | as_of: %{~D[2027-07-01] | month: 14}}
        ] do
      assert Writ.decide(policy, :practice_window, invalid) == {:error, :invalid_facts}
      assert Compiled.decide_checked(:practice_window, invalid) == {:error, :invalid_facts}
    end

    assert Writ.decide(policy, :unknown, facts()) == {:error, :unknown_decision}
    assert Compiled.decide_checked(:unknown, facts()) == {:error, :unknown_decision}
  end

  test "strict Markdown rejects extra cells and reports their source line" do
    damaged =
      String.replace(
        @north,
        "| 5 | fictional North policy r1 |",
        "| 5 | fictional North policy r1 | extra |"
      )

    assert {:error, %Writ.Diagnostic{code: :invalid_row, source: "fixtures/north.md", line: 7}} =
             Writ.compile(Facts, put_north(damaged), @opts)
  end

  test "strict Markdown reads all of a file or none of it" do
    north = String.trim_trailing(@north)

    for {markdown, detail} <- [
          {north <> "\n\n# SOUTH", "a file has one scope"},
          {north <> "\nlast | row |", "a table's rows start with |"}
        ] do
      line = markdown |> String.split("\n") |> length()
      assert {:error, diagnostic} = Writ.compile(Facts, put_north(markdown), @opts)
      assert %{source: "fixtures/north.md", line: ^line} = diagnostic
      assert diagnostic.detail =~ detail
    end
  end

  test "strict Markdown rejects duplicate rule identifiers" do
    damaged = String.replace(@north, "north-guide", "north-new")

    assert {:error, %Writ.Diagnostic{code: :duplicate_rule, source: "fixtures/north.md", line: 9}} =
             Writ.compile(Facts, put_north(damaged), @opts)
  end

  test "fenced Markdown is ignored and a second active table is rejected" do
    extra = "\n| extra | hoa | remote | * | * | 42 | example |\n"

    fenced = @north <> "\n```markdown\n## practice_window\n" <> extra <> "```\n"
    policy = Writ.compile!(Facts, put_north(fenced), @opts)
    assert {:ok, %{value: 7}} = Writ.decide(policy, :practice_window, facts())

    assert {:error, %Writ.Diagnostic{code: :invalid_table}} =
             Writ.compile(Facts, put_north(@north <> extra), @opts)
  end

  test "the generated source can be compiled independently and preserves results" do
    policy = Writ.compile!(Facts, @sources, @opts)
    source = Writ.emit_source(policy, WritTest.EmittedPreview)
    assert source =~ "@spec decide("
    assert source =~ "%WritTest.Facts{"
    assert source =~ "defp writ_resolve("
    Code.compile_string(source)

    assert apply(WritTest.EmittedPreview, :decide, [:practice_window, facts()]) ==
             Compiled.decide(:practice_window, facts())
  end

  test "the compiler rejects a removed generated resolver and a removed date band" do
    policy = Writ.compile!(Facts, @sources, @opts)

    for {name, removed, diagnostic} <- [
          {WritTest.BrokenResolver, :writ_resolve, "Writ emitted resolver mismatch"},
          {WritTest.BrokenBand, :writ_band, "Writ emitted date-band mismatch"}
        ] do
      {:__block__, meta, definitions} = Writ.Emitter.ast(policy)
      at = Enum.find_index(definitions, &match?({:defp, _, [{^removed, _, _} | _]}, &1))

      at =
        if at == nil do
          Enum.find_index(
            definitions,
            &match?({:defp, _, [{:when, _, [{^removed, _, _} | _]} | _]}, &1)
          )
        else
          at
        end

      body = {:__block__, meta, List.delete_at(definitions, at)}
      module = quote(do: defmodule(unquote(name), do: unquote(body)))

      assert_raise CompileError, ~r/#{diagnostic}/, fn -> Code.compile_quoted(module) end
    end
  end

  test "the compiler rejects a generated resolver with the wrong outcome" do
    policy = Writ.compile!(Facts, @sources, @opts)
    {:__block__, meta, definitions} = Writ.Emitter.ast(policy)

    {key, result} =
      Enum.find(Writ.Policy.cases(policy), fn {_, result} -> result.value == 7 end)

    head = Macro.escape(key)
    at = Enum.find_index(definitions, &match?({:defp, _, [{:writ_resolve, _, [^head]}, _]}, &1))
    [evidence | _] = result.evidence

    for {changed, index} <-
          Enum.with_index([
            Macro.escape(%{result | value: 8}),
            Macro.escape(%{result | status: :uncovered, value: nil}),
            Macro.escape(%{result | revision: "other"}),
            Macro.escape(%{result | evidence: [%{evidence | line: evidence.line + 1}]}),
            quote(do: Map.put(unquote(Macro.escape(result)), :value, 7))
          ]) do
      clause = quote(do: defp(writ_resolve(unquote(head)), do: unquote(changed)))
      body = {:__block__, meta, List.replace_at(definitions, at, clause)}
      name = Module.concat(WritTest, "WrongOutcome#{index}")
      module = quote(do: defmodule(unquote(name), do: unquote(body)))

      error = assert_raise CompileError, fn -> Code.compile_quoted(module) end
      assert error.description =~ "Writ emitted outcome mismatch for #{inspect(key)}"
    end
  end

  test "exported source with an edited outcome doesn't compile" do
    policy = Writ.compile!(Facts, @sources, @opts)
    source = Writ.emit_source(policy, WritTest.EditedPreview)
    [before, resolvers] = String.split(source, "defp writ_resolve(", parts: 2)
    edited = String.replace(resolvers, "value: 7", "value: 8", global: false)
    assert edited != resolvers

    assert_raise CompileError, ~r/outcome mismatch/, fn ->
      Code.compile_string(before <> "defp writ_resolve(" <> edited)
    end
  end

  defp put_north(north), do: [{"fixtures/common.md", @common}, {"fixtures/north.md", north}]

  defp facts(date \\ ~D[2027-07-01]),
    do: %Facts{region: :north, kind: :hoa, setting: :remote, as_of: date}
end
