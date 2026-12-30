defmodule Writ.ProtocolTest do
  use ExUnit.Case, async: true

  alias Writ.Protocol
  alias Writ.Protocol.{Mermaid, Report}

  defmodule Facts do
    use Writ.Schema, fields: [region: [:north, :south], kind: [:hoa, :association]]
  end

  defmodule Policy do
    @fields [region: [:north, :south], kind: [:hoa, :association]]
    @common """
    # COMMON

    ## access

    | Rule | Kind | From | Until | Output | Evidence |
    | --- | --- | --- | --- | --- | --- |
    | access-hoa | hoa | * | * | open | example |
    | access-association | association | * | * | uncovered | example |

    ## notice

    | Rule | Kind | From | Until | Output | Evidence |
    | --- | --- | --- | --- | --- | --- |
    | notice-hoa | hoa | * | * | uncovered | example |
    | notice-association | association | * | * | not_applicable | example |

    ## channel

    | Rule | Kind | From | Until | Output | Evidence |
    | --- | --- | --- | --- | --- | --- |
    | channel-all | * | * | * | email | example |

    ## limit

    | Rule | Kind | From | Until | Output | Evidence |
    | --- | --- | --- | --- | --- | --- |
    | limit-all | * | * | * | 3 | example |
    """

    policy =
      Writ.compile!(Facts, [{"common.md", @common}],
        approved: @fields,
        decisions: [
          access: {:scalar, {:enum, [:open, :closed]}},
          notice: {:scalar, {:enum, [:sent]}},
          channel: {:scalar, {:enum, [:email]}},
          limit: {:scalar, :non_neg_integer}
        ]
      )

    Code.eval_quoted(Writ.Emitter.ast(policy), [], __ENV__)
  end

  @checkout_path Path.expand("../examples/protocols/checkout.md", __DIR__)
  @checkout File.read!(@checkout_path)

  describe "the checkout example" do
    test "passes without findings" do
      assert {:ok, %Report{findings: [], states: states}} = Protocol.check_file(@checkout_path)
      assert states > 1
    end

    test "reports an unhandled task crash with the run that reaches it" do
      assert {:error, report} = @checkout |> without("charge → crash") |> check()
      assert [finding] = report.findings
      assert finding.code == :unhandled_message
      assert finding.source == "test.md"
      assert finding.line == line_of(@checkout, "| charge | payment |")
      assert "charge crashes" in finding.trace
      assert List.last(finding.trace) =~ "to payment (charging)"
      assert Report.format(report) =~ "test.md:#{finding.line}: error: payment can receive"
    end

    test "reports an unhandled reply" do
      row =
        "| shopper | checking_out   | checkout → accepted |          |                  | waiting      |\n"

      assert {:error, report} = @checkout |> String.replace(row, "") |> check()
      assert :unhandled_reply in codes(report)
    end

    test "draws every process" do
      assert {:ok, protocol} = Protocol.parse("test.md", @checkout)
      chart = Mermaid.flowchart(protocol)

      for process <- ~w(shopper cart payment), do: assert(chart =~ "subgraph #{process}[")
      assert chart =~ ~s(payment__charging -->|"charge → crash / declined → cart"| payment__idle)
    end
  end

  describe "exploration" do
    test "finds two servers calling each other" do
      report =
        failed(
          """
          | user | client | ready, done | ready |
          | a | server | idle, busy | idle |
          | b | server | idle, busy | idle |
          """,
          """
          | go_a | cast | user | a | |
          | go_b | cast | user | b | |
          | ask_b | call | a | b | ok |
          | ask_a | call | b | a | ok |
          """,
          """
          | user | ready | | | go_a → a, go_b → b | done |
          | a | idle | go_a | | ask_b → b | busy |
          | b | idle | go_b | | ask_a → a | busy |
          | a | * | ask_a | ok | | |
          | b | * | ask_b | ok | | |
          | a | busy | ask_b → ok | | | idle |
          | b | busy | ask_a → ok | | | idle |
          """
        )

      assert %{message: message, trace: [_ | _]} = finding(report, :deadlock)
      assert message =~ "a waits for b to answer ask_b, and b waits for a to answer ask_a"
    end

    test "finds servers calling each other while something else keeps running" do
      report =
        failed(
          """
          | user | client | ready, done | ready |
          | clock | client | tick, tock | tick |
          | a | server | idle | idle |
          | b | server | idle | idle |
          """,
          """
          | go_a | cast | user | a | |
          | go_b | cast | user | b | |
          | ask_b | call | a | b | ok |
          | ask_a | call | b | a | ok |
          """,
          """
          | user | ready | | | go_a → a, go_b → b | done |
          | clock | tick | | | | tock |
          | clock | tock | | | | tick |
          | a | idle | go_a | | ask_b → b | |
          | b | idle | go_b | | ask_a → a | |
          | a | idle | ask_a | ok | | |
          | b | idle | ask_b | ok | | |
          | a | idle | ask_b → ok | | | |
          | b | idle | ask_a → ok | | | |
          """
        )

      assert %{message: message, trace: [_ | _]} = finding(report, :deadlock)
      assert message =~ "so none of them can continue"
    end

    test "finds a call that is never answered while something else keeps running" do
      rows = fn on_tick ->
        {"""
         | user | client | ready, done | ready |
         | clock | client | tick, tock | tick |
         | a | server | idle | idle |
         """,
         """
         | ask | call | user | a | ok |
         | beat | call | clock | a | ok |
         """,
         """
         | user | ready | | | ask → a | |
         | user | ready | ask → ok | | | done |
         | clock | tick | | | beat → a | tock |
         | clock | tock | beat → ok | | | tick |
         | a | idle | ask | later | | |
         | a | idle | beat | #{on_tick} | | |
         """}
      end

      {processes, messages, transitions} = rows.("ok")
      report = failed(processes, messages, transitions)
      assert %{message: message, trace: [_ | _]} = finding(report, :unanswered_call)
      assert message =~ "user can wait forever for a to answer ask"

      {processes, messages, transitions} = rows.("ok; ask → ok")
      assert {:ok, _} = check(protocol(processes, messages, transitions))
    end

    test "finds an inbox that can grow without limit" do
      report =
        failed(
          "| user | client | ready | ready |\n| a | server | idle | idle |",
          "| tick | cast | user | a | |",
          "| user | ready | | | tick → a | |\n| a | idle | tick | | | |"
        )

      assert finding(report, :unbounded_inbox)
    end

    test "finds a call to a stopped process" do
      report =
        failed(
          "| user | client | ready, closing, waiting | ready |\n| a | server | idle | idle |",
          "| quit | cast | user | a | |\n| ask | call | user | a | ok |",
          """
          | user | ready | | | quit → a | closing |
          | user | closing | | | ask → a | waiting |
          | user | waiting | ask → ok | | | |
          | a | idle | quit | | | stop |
          | a | idle | ask | ok | | |
          """
        )

      assert finding(report, :call_to_stopped)
    end

    test "notes a message that a stopped process never gets" do
      messages = "| quit | cast | boss | worker | |\n| job | cast | client | worker | |"

      markdown =
        protocol(
          "| boss | client | a, b | a |\n| client | client | a, b | a |\n| worker | server | open | open |",
          messages,
          """
          | boss | a | | | quit → worker | b |
          | client | a | | | job → worker | b |
          | worker | open | quit | | | stop |
          | worker | open | job | | | |
          """
        )

      # It can be meant, so it doesn't fail.
      assert {:ok, report} = check(markdown)
      assert [%{severity: :note, code: :lost_message} = lost] = report.findings
      assert lost.message =~ "worker can stop without ever getting job from client"
      assert lost.trace != []
    end

    test "finds a run that stops before it is finished" do
      report =
        failed(
          "| user | client | ready, done | ready |",
          "| tick | cast | user | user | |",
          "| user | done | | | | |",
          "| user | done |"
        )

      assert finding(report, :stuck).message =~ "user is not done"
    end

    test "never passes when it runs out of states" do
      assert {:error, report} = check(@checkout, max_states: 2)
      assert :state_limit in codes(report)
    end

    test "warns about unused messages and unreachable states" do
      markdown =
        @checkout
        |> String.replace("open, paying, closed", "open, paying, closed, lost")
        |> String.replace(
          "| retry    | info |",
          "| extra | info | cart | shopper | |\n| retry    | info |"
        )

      assert {:ok, report} = check(markdown)
      assert Report.errors(report) == []
      assert Enum.sort(codes(report)) == [:unreachable_state, :unused_message]
    end
  end

  describe "calls answered later" do
    @sending File.read!(Path.expand("../examples/protocols/form_sending.md", __DIR__))
    @finish "| sending  | storing   | store → crash               | await → result or elsewhere |"

    test "the form sending example passes without findings" do
      assert {:ok, %Report{findings: []}} = check(@sending)
    end

    test "forgetting to answer the waiting callers is found" do
      markdown = replace(@sending, @finish, "| sending | storing | store → crash | |")

      markdown =
        replace(
          markdown,
          "forget                      |                             |                  | stop ",
          "forget | | | "
        )

      assert {:error, report} = check(markdown)
      assert %{message: message, trace: trace} = finding(report, :deadlock)
      assert message =~ "page waits for sending to answer await"
      assert "store crashes" in trace
    end

    test "stopping with a caller still waiting is found unless it catches the exit" do
      stops =
        replace(
          @sending,
          @finish <> " forget → sending | done     |",
          "| sending | storing | store → crash | | | stop |"
        )

      assert {:ok, _} = check(stops)

      uncaught =
        replace(
          stops,
          "| page     | waiting   | await → exit                |                             |                  | finished |\n",
          ""
        )

      assert {:error, report} = check(uncaught)
      assert finding(report, :call_to_stopped).message =~ "still waits for it to answer await"
    end

    test "every waiting caller is answered, each with any of the replies" do
      for {reply, result} <- [{"ask → a or b", :ok}, {"ask → a", :warning}] do
        {:ok, report} = check(two_callers(reply))
        assert if(report.findings == [], do: :ok, else: :warning) == result
      end
    end

    test "a transition can answer the call it receives together with the ones waiting" do
      assert {:ok, _} = check(two_callers("ask → a or b", "ask → a"))
    end

    test "answering with nobody waiting does nothing" do
      markdown =
        protocol(
          "| user | client | ready, done | ready |\n| a | server | idle | idle |",
          "| go | cast | user | a | |\n| ask | call | user | a | ok |",
          "| user | ready | | | go → a | done |\n| a | idle | go | ask → ok | | |\n| a | idle | ask | later | | |"
        )

      assert {:ok, _} = check(markdown)
    end

    test "later replies are checked while parsing" do
      for {from, to, message} <- [
            {"| later                       |", "| |", "with later to answer it"},
            {"| later                       |", "| later; await → result |",
             "answer each call once"},
            {@finish, "| sending | storing | store → crash | await → lost |",
             "await cannot reply lost"},
            {@finish, "| sending | storing | store → crash | forget → result |",
             "is not a call that sending receives"},
            {@finish, "| sending | storing | store → crash | later |",
             "only a transition that receives a call"},
            {"nothing, underway, over", "nothing, later", "can't be named later"}
          ] do
        assert {:error, findings} = @sending |> replace(from, to) |> parse()
        assert Enum.any?(findings, &(&1.message =~ message)), message
      end
    end

    test "the chart shows the later answer" do
      {:ok, protocol} = parse(@sending)
      assert Mermaid.flowchart(protocol) =~ "store → stored / await → result or elsewhere"
    end

    # Both users ask, then a third message has the server answer them.
    defp two_callers(answer, on_ask \\ "later") do
      protocol(
        "| x | client | ready, waiting, got_a, got_b | ready |\n| y | client | ready, waiting, got_a, got_b | ready |\n" <>
          "| z | client | ready, done | ready |\n| s | server | idle, answered | idle |",
        "| ask | call | x, y | s | a, b |\n| go | cast | z | s | |",
        Enum.map_join(~w(x y), "\n", fn user ->
          "| #{user} | ready | | | ask → s | waiting |\n" <>
            "| #{user} | waiting | ask → a | | | got_a |\n| #{user} | waiting | ask → b | | | got_b |"
        end) <>
          "\n| z | ready | | | go → s | done |\n| s | idle | ask | #{on_ask} | | |\n" <>
          "| s | idle | go | #{answer} | | answered |\n| s | answered | ask | a | | |",
        "| x | got_a, got_b |\n| y | got_a, got_b |"
      )
    end

    defp replace(markdown, from, to) do
      assert markdown =~ from
      String.replace(markdown, from, to)
    end
  end

  describe "policy decisions" do
    test "every declared value and every reachable status needs a transition" do
      assert {:error, report} =
               check(
                 decision(
                   "access",
                   "| b | idle | open | | | done |\n| b | idle | closed | | | done |"
                 )
               )

      assert [%{code: :unhandled_message, message: message}] = report.findings
      assert message =~ "b can receive access → uncovered from a while idle"

      assert {:ok, %{findings: []}} =
               check(
                 decision("access", """
                 | b | idle | open | | | done |
                 | b | idle | access → closed | | | done |
                 | b | idle | access → uncovered | | | done |
                 """)
               )
    end

    test "a missing not_applicable transition is reported" do
      assert {:error, report} =
               check(
                 decision(
                   "notice",
                   "| b | idle | sent | | | done |\n| b | idle | notice → uncovered | | | done |"
                 )
               )

      assert [%{message: message}] = report.findings
      assert message =~ "notice → not_applicable"
    end

    test "a status the policy cannot return is not required and cannot be handled" do
      assert Policy.__writ_statuses__() == [
               access: [:uncovered],
               notice: [:uncovered, :not_applicable],
               channel: [],
               limit: []
             ]

      assert {:ok, %{findings: []}} =
               check(decision("channel", "| b | idle | email | | | done |"))

      assert {:error, [%{message: "channel never returns uncovered"}]} =
               parse(decision("channel", "| b | idle | channel → uncovered | | | done |"))
    end

    test "two decisions can share a status" do
      markdown =
        decision("access", """
        | b | idle | open | | | done |
        | b | idle | closed | | | done |
        | b | idle | access → uncovered | | | done |
        | b | done | sent | | | |
        | b | done | notice → uncovered | | | |
        | b | done | notice → not_applicable | | | |
        """)
        |> String.replace("access → b", "access → b, notice → b")
        |> String.replace(
          "## Transitions",
          "| notice | #{inspect(Policy)} | cast | a | b |\n\n## Transitions"
        )

      assert {:ok, %{findings: []}} = check(markdown)
    end

    test "only enum and boolean decisions can be sent" do
      assert {:error, [%{message: message} | _]} =
               parse(decision("limit", "| b | idle | go | | | done |"))

      assert message =~ "is not an enum or boolean decision"
    end
  end

  describe "parsing" do
    test "reports every bad row with its line" do
      markdown =
        @checkout
        |> String.replace("| cart    | server |", "| cart    | robot |")
        |> String.replace(
          "| charge | payment | approved, refused | yes ",
          "| charge | payment | approved, refused | maybe "
        )

      assert {:error, findings} = parse(markdown)
      messages = Enum.map(findings, &{&1.line, &1.message})
      assert {line_of(markdown, "robot"), "kind must be one of server, client"} in messages
      assert {line_of(markdown, "maybe"), "can crash must be one of yes, no"} in messages
    end

    test "rejects two transitions for the same server state and trigger" do
      row =
        "| cart    | open           | checkout            | accepted | pay → payment    | paying       |\n"

      assert {:error, [%{code: :ambiguous_rule, line: line}]} =
               @checkout |> String.replace(row, row <> row) |> parse()

      assert line == line_of(@checkout, String.trim(row)) + 1
    end

    test "requires a protocol heading and the main sections" do
      assert {:error, [%{code: :invalid_source}]} = parse("no heading")
      assert {:error, findings} = parse("# Empty\n")
      assert length(findings) == 3
    end
  end

  defp parse(markdown), do: Protocol.parse("test.md", markdown)

  defp check(markdown, opts \\ []) do
    assert {:ok, protocol} = parse(markdown)
    Protocol.check(protocol, opts)
  end

  defp failed(processes, messages, transitions, finished \\ nil) do
    assert {:error, report} = check(protocol(processes, messages, transitions, finished))
    report
  end

  defp decision(name, handlers) do
    protocol(
      "| a | server | idle | idle |\n| b | server | idle, done | idle |\n| user | client | ready, sent | ready |",
      "| go | cast | user | a | |",
      "| user | ready | | | go → a | sent |\n| a | idle | go | | #{name} → b | |\n" <> handlers
    )
    |> String.replace("## Transitions", """
    ## Decisions

    | Decision | Policy | Kind | From | To |
    | --- | --- | --- | --- | --- |
    | #{name} | #{inspect(Policy)} | cast | a | b |

    ## Transitions\
    """)
  end

  defp protocol(processes, messages, transitions, finished \\ nil) do
    """
    # Test

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    #{processes}

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    #{messages}

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    #{transitions}
    """ <>
      if(finished,
        do: "\n## Finished\n\n| Process | In |\n| --- | --- |\n#{finished}\n",
        else: ""
      )
  end

  defp codes(report), do: Enum.map(report.findings, & &1.code)
  defp finding(report, code), do: Enum.find(report.findings, &(&1.code == code))

  defp without(markdown, text),
    do: markdown |> String.split("\n") |> Enum.reject(&(&1 =~ text)) |> Enum.join("\n")

  defp line_of(markdown, text),
    do: 1 + (markdown |> String.split("\n") |> Enum.find_index(&String.contains?(&1, text)))

  test "a message may be sent or not" do
    markdown = """
    # Bell

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | user | client | idle, pushed, done | idle |
    | bell | server | on | on |

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    | push | cast | user | bell | |
    | ring | info | bell | user | |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | user | idle | | | push → bell | pushed |
    | user | pushed | ring | | | done |
    | bell | on | push | | ring SEND→ user | |

    ## Finished

    | Process | In |
    | --- | --- |
    | user | done |
    """

    check = fn send ->
      {:ok, protocol} = Writ.Protocol.parse("bell.md", String.replace(markdown, "SEND", send))
      Writ.Protocol.check(protocol)
    end

    assert {:ok, _} = check.("")
    assert {:error, report} = check.("or nothing ")
    assert Enum.any?(report.findings, &(&1.trace |> Enum.join() =~ "sends user nothing"))

    assert {:error, [%{message: message}]} =
             Writ.Protocol.parse("bell.md", String.replace(markdown, "ring SEND", "nothing "))

    assert message == "unknown message nothing"
  end

  test "explores each next state of a transition" do
    markdown = """
    # Lease

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | user | client | idle, asked, done | idle |
    | lease | server | held | held |

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    | touch | cast | user | lease | |
    | renew | call | user | lease | ok |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | user | idle | | | touch → lease | asked |
    | user | asked | | | renew → lease | done |
    | user | done | renew → ok | | | |
    | lease | held | touch | | | NEXT |
    | lease | held | renew | ok | | |
    """

    check = fn next ->
      {:ok, protocol} = Writ.Protocol.parse("lease.md", String.replace(markdown, "NEXT", next))
      {protocol, Writ.Protocol.check(protocol)}
    end

    assert {_, {:ok, _}} = check.("held")
    assert {protocol, {:error, report}} = check.("held or stop")
    assert Enum.any?(report.findings, &(&1.code == :call_to_stopped))

    chart = Writ.Protocol.Mermaid.flowchart(protocol)
    assert chart =~ "lease__stop"
    assert chart =~ ~s(lease__held -->|"touch"| lease__held)

    # A row for each outcome says the same, and two for one outcome are a mistake.
    row = "| lease | held | touch | | | NEXT |"

    rows =
      String.replace(
        markdown,
        row,
        "| lease | held | touch | | | |\n| lease | held | touch | | | stop |"
      )

    {:ok, protocol} = Writ.Protocol.parse("lease.md", rows)
    assert {:error, report} = Writ.Protocol.check(protocol)
    assert Enum.any?(report.findings, &(&1.code == :call_to_stopped))

    twice = String.replace(rows, "| touch | | | stop |", "| touch | | | held |")
    assert {:error, [%{code: :ambiguous_rule}]} = Writ.Protocol.parse("lease.md", twice)

    assert {:error, [%{message: message}]} =
             Writ.Protocol.parse("lease.md", String.replace(markdown, "NEXT", "held or gone"))

    assert message =~ "lease has no state gone"
  end

  describe "patterns and states" do
    @pay """
    # Pay

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | bank | client | idle | idle |
    | cart | server | open, closed | open |

    ## States of cart

    | State | paid_at | owner.name |
    | --- | --- | --- |
    | open | nil | _ |
    | closed | set | _ |

    ## Messages

    | Message | Kind | From | To | Pattern | Replies |
    | --- | --- | --- | --- | --- | --- |
    | paid | info | bank | cart | `{Bank, :paid, _}` | |
    | void | info | bank | cart | `{Bank, :void}` | |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | cart | * | paid | | | closed |
    | cart | * | void | | | |
    """

    defp problems(markdown) do
      {:error, findings} = Writ.Protocol.parse("pay.md", markdown)
      Enum.map(findings, &{&1.line, &1.message})
    end

    test "are read from the protocol" do
      assert {:ok, protocol} = Writ.Protocol.parse("pay.md", @pay)
      assert protocol.messages.paid.pattern == {:tuple, [{:is, Bank}, {:is, :paid}, :any]}
      assert protocol.states.cart.columns == [[:paid_at], [:owner, :name]]
    end

    test "must cover every combination once" do
      gap = String.replace(@pay, "| closed | set | _ |\n", "")

      assert [{line, "States of cart has no row for paid_at: set, owner.name: " <> _} | _] =
               problems(gap)

      assert gap |> String.split("\n") |> Enum.at(line - 1) == "## States of cart"

      both = String.replace(@pay, "| closed | set | _ |", "| closed | _ | _ |")

      assert Enum.any?(problems(both), fn {_, text} ->
               text =~ "paid_at: nil" and text =~ "is both open and closed"
             end)
    end

    test "must tell messages apart" do
      alike = String.replace(@pay, "`{Bank, :void}`", "`{Bank, _, 1}`")
      assert [{_, "paid and void have patterns that match the same message"}] = problems(alike)

      # A map is told from a tuple, and from nothing else.
      maps = String.replace(@pay, "`{Bank, :void}`", "`%{}`")
      assert {:ok, _} = Writ.Protocol.parse("pay.md", maps)

      bad = String.replace(@pay, "`{Bank, :void}`", "`%{\"a\" => 1}`")
      assert Enum.any?(problems(bad), fn {_, text} -> text =~ "expected a pattern" end)
    end
  end
end
