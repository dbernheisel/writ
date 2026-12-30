defmodule Writ.ConformanceTest do
  # Compiled fixtures go through the code path, which is global.
  use ExUnit.Case, async: false

  alias Writ.Protocol
  alias Writ.Protocol.Report

  @sending File.read!(Path.expand("fixtures/form_sending.ex", __DIR__))
  @cart File.read!(Path.expand("fixtures/cart.ex", __DIR__))
  @sending_opts [init: :start]

  setup_all do
    dir = Path.join(System.tmp_dir!(), "writ_conformance_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Code.prepend_path(dir)

    # Mix turns debug info off for modules that test files define.
    debug_info = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)

    on_exit(fn ->
      Code.put_compiler_option(:debug_info, debug_info)
      Code.delete_path(dir)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  describe "a server that answers later" do
    test "agrees with its protocol, apart from what can't be read", context do
      assert {:ok, report} = sending(context, @sending)
      assert Enum.all?(report.findings, &(&1.severity == :note))
      assert {:ok, _} = sending(context, @sending, strict: true)
    end

    test "must give every reply the protocol lists", context do
      broken =
        edit(@sending, ~r/  def handle_call\(:find, \{page.*?:nothing, state\}\n\n/s, "")

      assert {:error, report} = sending(context, broken)
      assert messages(report, :wrong_reply) =~ "never replies nothing to find while storing"
    end

    test "must answer the waiting callers on a crash too", context do
      broken =
        edit(
          @sending,
          "do: done(state, :failed)",
          "do: {:noreply, %{state | result: {:error, :failed}}}"
        )

      assert {:error, report} = sending(context, broken)
      assert [%{code: :missing_answer, message: message, line: line}] = Report.errors(report)
      assert message =~ "should answer the callers waiting on await on store crashing"
      assert line == line_of(broken, "{:DOWN, ref")
    end

    test "must handle a crash, and survive it", context do
      down = ~r/  def handle_info\(\{:DOWN.*?:failed\)\n\n/s

      assert {:error, report} = sending(context, edit(@sending, down, ""))
      assert messages(report, :catch_all) =~ "only a catch-all clause handles store crashing"

      assert {:error, report} =
               sending(context, edit(@sending, "    Process.flag(:trap_exit, true)\n", ""))

      assert messages(report, :crash_exits) =~ "a crash of store would take"
    end

    test "must handle the exits it traps", context do
      broken =
        edit(@sending, "  def handle_info(_message, state), do: {:noreply, state}\n", "")

      assert {:error, report} = sending(context, broken)
      assert codes(report, :error) == [:unhandled_signal]
      assert messages(report, :unhandled_signal) =~ "no handle_info clause for :EXIT"
    end

    test "must handle DOWN from a finished task unless it's flushed", context do
      broken =
        @sending
        |> edit("    Process.demonitor(ref, [:flush])\n", "")
        |> edit(~r/  def handle_info\(\{:DOWN.*?:failed\)\n\n/s, "")
        |> edit(
          "  def handle_info(_message, state), do: {:noreply, state}\n",
          "  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}\n"
        )

      assert {:error, report} = sending(context, broken)
      assert messages(report, :unhandled_signal) =~ "no handle_info clause for :DOWN"
    end

    test "can't answer straight away where the protocol answers later", context do
      broken =
        edit(
          @sending,
          "{:noreply, %{state | pages: [from | state.pages]}}",
          "{:reply, :result, state}"
        )

      broken = edit(broken, ":await, from,", ":await, _from,")
      assert {:error, report} = sending(context, broken)

      assert messages(report, :wrong_reply) =~
               "replies result to await while storing, but the protocol says later"
    end

    test "must stop where the protocol stops", context do
      broken = edit(@sending, "{:stop, :normal, state}", "{:noreply, state}")
      assert {:error, report} = sending(context, broken)

      assert messages(report, :wrong_state) =~
               "stays done on forget while done, but the protocol says it stops"
    end

    test "can't send itself a message the protocol lacks", context do
      broken =
        edit(@sending, "Process.send_after(self(), :forget", "Process.send_after(self(), :expire")

      assert {:error, report} = sending(context, broken)
      assert messages(report, :undeclared_message) =~ "sends itself the info :expire"
      assert messages(report, :unread) =~ "couldn't find where"
    end
  end

  describe "a server with named states" do
    test "agrees with its protocol with nothing left unread", context do
      assert {:ok, %Report{findings: []}} = cart(context, @cart)
    end

    test "must cover the whole protocol, not just part of it", context do
      slim = """
      defmodule Slim do
        use GenServer
        defstruct [:payment, status: :open]
        def init(payment), do: {:ok, %__MODULE__{payment: payment}}

        def handle_call(:checkout, _from, %{status: :open} = state) do
          GenServer.cast(state.payment, {:pay, self()})
          {:reply, :accepted, %{state | status: :paying}}
        end
      end
      """

      assert {:error, report} = cart(context, slim)
      missing = messages(report, :missing_clause)
      assert missing =~ "no clause for charged while paying"
      assert missing =~ "no clause for declined while paying"

      # A catch-all doesn't count as handling them.
      caught =
        edit(
          slim,
          ~r/\nend\n\z/,
          "\n  def handle_cast(_message, state), do: {:noreply, state}\nend\n"
        )

      assert {:error, report} = cart(context, caught)
      assert length(Report.errors(report)) == 2
      assert codes(report, :error) == [:catch_all]
    end

    test "strict fails on whatever can't be read or found", context do
      assert {:ok, %{findings: []}} = cart(context, @cart, state: :status, strict: true)
      assert {:error, _} = cart(context, @cart, strict: true)

      # The message is still sent on declined, but not where charged needs it.
      moved =
        @cart
        |> edit("    send(state.shopper, :receipt)\n", "")
        |> edit(
          "send(state.shopper, :retry)",
          "send(state.shopper, :retry)\n    send(state.shopper, :receipt)"
        )

      # Which clause sends it is left to the generated tests.
      assert {:ok, report} = cart(context, moved, state: :status, strict: true)
      assert messages(report, :unread) =~ "sends the info receipt on charged while paying"

      unsent = edit(@cart, "    send(state.shopper, :receipt)\n", "")
      assert {:error, report} = cart(context, unsent, state: :status, strict: true)
      assert messages(report, :unread) =~ "couldn't find where"
    end

    test "states aren't compared without a state field", context do
      assert {:ok, report} = cart(context, @cart, [])
      assert [%{code: :unread, message: "states weren't compared" <> _}] = report.findings
    end

    test "reports a missing clause at the protocol's row", context do
      broken = edit(@cart, ~r/  def handle_cast\(\{:declined.*?\n  end\n/s, "")
      assert {:error, report} = cart(context, broken)
      assert [%{source: "checkout.md", line: line, message: message}] = Report.errors(report)
      assert message =~ "has no clause for declined while paying"

      assert line ==
               line_of(
                 File.read!("examples/protocols/checkout.md"),
                 "| cart    | paying         | declined"
               )
    end

    test "reports a clause in the wrong state", context do
      broken = edit(@cart, ":charged, %{status: :paying}", ":charged, %{status: :open}")
      assert {:error, report} = cart(context, broken)
      assert messages(report, :missing_clause) =~ "charged while paying"
    end

    test "reports wrong and unknown next states", context do
      assert {:error, report} = cart(context, edit(@cart, "status: :closed}", "status: :open}"))

      assert messages(report, :wrong_state) =~
               "moves to open on charged while paying, but the protocol says it moves to closed"

      # A state may share a name with the analyzer's own words.
      assert {:error, report} =
               cart(context, edit(@cart, "status: :closed}", "status: :stopped}"))

      assert messages(report, :wrong_state) =~ "moves to :stopped, which isn't a state of cart"
    end

    test "reports undeclared replies and messages", context do
      assert {:error, report} = cart(context, edit(@cart, "{:reply, :accepted", "{:reply, :ok"))

      assert messages(report, :wrong_reply) =~
               "replies :ok to checkout, which the protocol doesn't list"

      extra =
        edit(
          @cart,
          "  def handle_cast(:charged",
          "  def handle_cast(:empty, state), do: {:noreply, state}\n\n  def handle_cast(:charged"
        )

      assert {:error, report} = cart(context, extra)
      assert messages(report, :undeclared_message) =~ "handles the cast :empty"
    end

    test "a branch that is wrong only in some states is a warning", context do
      branch = "{:noreply, %{state | status: if(state.payment, do: :closed, else: :open)}}"

      assert {:ok, report} =
               cart(context, edit(@cart, "{:noreply, %{state | status: :closed}}", branch))

      assert messages(report, :unread) =~ "couldn't read a next state"

      branch =
        "if state.payment, do: {:noreply, %{state | status: :closed}}, else: {:noreply, state}"

      assert {:ok, report} =
               cart(context, edit(@cart, "{:noreply, %{state | status: :closed}}", branch))

      assert messages(report, :wrong_state) =~ "stays paying on charged"

      # That branch may never run while paying, so strict doesn't fail on it either.
      strict = [state: :status, strict: true]

      assert {:ok, report} =
               cart(
                 context,
                 edit(@cart, "{:noreply, %{state | status: :closed}}", branch),
                 strict
               )

      assert [%{severity: :warning}] = report.findings
    end

    test "patterns give the protocol's words the code's shapes", context do
      renamed = edit(@cart, ":charged", "{:payment, :ok}")
      assert {:error, _} = cart(context, renamed)

      protocol =
        "examples/protocols/checkout.md"
        |> File.read!()
        |> edit("| To      | Replies        |", "| To | Pattern | Replies |")
        |> edit("| ------- | -------------- |\n| checkout", "| --- | --- | --- |\n| checkout")
        |> edit("cart    | accepted       |", "cart | | accepted |")
        |> then(
          &Regex.replace(~r/^(\| (?:pay|declined|receipt|retry) .*\|) +\|$/m, &1, "\\1 | |")
        )
        |> then(&Regex.replace(~r/^(\| charged .*\|) +\|$/m, &1, "\\1 `{:payment, :ok}` | |"))

      {:ok, protocol} = Protocol.parse("checkout.md", protocol)

      assert {:ok, %{findings: []}} =
               Protocol.check_module(protocol, :cart, compile(context, renamed), state: :status)
    end
  end

  describe "function heads" do
    # Several messages that start with the same module, and states that follow
    # from what two fields hold.
    @view """
    # View

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | channel | client | open | open |
    | view | server | mounting, attached, detached | mounting |

    ## States of view

    | State | channel | assigns |
    | --- | --- | --- |
    | mounting | pid | nil |
    | attached | pid | map |
    | detached | nil | map |
    | impossible | nil | nil |

    ## Messages

    | Message | Kind | From | To | Pattern | Replies |
    | --- | --- | --- | --- | --- | --- |
    | mounted | info | channel | view | `{View, :mounted, _}` | |
    | render | info | channel | view | `{View, :render}` | |
    | left | info | channel | view | `{View, :left, _}` | |
    | attach | call | channel | view | `{:attach, _}` | ok, in_use |
    | seen | info | view | channel | | |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | view | mounting | mounted | | | attached |
    | view | attached, detached | mounted | | | |
    | view | attached | render | | seen → channel | |
    | view | mounting, detached | render | | | |
    | view | attached, mounting | left | | | detached |
    | view | detached | left | | | |
    | view | detached | attach | ok | | attached |
    | view | attached, mounting | attach | in_use | | |
    """

    @view_code """
    defmodule View do
      use GenServer
      def init(channel), do: {:ok, %{channel: channel, assigns: nil, ref: nil}}

      def handle_call({:attach, channel}, _from, %{channel: nil} = state),
        do: {:reply, :ok, attached(state, channel)}

      def handle_call({:attach, _}, _from, state), do: {:reply, :in_use, state}

      def handle_info({View, :mounted, assigns}, %{assigns: nil} = state),
        do: {:noreply, %{state | assigns: assigns}}

      def handle_info({View, :render}, %{channel: channel, assigns: %{}} = state) when is_pid(channel) do
        send(channel, :seen)
        {:noreply, state}
      end

      def handle_info({View, :left, _}, state),
        do: {:noreply, %{state | channel: nil, assigns: state.assigns || %{}}}

      def handle_info(_, state), do: {:noreply, state}

      defp attached(state, channel), do: Map.merge(state, %{channel: channel})
    end
    """

    defp view(context, code, opts \\ [strict: true]) do
      {:ok, protocol} = Protocol.parse("view.md", @view)
      Protocol.check_module(protocol, :view, compile(context, code), opts)
    end

    test "tell messages apart by their patterns, and states by their fields", context do
      assert {:ok, report} = view(context, @view_code)
      assert Enum.all?(report.findings, &(&1.severity == :note))
    end

    test "must take each message in each state", context do
      no_render = edit(@view_code, ~r/  def handle_info\(\{View, :render\}.*?\n  end\n/s, "")
      assert {:error, report} = view(context, no_render)

      assert messages(report, :catch_all) =~
               "only a catch-all clause handles render while attached"

      only_detached =
        edit(
          @view_code,
          "  def handle_call({:attach, _}, _from, state), do: {:reply, :in_use, state}\n",
          ""
        )

      assert {:error, report} = view(context, only_detached)
      assert messages(report, :missing_clause) =~ "no clause for attach while attached"
      assert messages(report, :missing_clause) =~ "no clause for attach while mounting"
    end

    test "don't count when they depend on something else", context do
      for {from, to, what} <- [
            {"when is_pid(channel)", "when map_size(state) > 5", "render while attached"},
            {"{View, :left, _}, state", "{View, :left, :normal}, state", "left while mounting"},
            {"assigns: %{}} = state) when", "ref: 1, assigns: %{}} = state) when",
             "render while attached"}
          ] do
        code = edit(@view_code, from, to)
        assert {:error, report} = view(context, code)
        assert messages(report, :uncovered) =~ "may have no clause for #{what}"
        assert {:ok, _} = view(context, code, [])
      end
    end

    test "may lead to each next state that the protocol lists", context do
      protocol =
        @view
        |> edit(
          "| attach | call |",
          "| expire | info | view | view | `{View, :expire, _}` | |\n| attach | call |"
        )
        |> Kernel.<>(
          "| view | mounting, detached | expire | | | |\n| view | attached | expire | | | stop or attached |\n"
        )

      code =
        edit(@view_code, "  def handle_info(_, state)", """
          def handle_info({View, :expire, ref}, %{channel: channel, assigns: %{}, ref: ref} = state) when channel != nil,
            do: {:stop, :normal, state}

          def handle_info({View, :expire, _}, state), do: {:noreply, state}
          def handle_info(_, state)\
        """)

      check = fn code ->
        {:ok, protocol} = Protocol.parse("view.md", protocol)
        Protocol.check_module(protocol, :view, compile(context, code), strict: true)
      end

      assert {:ok, _} = check.(code)

      assert {:error, report} = check.(edit(code, "{:stop, :normal, state}", "{:noreply, state}"))
      assert messages(report, :wrong_state) =~ "never stops on expire while attached"
    end

    test "show a next state that no value of the unread fields allows", context do
      code =
        edit(
          @view_code,
          "%{state | channel: nil, assigns: state.assigns || %{}}",
          "%{state | assigns: %{}}"
        )

      assert {:error, report} = view(context, code)

      assert messages(report, :wrong_state) =~
               "on left while attached, but the protocol says it moves to detached"
    end
  end

  describe "function bodies" do
    @in_body """
    defmodule View do
      use GenServer
      def init(channel), do: {:ok, %{channel: channel, assigns: nil, visible?: true}}

      def handle_call(message, _from, state) do
        case message do
          {:attach, channel} -> attach(state, channel)
        end
      end

      def handle_info(message, state) do
        state = %{state | visible?: true}

        case message do
          {View, :mounted, assigns} -> {:noreply, if(state.assigns, do: state, else: %{state | assigns: assigns})}
          {View, :left, _} -> {:noreply, %{state | channel: nil, assigns: state.assigns || %{}}}
          other -> other(other, state)
        end
      end

      defp attach(%{channel: nil} = state, channel), do: {:reply, :ok, %{state | channel: channel}}
      defp attach(state, _channel), do: {:reply, :in_use, state}

      defp other({View, :render}, state) do
        if state.visible? and state.channel != nil and state.assigns != nil do
          send(state.channel, :seen)
        end

        {:noreply, state}
      end

      defp other(_message, state), do: {:noreply, state}
    end
    """

    test "count like heads when they match on the message or the state", context do
      assert {:ok, report} = view(context, @in_body)
      assert Enum.all?(report.findings, &(&1.severity == :note))
    end

    test "must have a branch for each message in each state", context do
      # The only clause takes the message, and then nothing in it does.
      code = edit(@in_body, "{:attach, channel} ->", "{:join, channel} ->")
      assert {:error, report} = view(context, code)
      assert messages(report, :missing_clause) =~ "has no branch for attach while attached"

      code =
        edit(
          @in_body,
          "defp attach(state, _channel)",
          "defp attach(%{assigns: nil} = state, _channel)"
        )

      assert {:error, report} = view(context, code)
      assert messages(report, :missing_clause) =~ "has no branch for attach while attached"
      refute messages(report, :missing_clause) =~ "mounting"

      code =
        edit(@in_body, "defp other({View, :render}, state)", "defp other({View, :redraw}, state)")

      assert {:error, report} = view(context, code)

      assert messages(report, :catch_all) =~
               "only a catch-all clause handles render while attached"
    end

    test "rule out the branches that the state doesn't reach", context do
      code =
        edit(@in_body, ~r/    if state.visible\? and.*?    \{:noreply, state\}\n/s, """
            if state.visible? and state.channel != nil and state.assigns != nil do
              send(state.channel, :seen)
              {:noreply, state}
            else
              {:noreply, state}
            end
        """)

      assert {:ok, report} = view(context, code)
      refute Enum.any?(report.findings, &(&1.severity == :warning))

      # Stopping there is only wrong while attached.
      stops =
        edit(
          code,
          "send(state.channel, :seen)\n      {:noreply, state}",
          "send(state.channel, :seen)\n      {:stop, :normal, state}"
        )

      {_, report} = view(context, stops)
      assert messages(report, :wrong_state) =~ "stops on render while attached"
      refute messages(report, :wrong_state) =~ "render while detached"
    end

    test "count when more of the body follows", context do
      code =
        edit(@in_body, ~r/  defp other\(\{View, :render\}, state\) do.*?\n  end\n/s, """
          defp other({View, :render} = message, state) do
            seen =
              case message do
                {View, :render} -> true
              end

            if state.channel, do: send(state.channel, :seen)
            {:noreply, %{state | visible?: seen}}
          end
        """)

      assert {:ok, report} = view(context, code)
      refute Enum.any?(report.findings, &(&1.severity == :warning))

      code = edit(code, "{View, :render} -> true", "{View, :redraw} -> true")
      assert {:error, report} = view(context, code)
      assert messages(report, :missing_clause) =~ "has no branch for render while attached"
    end

    test "follow the functions that a condition calls", context do
      stopping = fn condition, helpers ->
        edit(@in_body, ~r/  defp other\(\{View, :render\}, state\) do.*?\n  end\n/s, """
          defp other({View, :render}, state) do
            #{condition}
              if is_pid(state.channel), do: send(state.channel, :seen)
              {:noreply, state}
            else
              {:stop, :normal, state}
            end
          end

          #{helpers}
        """)
      end

      gone = "defp gone?(state), do: state.channel == nil"
      heads = "defp gone?(%{channel: nil}), do: true\n  defp gone?(_), do: false"
      default = "defp gone?(state, gone \\\\\\\\ nil), do: state.channel == gone"
      deep = "defp gone?(state), do: absent?(state.channel)\n  defp absent?(pid), do: is_nil(pid)"

      branched =
        "defp gone?(state) do\n    case state.channel do\n      nil -> true\n      _ -> false\n    end\n  end"

      # Each stops only while detached, where the protocol says it stays.
      for helpers <- [gone, heads, default, deep, branched],
          condition <- [
            "unless gone?(state) do",
            "if not gone?(state) do",
            "if !gone?(state) do",
            "if gone?(state) == false do"
          ] do
        {_, report} = view(context, stopping.(condition, helpers))
        errors = for f <- report.findings, f.severity == :error, do: f.message
        assert [error] = errors, inspect({condition, helpers, errors})
        assert error =~ "stops on render while detached"
        refute messages(report, :wrong_state) =~ "while attached"
      end

      # Combined with another condition, and in a cond.
      {_, report} =
        view(context, stopping.("if state.assigns == nil or not gone?(state) do", heads))

      assert messages(report, :wrong_state) =~ "stops on render while detached"
      refute messages(report, :wrong_state) =~ "while attached"
      refute messages(report, :wrong_state) =~ "while mounting"

      code =
        edit(@in_body, ~r/  defp other\(\{View, :render\}, state\) do.*?\n  end\n/s, """
          defp other({View, :render}, state) do
            cond do
              gone?(state) -> {:stop, :normal, state}
              is_pid(state.channel) -> send(state.channel, :seen); {:noreply, state}
            end
          end

          #{heads}
        """)

      {_, report} = view(context, code)
      assert messages(report, :wrong_state) =~ "stops on render while detached"
      refute messages(report, :wrong_state) =~ "while attached"

      # What depends on anything else is still only a warning.
      late = "defp gone?(_state), do: System.monotonic_time() > 0"
      {_, report} = view(context, stopping.("unless gone?(state) do", late))
      refute Enum.any?(report.findings, &(&1.severity == :error))
      assert messages(report, :wrong_state) =~ "stops on render while attached"
    end

    test "aren't blamed for what can't be decided", context do
      code =
        edit(@in_body, "defp attach(%{channel: nil} = state, channel), do:", """
        defp attach(state, channel) do
            case Process.info(self(), :links) do
              {:links, [_ | _]} -> attach_now(state, channel)
              {:links, []} -> attach_now(state, channel)
            end
          end

          defp attach_now(%{channel: nil} = state, channel), do:\
        """)
        |> edit("defp attach(state, _channel)", "defp attach_now(state, _channel)")

      assert {:ok, _} = view(context, code)

      # A message passed to other code may be handled there.
      code =
        edit(@in_body, "other -> other(other, state)", "other -> Elsewhere.other(other, state)")

      assert {:ok, report} = view(context, code, [])
      assert messages(report, :uncovered) =~ "this clause takes any message and passes it on"
      assert {:error, _} = view(context, code)
    end
  end

  describe "a server that calls another process" do
    @calls """
    # Pay

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | shopper | client | browsing, waiting, done | browsing |
    | cart | server | open, closed | open |
    | bank | server | idle | idle |

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    | checkout | call | shopper | cart | ok, refused |
    | charge | call | cart | bank | paid, declined |
    | receipt | info | cart | shopper | |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | shopper | browsing | | | checkout → cart | waiting |
    | shopper | waiting | checkout → ok | | | waiting |
    | shopper | waiting | checkout → refused | | | done |
    | shopper | waiting | receipt | | | done |
    | cart | open | checkout | later | charge → bank | |
    | cart | open | charge → paid | checkout → ok | receipt → shopper | closed |
    | cart | open | charge → declined | checkout → refused | | |
    | cart | closed | checkout | refused | | |
    | bank | idle | charge | paid or declined | | |
    """
    @exit "| cart | open | charge → exit | checkout → refused | | closed |\n"

    @paid "send(state.shopper, :receipt)\n{:reply, :ok, %{state | status: :closed}}"
    @declined "{:reply, :refused, state}"
    @call "GenServer.call(state.bank, {:charge, 5})"

    defp calls(context, body, helpers \\ "", protocol \\ @calls, opts \\ []) do
      source = """
      defmodule Pay do
        use GenServer
        defstruct [:bank, :shopper, status: :open]
        def init({bank, shopper}), do: {:ok, %__MODULE__{bank: bank, shopper: shopper}}
        def handle_call(:checkout, _from, %{status: :closed} = state), do: {:reply, :refused, state}
        def handle_call(:checkout, _from, %{status: :open} = state) do
          #{body}
        end
        #{helpers}
      end
      """

      {:ok, protocol} = Protocol.parse("pay.md", protocol)
      opts = Keyword.merge([state: :status, strict: true], opts)
      Protocol.check_module(protocol, :cart, compile(context, source), opts)
    end

    test "passes strictly however the reply is handled", context do
      client = "ConformanceClient#{System.unique_integer([:positive])}"

      compile_as(context, client, """
      defmodule #{client} do
        def charge(bank, amount), do: GenServer.call(bank, {:charge, amount}, 5_000)
      end
      """)

      handle = """
      defp finish(:paid, state) do
        #{@paid}
      end
      defp finish(_reply, state), do: #{@declined}
      """

      for {body, helpers} <- [
            {"case #{@call} do\n:paid -> #{@paid}\n:declined -> #{@declined}\nend", ""},
            {"case #{client}.charge(state.bank, 5) do\n:paid -> #{@paid}\n_ -> #{@declined}\nend",
             ""},
            {"reply = charge(state)\ncase reply do\n:declined -> #{@declined}\n:paid -> #{@paid}\nend",
             "defp charge(state), do: #{@call}"},
            {"with :paid <- #{@call} do\n#{@paid}\nelse\n:declined -> #{@declined}\nend", ""},
            {"if #{@call} == :paid do\n#{@paid}\nelse\n#{@declined}\nend", ""},
            {"if #{@call} != :paid do\n#{@declined}\nelse\n#{@paid}\nend", ""},
            {"state.bank |> GenServer.call({:charge, 5}) |> finish(state)", handle}
          ] do
        assert {^body, {:ok, %{findings: []}}} = {body, calls(context, body, helpers)}
      end
    end

    test "must do the right thing for each reply", context do
      swapped = "case #{@call} do\n:declined -> #{@paid}\n:paid -> #{@declined}\nend"
      assert {:error, report} = calls(context, swapped, "", @calls, strict: false)

      assert messages(report, :wrong_reply) =~
               "replies refused to checkout while open, after charge → paid, but the protocol says ok"

      assert messages(report, :wrong_state) =~
               "stays open on checkout while open, after charge → paid, but the protocol says it moves to closed"

      assert messages(report, :unread) =~
               "sends the info receipt on checkout while open, after charge → paid"
    end

    test "must handle every reply", context do
      for body <- [
            "case #{@call} do\n:paid -> #{@paid}\nend",
            ":paid = #{@call}\n#{@paid}",
            "with :paid <- #{@call} do\n#{@paid}\nend"
          ] do
        assert {:error, report} = calls(context, body, "", @calls, strict: false)

        assert [%{code: :missing_branch, message: message}] = Report.errors(report)
        assert message =~ "has no branch for checkout while open, after charge → declined"
      end
    end

    test "can't be passed when the reply is ignored", context do
      assert {:error, report} = calls(context, "#{@call}\n#{@paid}", "", @calls, strict: false)
      assert messages(report, :wrong_reply) =~ "after charge → declined"
    end

    test "must catch the exit where the protocol does", context do
      body = "case #{@call} do\n:paid -> #{@paid}\n:declined -> #{@declined}\nend"
      protocol = @calls <> @exit

      assert {:error, report} = calls(context, body, "", protocol)
      assert messages(report, :missing_branch) =~ "after charge → exit"

      caught =
        "try do\n#{body}\ncatch\n:exit, _ -> {:reply, :refused, %{state | status: :closed}}\nend"

      assert {:ok, %{findings: []}} = calls(context, caught, "", protocol)
    end

    test "passes on a reply as it is", context do
      protocol =
        @calls
        |> edit("cart | ok, refused |", "cart | paid, declined, refused |")
        |> edit("waiting | checkout → ok |", "waiting | checkout → paid |")
        |> edit("waiting | checkout → refused |", "waiting | checkout → refused or declined |")
        |> edit("| checkout → ok | receipt → shopper | closed |", "| checkout → paid | | |")
        |> edit(
          "| charge → declined | checkout → refused |",
          "| charge → declined | checkout → declined |"
        )

      assert {:ok, %{findings: findings}} =
               calls(context, "reply = #{@call}\n{:reply, reply, state}", "", protocol)

      assert findings == []
    end

    test "can't call what the protocol lacks", context do
      body =
        "GenServer.call(state.bank, :audit)\ncase #{@call} do\n:paid -> #{@paid}\n:declined -> #{@declined}\nend"

      assert {:error, report} = calls(context, body)

      assert messages(report, :undeclared_call) =~
               "makes the call :audit, which the protocol doesn't have"
    end
  end

  describe "a server that a real project has" do
    @screen """
    # Screen

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | page | client | here | here |
    | screen | server | open | open |
    | store | server | ready | ready |

    ## Messages

    | Message | Kind | From | To | Pattern | Replies |
    | --- | --- | --- | --- | --- | --- |
    | attach | call | page | screen | `{:attach, _}` | ok, refused |
    | active | cast | page | screen | `{:activity, true}` | |
    | inactive | cast | page | screen | `{:activity, false}` | |
    | track | call | screen | store | `{:track, _}` | tracked |

    ## Patterns

    | Name | Pattern |
    | --- | --- |
    | ok | `{:ok, _}` |
    | refused | `{:error, _}` |
    | tracked | `:tracked` |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | page | here | | | attach → screen | |
    | screen | open | attach | ok or refused | | |
    | screen | open | attach | later | track → store | |
    | screen | open | track → tracked | attach → ok | | |
    | screen | open | active | | | |
    | screen | open | inactive | | | |
    | store | ready | track | tracked | | |
    """

    @screen_code """
    defmodule Screen do
      use GenServer
      def init(store), do: {:ok, %{store: store, active?: true, images: [], owner: nil}}

      def handle_call({:attach, owner}, _from, state) do
        if state.owner in [nil, owner],
          do: {:reply, {:ok, owner}, track(%{state | owner: owner})},
          else: {:reply, {:error, :in_use}, state}
      end

      def handle_cast({:activity, active?}, %{active?: active?} = state), do: {:noreply, state}
      def handle_cast({:activity, true}, state), do: {:noreply, %{state | active?: true}}
      def handle_cast({:activity, false}, state), do: {:noreply, %{state | active?: false}}

      def handle_info(message, state) do
        case work(message, state) do
          :stale -> {:noreply, state}
          :other -> {:noreply, state}
        end
      end

      defp track(state) do
        if state.images != [], do: GenServer.call(state.store, {:track, state.images})
        state
      end

      defp work({ref, _result}, _state) when is_reference(ref), do: :stale
      defp work(_message, _state), do: :other
    end
    """

    test "may make a call or not, and match on what isn't the message", context do
      {:ok, protocol} = Protocol.parse("screen.md", @screen)

      assert {:ok, report} =
               Protocol.check_module(protocol, :screen, compile(context, @screen_code))

      assert messages(report, :wrong_reply) == ""
      assert messages(report, :undeclared_message) == ""

      more =
        edit(
          @screen_code,
          "def handle_cast({:activity, true}",
          "def handle_cast({:zoom, _}, state), do: {:noreply, state}\n  def handle_cast({:activity, true}"
        )

      assert {:error, report} = Protocol.check_module(protocol, :screen, compile(context, more))
      assert messages(report, :undeclared_message) =~ "handles the cast {:zoom, _}"

      never =
        edit(
          @screen_code,
          "{:reply, {:ok, owner}, track(%{state | owner: owner})}",
          "{:reply, {:error, owner}, track(state)}"
        )

      assert {:error, report} = Protocol.check_module(protocol, :screen, compile(context, never))
      assert messages(report, :wrong_reply) =~ "never replies ok to attach"
    end
  end

  describe "a helper without a clause for a message" do
    @label """
    defmodule Shelf do
      use GenServer
      def init(_), do: {:ok, %{labels: %{}, log: []}}

      def handle_info({:stock, sku, status}, state) do
        BODY
      end

      defp label(:in_stock), do: "In stock"
      defp label(:sold_out), do: "Sold out"
    end
    """

    @certain [
      "text = label(status)\n{:noreply, %{state | labels: Map.put(state.labels, sku, text)}}",
      "{:noreply, %{state | labels: Map.put(state.labels, sku, label(status))}}",
      "{:noreply, %{state | labels: %{sku => label(status)}}}",
      "{:noreply, %{state | log: [{sku, label(status)} | state.log]}}",
      "IO.puts([label(status)])\n{:noreply, state}"
    ]

    @possible [
      "{:noreply, put_in(state.labels[sku], label(status))}",
      "Enum.each(state.log, fn _ -> label(status) end)\n{:noreply, state}",
      "for _ <- state.log, do: label(status)\n{:noreply, state}",
      "if map_size(state.labels) > 9, do: label(status)\n{:noreply, state}"
    ]

    for {how, bodies} <- [certain: @certain, possible: @possible], body <- bodies do
      @how how
      @body body
      test "is found in #{body}", context do
        source = String.replace(@label, "BODY", @body)
        found = messages(shelf(context, source), :missing_clause)
        unsure = messages(shelf(context, source), :uncovered)

        if @how == :certain,
          do: assert(found == "MODULE has no branch for discontinued while open"),
          else: assert({found, unsure =~ "has no branch for discontinued"} == {"", true})

        assert {:error, _} = shelf(context, source, strict: true)

        whole =
          edit(source, "  defp label(:sold_out)", """
            defp label(:discontinued), do: "Gone"
            defp label(:sold_out)\
          """)

        assert {:ok, report} = shelf(context, whole, strict: true)
        assert messages(report, :uncovered) == ""
      end
    end

    # This once never ended.
    @tag timeout: 20_000
    test "is found where its result goes into another function", context do
      body = "{:noreply, tidy(Map.update!(state, :log, fn _ -> label(status) end))}"

      source =
        @label
        |> String.replace("BODY", body)
        |> edit("  defp label(:in_stock)", """
          defp tidy(%{log: []} = state), do: state
          defp tidy(state), do: %{state | log: []}

          defp label(:in_stock)\
        """)

      assert {:error, report} = shelf(context, source, strict: true)
      assert messages(report, :missing_clause) <> messages(report, :uncovered) =~ "discontinued"
      # What tidy/1 tells apart isn't a message.
      assert messages(report, :undeclared_message) == ""
    end

    test "is found in a callback with more functions than a copy opens", context do
      others =
        for n <- 1..200, into: "" do
          """
          def handle_info({:other, #{n}}, state), do: other#{n}(state)
          defp other#{n}(state), do: {:noreply, state}
          """
        end

      source =
        @label
        |> String.replace(
          "BODY",
          "Enum.each(state.log, fn _ -> label(status) end)\n{:noreply, state}"
        )
        |> edit("  def handle_info({:stock,", others <> "  def handle_info({:stock,")

      assert messages(shelf(context, source), :uncovered) =~ "has no branch for discontinued"
    end

    test "what goes on for a message that the protocol lacks isn't another one", context do
      source =
        @label
        |> String.replace("BODY", "{:noreply, state}")
        |> edit("  defp label(:in_stock)", """
          def handle_info({:recount, n}, state) when n > 1, do: {:noreply, recount(state, :all)}
          def handle_info({:recount, _}, state), do: {:noreply, state}
          defp recount(%{log: []} = state, how) when how in [:all, :some], do: state
          defp recount(state, :all), do: %{state | log: []}
          defp label(:in_stock)\
        """)

      text = messages(shelf(context, source), :undeclared_message)
      lines = text |> String.split("\n") |> Enum.uniq()
      assert lines == ["MODULE handles the info {:recount, _}, which the protocol doesn't have"]
    end

    test "isn't reported when the failure is caught, or it's about something else", context do
      for body <- [
            "text = try do label(status) rescue _ -> nil end\n{:noreply, %{state | log: [text]}}",
            "if status in [:in_stock, :sold_out], do: label(status)\n{:noreply, state}",
            "Enum.each(state.log, fn sold -> label(sold) end)\n_ = {sku, status}\n{:noreply, state}"
          ] do
        assert {:ok, report} = shelf(context, String.replace(@label, "BODY", body), strict: true)
        assert messages(report, :uncovered) == ""
      end
    end
  end

  @stock """
  # Stock

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | inventory | client | here | here |
  | shelf | server | open | open |

  ## Messages

  | Message | Kind | From | To | Pattern | Replies |
  | --- | --- | --- | --- | --- | --- |
  | in_stock | info | inventory | shelf | `{:stock, _, :in_stock}` | |
  | sold_out | info | inventory | shelf | `{:stock, _, :sold_out}` | |
  | discontinued | info | inventory | shelf | `{:stock, _, :discontinued}` | |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | shelf | open | in_stock | | | |
  | shelf | open | sold_out | | | |
  | shelf | open | discontinued | | | |
  """

  defp shelf(context, source, opts \\ []) do
    {:ok, protocol} = Protocol.parse("stock.md", @stock)
    Protocol.check_module(protocol, :shelf, compile(context, source), opts)
  end

  # What strings and numbers stand for in a copy are atoms, which the code must not notice.
  test "a clause that can't take a string or number doesn't count as one that does", context do
    for {pattern, clause, expected} <- [
          {~S({:sort, "newest"}), ~S[{:sort, "newest"}, state], :ok},
          {~S({:sort, "newest"}), ~S[{:sort, "new" <> _}, state], :ok},
          {~S({:sort, "newest"}), ~S[{:sort, o}, state) when is_binary(o], :ok},
          {~S({:sort, "newest"}), ~S[{:sort, o}, state) when not is_atom(o], :ok},
          {~S({:sort, "newest"}), ~S[{:sort, o}, state) when is_atom(o], :error},
          {~S({:sort, "newest"}), ~S[{:sort, "old" <> _}, state], :error},
          {~S({:sort, "newest"}), ~S[{:sort, <<"new", _>>}, state], :error},
          {~S({:sort, "newest"}), ~S[{:sort, <<_::binary-size(2)>>}, state], :error},
          {~S({:n, 1}), ~S[{:n, n}, state) when is_integer(n], :ok},
          {~S({:n, 1}), ~S[{:n, n}, state) when is_atom(n], :error},
          {~S(%{event: "sold_out"}), ~S[%{event: e}, state) when is_atom(e], :error},
          {~S({:a, atom}), ~S[{:a, a}, state) when is_atom(a], :ok}
        ] do
      {:ok, protocol} =
        Protocol.parse("list.md", """
        # List

        ## Processes

        | Process | Kind | States | Starts in |
        | --- | --- | --- | --- |
        | page | client | here | here |
        | list | server | open | open |

        ## Messages

        | Message | Kind | From | To | Pattern | Replies |
        | --- | --- | --- | --- | --- | --- |
        | change | cast | page | list | `#{pattern}` | |

        ## Transitions

        | Process | In | On | Reply | Send | Next |
        | --- | --- | --- | --- | --- | --- |
        | list | open | change | | | |
        """)

      code = """
      defmodule List do
        use GenServer
        def init(_), do: {:ok, %{}}
        def handle_cast(#{clause}), do: {:noreply, state}
      end
      """

      {result, report} =
        Protocol.check_module(protocol, :list, compile(context, code), strict: true)

      assert result == expected, inspect({pattern, clause, report.findings})
    end
  end

  test "helpers that call each other many times over don't slow it down", context do
    chain =
      for n <- 1..25 do
        next = if n == 25, do: "x", else: "f#{n + 1}(x)"

        "  defp f#{n}(x) do\n    a = #{next}\n    b = #{next}\n    if a == :a, do: b, else: a\n  end\n"
      end

    code =
      @cart
      |> edit("send(state.shopper, :receipt)", "send(state.shopper, :receipt)\n    f1(state)")
      |> edit(~r/\nend\n\z/, "\n#{chain}end\n")

    task = Task.async(fn -> cart(context, code) end)
    assert {:ok, {:ok, _}} = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
  end

  test "rejects a process, option or module it can't check", context do
    {:ok, protocol} =
      Protocol.check_file("examples/protocols/checkout.md")
      |> then(fn {:ok, r} -> {:ok, r.protocol} end)

    module = compile(context, @cart)

    for {process, module, opts, message} <- [
          {:shopper, module, [], ~r/not a server/},
          {:cart, module, [init: :receipt], ~r/not a message to cart/},
          {:cart, Writ.NoSuchModule, [], ~r/not available/}
        ] do
      assert_raise ArgumentError, message, fn ->
        Protocol.check_module(protocol, process, module, opts)
      end
    end
  end

  defp sending(context, source, opts \\ []),
    do: check(context, source, "form_sending.md", :sending, @sending_opts ++ opts)

  defp cart(context, source, opts \\ [state: :status]),
    do: check(context, source, "checkout.md", :cart, opts)

  defp check(context, source, file, process, opts) do
    {:ok, protocol} = Protocol.parse(file, File.read!(Path.join("examples/protocols", file)))
    Protocol.check_module(protocol, process, compile(context, source), opts)
  end

  # Each variant gets its own name and a .beam file, which is where the
  # analysis reads a compiled module from.
  defp compile(context, source) do
    name = "ConformanceFixture#{System.unique_integer([:positive])}"
    compile_as(context, name, Regex.replace(~r/\Adefmodule \w+/, source, "defmodule #{name}"))
  end

  defp compile_as(%{dir: dir}, name, source) do
    {[{module, binary}], _warnings} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(source, "#{name}.ex") end)

    File.write!(Path.join(dir, "#{module}.beam"), binary)
    :code.purge(module)
    :code.delete(module)
    module
  end

  defp edit(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end

  defp codes(report, severity) do
    for f <- report.findings, f.severity == severity, uniq: true, do: f.code
  end

  defp messages({_, report}, code),
    do: Regex.replace(~r/ConformanceFixture\d+/, messages(report, code), "MODULE")

  defp messages(report, code),
    do: for(f <- report.findings, f.code == code, do: f.message) |> Enum.join("\n")

  defp line_of(source, text),
    do: 1 + (source |> String.split("\n") |> Enum.find_index(&String.contains?(&1, text)))
end
