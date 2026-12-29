Code.require_file("fixtures/cart.ex", __DIR__)
Code.require_file("fixtures/form_sending.ex", __DIR__)

defmodule Writ.WalkTest.CartTest do
  use Writ.ProtocolCase,
    server: Cart,
    file: "../examples/protocols/checkout.md",
    process: :cart,
    state: :status,
    walks: 50,
    async: true

  def start(%{payment: payment, shopper: shopper}),
    do: GenServer.start_link(Cart, {payment, shopper})

  def generate(:declined), do: {:declined, StreamData.string(:alphanumeric)}
end

defmodule Writ.WalkTest.FormSendingTest do
  use Writ.ProtocolCase,
    server: FormSending,
    file: "../examples/protocols/form_sending.md",
    process: :sending,
    init: :start,
    walks: 50,
    async: true

  def start(%{store: store} = processes, step) do
    owner = if step.reply == :nothing, do: processes.page, else: processes.returned
    GenServer.start_link(FormSending, {owner, store})
  end
end

defmodule Writ.WalkTest do
  # Capturing the compiler's warnings is global.
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  @checkout "../examples/protocols/checkout.md"
  @sending_file "../examples/protocols/form_sending.md"
  @cart File.read!(Path.expand("fixtures/cart.ex", __DIR__))
  @sending File.read!(Path.expand("fixtures/form_sending.ex", __DIR__))

  @cart_case """
    def start(%{payment: p, shopper: s}), do: GenServer.start_link(Server, {p, s})
    def message(:declined), do: {:declined, "late"}
  """

  @sending_case """
    def start(%{store: store, returned: returned}, _step),
      do: GenServer.start_link(Server, {returned, store})
  """

  # What the generated tests and the walks say of a server: `{failed tests, :ok or message}`.
  defp verdicts(code, options, callbacks) do
    id = System.unique_integer([:positive])
    server = "Walked#{id}"
    code = Regex.replace(~r/\Adefmodule \w+/, code, "defmodule #{server}")

    test = """
    defmodule #{server}Test do
      use Writ.ProtocolCase, [server: #{server}, register: false, timeout: 300, walks: 60] ++ #{inspect(options)}
      #{Regex.replace(~r{\bServer\b}, callbacks, server)}
    end
    """

    {[{test, _} | _], _} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Code.compile_string(code)
        Code.compile_string(test, __ENV__.file)
      end)

    plan = test.__writ_plan__()

    failed =
      for {_, index} <- Enum.with_index(plan.steps),
          {:error, message} <- [
            Task.await(Task.async(fn -> Writ.ProtocolCase.run(test, index) end))
          ],
          do: message

    case Writ.Protocol.Walk.run(test, plan, 0) do
      {:error, message} ->
        {failed, message}

      {:ok, missed} ->
        Process.put(:missed, Writ.ProtocolCase.missed(missed, plan) |> IO.iodata_to_binary())
        {failed, :ok}
    end
  end

  defp cart(code, callbacks \\ @cart_case),
    do: verdicts(code, [file: @checkout, process: :cart, state: :status], callbacks)

  defp edit(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end

  defp steps(message), do: length(Regex.scan(~r/^  \d+\. /m, message))

  test "finds a mistake that one transition shows, as the other tests do" do
    assert {[], :ok} = cart(@cart)
    {failed, walk} = cart(edit(@cart, "status: :open}}", "status: :closed}}"))
    assert [_ | _] = failed
    assert walk =~ "1. open: checkout → replied :accepted, moved to paying"

    assert walk =~
             ~s(paying: declined, {:declined, "late"}: the server is closed, but the protocol says it's open)

    assert steps(walk) == 1
    assert walk =~ "mix test --seed 0"
  end

  test "finds what goes wrong the second time" do
    code =
      @cart
      |> edit("status: :open]", "status: :open, declined: 0]")
      |> edit("status: :open}}", "status: :open, declined: state.declined + 1}}")
      |> edit(
        "send(state.shopper, :receipt)",
        "if state.declined < 2, do: send(state.shopper, :receipt)"
      )

    assert {[], walk} = cart(code)
    assert walk =~ "paying: charged: the server didn't send receipt to shopper"
    # Two declined payments, and the checkout before the one that goes wrong.
    assert steps(walk) == 5
  end

  test "finds that a third caller is forgotten" do
    code =
      edit(@sending, "pages: [from | state.pages]", "pages: Enum.take([from | state.pages], 2)")

    options = [file: @sending_file, process: :sending, init: :start]
    assert {_, :ok} = verdicts(@sending, options, @sending_case)
    {failed, walk} = verdicts(code, options, @sending_case)
    # Only for the reply that this start/2 doesn't lead to.
    assert Enum.all?(failed, &(&1 =~ "replies nothing"))
    assert walk =~ "the answer to a caller waiting on await never came"
    assert steps(walk) == 3
  end

  test "finds data that a server doesn't take" do
    code =
      edit(
        @cart,
        "{:declined, _reason}, %{status: :paying} = state)",
        "{:declined, reason}, %{status: :paying} = state) when byte_size(reason) < 5"
      )

    generated =
      String.replace(
        @cart_case,
        "message(:declined), do: {:declined, \"late\"}",
        "generate(:declined), do: {:declined, StreamData.string(:alphanumeric)}"
      ) <> "def message(:declined, %{never: _}), do: nil"

    assert {[], :ok} = cart(code)
    {_, walk} = cart(code, generated)
    assert walk =~ "no function clause matching"
    # The shortest that it doesn't take.
    assert [_, reason] = Regex.run(~r/paying: declined.*?{:declined, "(\w+)"}/s, walk)
    assert byte_size(reason) < 9
  end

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
  | checkout | call | shopper | cart | `{:checkout, integer}` | ok, refused |
  | charge | call | cart | bank | `{:charge, _}` | paid, declined |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | cart | open | checkout | later | charge → bank | |
  | cart | open | charge → paid | checkout → ok | | closed |
  | cart | open | charge → declined | checkout → refused | | |
  | cart | open | charge → exit | checkout → refused | | |
  | cart | closed | checkout | refused | | |
  """

  @pay_code """
  defmodule Pay do
    use GenServer
    def init(bank), do: {:ok, %{status: :open, bank: bank, declined: false}}
    def handle_call({:checkout, _}, _from, %{status: :closed} = state), do: {:reply, :refused, state}

    def handle_call({:checkout, sum}, _from, %{status: :open, bank: bank} = state) do
      case GenServer.call(bank, {:charge, sum}) do
        :paid -> {:reply, :ok, %{state | status: :closed}}
        :declined -> {:reply, :refused, %{state | declined: true}}
      end
    catch
      :exit, _ -> {:reply, :refused, state}
    end
  end
  """

  @tag :tmp_dir
  test "answers the server's calls, also after a stand-in has gone", %{tmp_dir: dir} do
    path = Path.join(dir, "pay.md")
    File.write!(path, @pay)
    options = [file: path, process: :cart, state: :status]
    start = "def start(%{bank: bank}), do: GenServer.start_link(Server, bank)"
    message = start <> "\ndef message(:checkout), do: {:checkout, 5}"
    assert {[], :ok} = verdicts(@pay_code, options, message)

    # Paid after a declined payment, it takes another order.
    code =
      edit(
        @pay_code,
        "%{status: :closed} = state), do: {:reply, :refused, state}",
        "%{status: :closed} = state), do: {:reply, if(state.declined, do: :ok, else: :refused), state}"
      )

    assert {[], walk} = verdicts(code, options, message)
    assert walk =~ "charge → declined, replied :refused, stayed open"
    assert walk =~ "charge → paid, replied :ok, moved to closed"
    assert walk =~ "the reply was :ok, but the protocol says refused"
    assert steps(walk) == 2

    # The integer comes from the pattern.
    limit =
      edit(
        @pay_code,
        "{:reply, :ok, %{state",
        "{:reply, (if sum < -3, do: :no, else: :ok), %{state"
      )

    {_, walk} = verdicts(limit, options, start)
    assert walk =~ ~r/checkout, {:checkout, -\d+}: the reply was :no, but the protocol says ok/
  end

  test "says which data it needs, and that a walk needs a number" do
    without =
      String.replace(
        @cart_case,
        "message(:declined), do: {:declined, \"late\"}",
        "message(:other), do: 1"
      )

    assert {_, walk} = cart(@cart, without)
    assert walk =~ "no function clause matching"

    assert_raise ArgumentError, ~r/expected walks: to be a positive number/, fn ->
      Writ.ProtocolCase.plan!(
        [server: Cart, file: @checkout, process: :cart, walks: :many],
        __ENV__
      )
    end
  end

  test "a pattern that says too little needs a value" do
    dir = System.tmp_dir!()
    path = Path.join(dir, "writ_walk_#{System.unique_integer([:positive])}.md")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, String.replace(@pay, "`{:checkout, integer}`", "`{:checkout, _}`"))
    start = "def start(%{bank: bank}), do: GenServer.start_link(Server, bank)"
    {_, walk} = verdicts(@pay_code, [file: path, process: :cart, state: :status], start)
    assert walk =~ "define generate(:checkout) or message(:checkout)"
    assert walk =~ "to give a value like {:checkout, _}"
  end

  test "says which transitions no walk took" do
    assert {[], :ok} = cart(@cart)
    assert Process.get(:missed) == ""

    options = [file: @checkout, process: :cart, state: :status]
    # Nobody gets past the first message.
    assert {[], :ok} = verdicts(@cart, [walk_length: 1] ++ options, @cart_case)
    text = Process.get(:missed)
    assert text =~ ~r/^\ncart: \d+ of \d+ transitions weren't reached in 60 random walks\n/
    assert text =~ ~r/  paying: declined → moves to open \(.*checkout\.md:\d+\)/
    refute text =~ "  open: checkout → replies accepted, moves to paying"
  end

  test "each reply and next state counts by itself" do
    dir = System.tmp_dir!()
    path = Path.join(dir, "writ_walk_#{System.unique_integer([:positive])}.md")
    on_exit(fn -> File.rm(path) end)

    File.write!(path, """
    # Lease

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | user | client | on | on |
    | lease | server | held | held |

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    | renew | call | user | lease | ok, late |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | lease | held | renew | ok or late | | held or stop |
    """)

    code = """
    defmodule Lease do
      use GenServer
      def init(_), do: {:ok, nil}
      def handle_call(:renew, _from, state), do: {:reply, :ok, state}
    end
    """

    start = "def start(_), do: GenServer.start_link(Server, nil)"
    {_, walk} = verdicts(code, [file: path, process: :lease], start)
    assert walk == :ok

    missed = Process.get(:missed) |> String.split("\n") |> Enum.filter(&(&1 =~ "held: renew"))
    assert [late, stops] = missed
    assert late =~ "replies late, stays held or stops"
    assert stops =~ "replies ok or late, stops"
  end

  test "the same seed gives the same walk" do
    code = edit(@cart, "send(state.shopper, :retry)", ":ok")
    {_, first} = cart(code)
    {_, second} = cart(code)
    strip = &Regex.replace(~r/Walked\d+/, &1, "")
    assert strip.(first) == strip.(second)
  end
end
