defmodule Writ.CallersTest do
  use ExUnit.Case, async: true

  # Each test builds a small Mix project that uses Writ from the code path, so
  # it needs no dependencies and runs the compiler as an application would.
  @moduletag :tmp_dir

  @policy """
  # COMMON

  ## treatment

  | Rule | Nexus | From | Until | Output | Evidence |
  | --- | --- | --- | --- | --- | --- |
  | t-none | none | * | * | no_collection | x |
  | t-physical | physical | * | * | standard | x |

  ## open

  | Rule | Nexus | From | Until | Output | Evidence |
  | --- | --- | --- | --- | --- | --- |
  | o-none | none | * | * | false | x |
  | o-physical | physical | * | * | true | x |

  ## refund

  | Rule | Nexus | From | Until | Output | Evidence |
  | --- | --- | --- | --- | --- | --- |
  | r-none | none | * | * | uncovered | x |
  | r-physical | physical | * | * | true | x |

  ## fee

  | Rule | Nexus | From | Until | Output | Evidence |
  | --- | --- | --- | --- | --- | --- |
  | f-none | none | * | * | 0 | x |
  | f-physical | physical | * | * | 5 | x |
  """

  @policy_module """
  defmodule Sale do
    defstruct [:region, :nexus]
  end

  defmodule Pol do
    fields = [region: [:north], nexus: [:none, :physical]]

    use Writ,
      facts: Sale,
      files: ["policy.md"],
      fields: fields,
      approved: fields,
      decisions: [
        treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}},
        open: {:scalar, :boolean},
        refund: {:scalar, :boolean},
        fee: {:scalar, :non_neg_integer}
      ]

    # OWN
  end
  """

  defp project(dir, config \\ "") do
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Shop.MixProject do
      use Mix.Project

      def project do
        [app: :shop, version: "0.1.0", compilers: Mix.compilers() ++ [:writ]#{config}]
      end
    end
    """)

    File.write!(Path.join(dir, "lib/policy.md"), @policy)
    File.write!(Path.join(dir, "lib/pol.ex"), @policy_module)
  end

  defp caller(dir, body), do: File.write!(Path.join(dir, "lib/caller.ex"), body)

  defp compile(dir, args \\ []) do
    ebin = Path.dirname(to_string(:code.which(Writ)))
    env = [{"MIX_ENV", "dev"}, {"MIX_BUILD_PATH", nil}, {"MIX_EXS", nil}]

    System.cmd("elixir", ["-pa", ebin, "-S", "mix", "compile", "--no-prune-code-paths" | args],
      cd: dir,
      env: env,
      stderr_to_stdout: true
    )
  end

  test "a case that misses an outcome fails, also when only the policy changed", %{tmp_dir: dir} do
    project(dir)

    caller(dir, """
    defmodule Caller do
      def direct(facts, day) do
        case Pol.treatment(facts, day) do
          :no_collection -> 1
          :standard -> 2
        end
      end
    end
    """)

    assert {_, 0} = compile(dir)

    path = Path.join(dir, "lib/policy.md")

    changed =
      String.replace(
        @policy,
        "| t-physical | physical | * | * | standard",
        "| t-physical | physical | * | * | holiday_exempt"
      )

    refute changed == @policy
    File.write!(path, changed)

    {output, status} = compile(dir)
    assert status == 1

    assert output =~
             "lib/caller.ex:3: Pol.treatment/2 can return :holiday_exempt, but this case doesn't handle it"

    # Nothing is left to compile, but the caller is still wrong.
    assert {_, 1} = compile(dir)

    File.write!(path, @policy)
    assert {_, 0} = compile(dir)
  end

  test "finds each way of writing a case and accepts complete ones", %{tmp_dir: dir} do
    project(dir)

    caller(dir, """
    defmodule Caller do
      def piped(facts, day) do
        facts
        |> Pol.treatment(day)
        |> case do
          :standard -> 1
        end
      end

      def variable(facts, day) do
        found = Pol.fetch_refund(facts, day)
        fn -> case found do
          {:ok, true} -> 1
          {:ok, _} -> 2
        end end
      end

      def rebound(facts, day) do
        found = Pol.treatment(facts, day)
        found = found == :standard
        case found do
          true -> 1
          false -> 2
        end
      end

      def integer(facts, day) do
        case Pol.fee(facts, day) do
          0 -> :free
          5 -> :paid
        end
      end

      def guarded(facts, day) do
        case Pol.treatment(facts, day) do
          value when value in [:no_collection, :standard] -> value
        end
      end

      def complete(facts, day) do
        case Pol.fetch_refund(facts, day) do
          {:ok, refund?} when is_boolean(refund?) -> refund?
          :uncovered -> false
        end
      end

      def macros(facts, day) do
        if Pol.open(facts, day), do: 1, else: 2
        Pol.open(facts, day) and match?(:standard, Pol.treatment(facts, day))
      end

      def catch_all(facts, day) do
        case Pol.treatment(facts, day) do
          :standard -> 1
          _ -> 2
        end
      end

      def unknown(facts, day, wanted) do
        case Pol.treatment(facts, day) do
          ^wanted -> 1
          :standard -> 2
        end
      end
    end
    """)

    {output, 1} = compile(dir)
    lines = for "error: " <> text <- String.split(output, "\n"), do: text

    assert Enum.sort(lines) == [
             "lib/caller.ex:12: Pol.fetch_refund/2 can return :uncovered, but this case doesn't handle it",
             "lib/caller.ex:28: Pol.fee/2 can return any integer, but this case doesn't handle it",
             "lib/caller.ex:5: Pol.treatment/2 can return :no_collection, but this case doesn't handle it"
           ]

    assert for("warning: lib/caller.ex" <> text <- String.split(output, "\n"), do: text) == [
             ":60: couldn't check that this case handles :no_collection from Pol.treatment/2"
           ]
  end

  test "warns about catch-all clauses on request", %{tmp_dir: dir} do
    project(dir, ", writ: [catch_all: :warn]")

    caller(dir, """
    defmodule Caller do
      def catch_all(facts, day) do
        case Pol.treatment(facts, day) do
          :standard -> 1
          _ -> 2
        end
      end

      def macros(facts, day) do
        if Pol.open(facts, day), do: 1, else: 2
        match?(:standard, Pol.treatment(facts, day))
      end
    end
    """)

    {output, 0} = compile(dir)

    assert for("warning: " <> text <- String.split(output, "\n"), do: text) == [
             "lib/caller.ex:5: only a catch-all clause handles :no_collection from Pol.treatment/2"
           ]

    assert {_, 1} = compile(dir, ["--warnings-as-errors"])
  end

  test "a function that the policy module replaced isn't checked", %{tmp_dir: dir} do
    project(dir)

    File.write!(
      Path.join(dir, "lib/pol.ex"),
      String.replace(@policy_module, "# OWN", "def treatment(_facts, _day), do: :mine")
    )

    caller(dir, """
    defmodule Caller do
      def own(facts, day) do
        case Pol.treatment(facts, day) do
          :mine -> 1
        end
      end
    end
    """)

    assert {_, 0} = compile(dir)
  end
end
