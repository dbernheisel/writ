Code.require_file("fixtures/cart.ex", __DIR__)
Code.require_file("fixtures/form_sending.ex", __DIR__)

defmodule Writ.ProtocolCase.CartTest do
  @writs "../examples/protocols/checkout.md"
  use Writ.ProtocolCase,
    server: Cart,
    process: :cart,
    state: :status,
    async: true

  def start(%{payment: payment, shopper: shopper}),
    do: GenServer.start_link(Cart, {payment, shopper})

  def message(:declined), do: {:declined, :card_expired}
end

defmodule Writ.ProtocolCase.FormSendingTest do
  use Writ.ProtocolCase,
    server: FormSending,
    file: "../examples/protocols/form_sending.md",
    process: :sending,
    init: :start,
    async: true

  # A page that isn't the owner finds nothing.
  def start(%{store: store} = processes, step) do
    owner = if step.reply == :nothing, do: processes.page, else: processes.returned
    GenServer.start_link(FormSending, {owner, store})
  end
end

defmodule Writ.ProtocolCaseTest do
  # Capturing the compiler's warnings is global.
  use ExUnit.Case, async: false

  alias Writ.Protocol
  alias Writ.Protocol.{Conformance, Runner}

  @moduletag capture_log: true

  @cart File.read!(Path.expand("fixtures/cart.ex", __DIR__))
  @sending File.read!(Path.expand("fixtures/form_sending.ex", __DIR__))

  @pay """
  # Pay

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | shopper | client | browsing | browsing |
  | cart | server | open, closed | open |
  | bank | server | idle | idle |

  ## Messages

  | Message | Kind | From | To | Pattern | Replies |
  | --- | --- | --- | --- | --- | --- |
  | checkout | call | shopper | cart | | ok, refused |
  | charge | call | cart | bank | `{:charge, _}` | paid, declined |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | cart | open | checkout | later | charge → bank | |
  | cart | open | charge → paid | checkout → ok | | closed |
  | cart | open | charge → declined | checkout → refused | | |
  | cart | open | charge → exit | checkout → refused | | closed |
  | cart | closed | checkout | refused | | |
  """

  @pay_code """
  defmodule Pay do
    use GenServer
    def init(bank), do: {:ok, %{status: :open, bank: bank}}
    def handle_call(:checkout, _from, %{status: :closed} = state), do: {:reply, :refused, state}

    def handle_call(:checkout, _from, %{status: :open, bank: bank}) do
      case GenServer.call(bank, {:charge, 5}) do
        :paid -> {:reply, :ok, %{status: :closed, bank: bank}}
        :declined -> {:reply, :refused, %{status: :open, bank: bank}}
      end
    catch
      :exit, _ -> {:reply, :refused, %{status: :closed, bank: bank}}
    end
  end
  """

  # Runs every generated test on a server, and returns those that fail.
  defp failures(markdown, process, code, helpers, opts) do
    id = System.unique_integer([:positive])
    code = Regex.replace(~r/\Adefmodule \w+/, code, "defmodule Server#{id}")
    [{server, _}] = quietly(code)

    [{helper, _}] =
      quietly(
        Regex.replace(~r/\bServer\b/, helpers, inspect(server))
        |> String.replace("Helper", "Helper#{id}")
      )

    {:ok, protocol} = Protocol.parse("p.md", markdown)
    opts = Conformance.options!(protocol, process, opts)
    plan = Runner.plan(protocol, process, Conformance.table(protocol, process, opts), opts[:init])
    plan = Map.put(plan, :timeout, 200)

    for {step, index} <- Enum.with_index(plan.steps),
        {:error, message} <- [Task.await(Task.async(fn -> Runner.run(helper, plan, index) end))],
        do: {Runner.title(step), message}
  end

  defp quietly(code) do
    {modules, _} = ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(code) end)
    modules
  end

  defp cart(code, declined \\ "{:declined, :card_expired}") do
    failures(
      File.read!("examples/protocols/checkout.md"),
      :cart,
      code,
      """
      defmodule Helper do
        def start(%{payment: p, shopper: s}), do: GenServer.start_link(Server, {p, s})
        def message(:declined), do: #{declined}
      end
      """,
      state: :status
    )
  end

  defp sending(code) do
    failures(
      File.read!("examples/protocols/form_sending.md"),
      :sending,
      code,
      """
      defmodule Helper do
        def start(%{store: store} = p, step),
          do: GenServer.start_link(Server, {if(step.reply == :nothing, do: p.page, else: p.returned), store})
      end
      """,
      init: :start
    )
  end

  defp edit(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end

  test "each thing a server can get wrong fails the test for that transition" do
    assert cart(@cart) == []

    for {from, to, title, message} <- [
          {"status: :closed}", "status: :open}", "paying: charged",
           "the server is open, but the protocol says it's closed"},
          {"    send(state.shopper, :receipt)\n", "", "paying: charged",
           "didn't send receipt to shopper"},
          {"send(state.shopper, :receipt)",
           "send(state.shopper, :receipt)\n    send(state.shopper, :receipt)", "paying: charged",
           "sent :receipt to shopper, which the protocol doesn't have there"},
          {":receipt)", ":retry)", "paying: charged", "didn't send receipt"},
          {"{:declined, _reason}", "{:declined, :other}", "paying: declined",
           "the server crashed"}
        ] do
      assert [{failed, text}] = cart(edit(@cart, from, to))
      assert failed =~ title
      assert text =~ message
      assert text =~ ~r/p.md:\d+\z/
    end

    # A mistake on the way fails everything after it.
    assert [_, _, _] = failed = cart(edit(@cart, "{:reply, :accepted", "{:reply, :ok"))

    assert Enum.all?(failed, fn {_, text} ->
             text =~ "the reply was :ok, but the protocol says accepted"
           end)
  end

  test "checks later answers, tasks, timers and stopping" do
    assert sending(@sending) == []

    for {from, to, title, message} <- [
          {"    Enum.each(last, &GenServer.reply(&1, {:result, result}))\n", "", "store → stored",
           "the answer to a caller waiting on await never came"},
          {":forget, 1_000", ":expire, 1_000", "store → stored", "didn't send forget to sending"},
          {"{:stop, :normal, state}", "{:noreply, state}", "forget", "the server keeps running"},
          {"    Process.flag(:trap_exit, true)\n", "", "store → crash", "the server crashed"}
        ] do
      failed = sending(edit(@sending, from, to))
      assert Enum.any?(failed, fn {name, text} -> name =~ title and text =~ message end)
    end
  end

  test "answers the server's calls in each way the protocol has" do
    helper = """
    defmodule Helper do
      def start(%{bank: bank}), do: GenServer.start_link(Server, bank)
    end
    """

    assert failures(@pay, :cart, @pay_code, helper, state: :status) == []

    exits = edit(@pay_code, ~r/  catch\n.*?\n  end\n/s, "  end\n")
    assert [{title, text}] = failures(@pay, :cart, exits, helper, state: :status)
    assert title =~ "charge → exit"
    assert text =~ "the server crashed"

    wrong = edit(@pay_code, "{:charge, 5}", "{:refund, 5}")
    assert [{_, text} | _] = failures(@pay, :cart, wrong, helper, state: :status)
    assert text =~ "called bank with {:refund, 5}, but the protocol says charge → bank"
  end

  @lease """
  # Lease

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | user | client | idle | idle |
  | lease | server | held | held |

  ## Messages

  | Message | Kind | From | To | Replies |
  | --- | --- | --- | --- | --- |
  | renew | call | user | lease | ok, late |
  | expire | info | lease | lease | |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | lease | held | expire | | | stop or held |
  | lease | held | renew | ok or late | | held or stop |
  """

  @lease_code """
  defmodule Lease do
    use GenServer
    def init(_), do: {:ok, make_ref()}
    def handle_info({:expire, ref}, ref), do: {:stop, :normal, ref}
    def handle_info({:expire, _}, ref), do: {:noreply, ref}
    def handle_call({:renew, ref}, _from, ref), do: {:reply, :ok, ref}
    def handle_call({:renew, _}, _from, ref), do: {:stop, :normal, :late, ref}
  end
  """

  test "each next state of a transition gets its own test" do
    helper = """
    defmodule Helper do
      def start(_), do: GenServer.start_link(Server, nil)
      def message(:expire, %{next: :stopped, data: ref}), do: {:expire, ref}
      def message(:expire, _), do: {:expire, make_ref()}
      def message(:renew, %{next: :stopped}), do: {:renew, make_ref()}
      def message(:renew, %{reply: :late}), do: {:renew, make_ref()}
      def message(:renew, %{data: ref}), do: {:renew, ref}
    end
    """

    {:ok, protocol} = Protocol.parse("p.md", @lease)
    plan = Runner.plan(protocol, :lease, Conformance.table(protocol, :lease, []), nil)

    # Which reply goes with which state isn't known, so no test asks for a pair.
    assert Enum.map(plan.steps, &Runner.title/1) == [
             "held: expire → stops",
             "held: expire → stays held",
             "held: renew → replies ok, stays held or stops",
             "held: renew → replies late, stays held or stops",
             "held: renew → replies ok or late, stays held",
             "held: renew → replies ok or late, stops"
           ]

    assert failures(@lease, :lease, @lease_code, helper, []) == []

    # With a row for each outcome, the pairs are known.
    rows =
      edit(
        @lease,
        "| lease | held | renew | ok or late | | held or stop |",
        "| lease | held | renew | ok | | |\n| lease | held | renew | late | | stop |"
      )

    {:ok, protocol} = Protocol.parse("p.md", rows)
    plan = Runner.plan(protocol, :lease, Conformance.table(protocol, :lease, []), nil)

    assert plan.steps |> Enum.map(&Runner.title/1) |> Enum.drop(2) == [
             "held: renew → replies ok, stays held",
             "held: renew → replies late, stops"
           ]

    assert failures(rows, :lease, @lease_code, helper, []) == []

    never = edit(@lease_code, "{:stop, :normal, ref}", "{:noreply, ref}")
    assert [{"held: expire → stops", text}] = failures(@lease, :lease, never, helper, [])
    assert text =~ "keeps running. If it depends on the data, give message(:expire, step)"
  end

  @screen """
  # Screen

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | user | client | on | on |
  | screen | server | on | on |
  | disk | server | ready | ready |

  ## Messages

  | Message | Kind | From | To | Replies |
  | --- | --- | --- | --- | --- |
  | touch | cast | user | screen | |
  | render | info | screen | screen | |
  | frame | info | screen | user | |
  | save | call | screen | disk | saved |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | screen | on | touch | | render → screen | |
  | screen | on | render | | save → disk | |
  | screen | on | save → saved | | frame → user | |
  | disk | ready | save | saved | | |
  """

  # Writ asks for the data as soon as the message is there. With a pause its request comes before
  # the server's own message, and without one after it.
  for {order, pause} <- [{"before Writ looks", 0}, {"after Writ looked", 30}] do
    test "what a server sends itself is a step of its own, #{order}" do
      code = """
      defmodule Screen do
        use GenServer
        def init({user, disk}), do: {:ok, %{user: user, disk: disk}}

        def handle_cast(:touch, state) do
          Process.sleep(#{unquote(pause)})
          send(self(), :render)
          {:noreply, state}
        end

        def handle_info(:render, state) do
          :saved = GenServer.call(state.disk, :save)
          send(state.user, :frame)
          {:noreply, state}
        end
      end
      """

      helper = """
      defmodule Helper do
        def start(%{user: user, disk: disk}), do: GenServer.start_link(Server, {user, disk})
      end
      """

      failed = &failures(@screen, :screen, &1, helper, [])
      assert failed.(code) == []

      # The step that a mistake is in fails, and not the one before it.
      frame = "    send(state.user, :frame)\n"
      assert [{"on: render" <> _, text}] = failed.(edit(code, frame, ""))
      assert text =~ "didn't send frame to user"

      early = edit(code, "    send(self(), :render)\n", "    send(self(), :render)\n" <> frame)
      assert [{"on: touch" <> _, text}] = failed.(early)
      assert text =~ "the server sent :frame to user, which the protocol doesn't have there"
    end
  end

  test "says when a server leaves a state by itself" do
    markdown = """
    # Door

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | user | client | on | on |
    | door | server | shut, open | shut |

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    | push | cast | user | door | |
    | close | info | door | door | |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | door | shut | push | | close → door | open |
    | door | open | push | | | |
    | door | open | close | | | shut |
    | door | shut | close | | | |
    """

    code = """
    defmodule Door do
      use GenServer
      def init(_), do: {:ok, :shut}

      def handle_cast(:push, :shut) do
        send(self(), :close)
        {:noreply, :open}
      end

      def handle_cast(:push, :open), do: {:noreply, :open}
      def handle_info(:close, _), do: {:noreply, :shut}
    end
    """

    helper = "defmodule Helper do\n  def start(_), do: GenServer.start_link(Server, nil)\nend"

    assert [{"open: push" <> _, text}, {"open: close" <> _, _}] =
             failures(markdown, :door, code, helper, state: :self) |> Enum.sort(:desc)

    assert text =~ "the server went on from open to shut with a message that it sent itself"
  end

  test "a message that is sent only sometimes may be missing, but not wrong" do
    markdown =
      edit(
        File.read!("examples/protocols/checkout.md"),
        "receipt → shopper |",
        "receipt or nothing → shopper |"
      )

    helper = """
    defmodule Helper do
      def start(%{payment: p, shopper: s}), do: GenServer.start_link(Server, {p, s})
      def message(:declined), do: {:declined, :card_expired}
    end
    """

    run = &failures(markdown, :cart, &1, helper, state: :status)
    assert run.(@cart) == []
    assert run.(edit(@cart, "    send(state.shopper, :receipt)\n", "")) == []
    assert [{_, text}] = run.(edit(@cart, ":receipt)", ":retry)"))
    assert text =~ "sent :retry to shopper, which the protocol doesn't have there"
  end

  test "needs to see the state that its tests name" do
    assert_raise ArgumentError, ~r/need to know the state of Cart, .*open, paying, closed/, fn ->
      Writ.ProtocolCase.plan!(
        [server: Cart, file: "../examples/protocols/checkout.md", process: :cart],
        __ENV__
      )
    end
  end

  test "asks for the values it can't make up" do
    assert [{_, text}] = cart(@cart, "{:declined}")
    assert text =~ "the server crashed"

    assert [{_, text}] = cart(@cart, ":refused")
    assert text =~ "message(:declined) gave :refused, which isn't a :declined"
  end
end
