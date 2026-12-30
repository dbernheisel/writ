defmodule Writ.ProtocolCompilerTest do
  use ExUnit.Case, async: true

  # Builds small Mix projects, as Writ.CallersTest does.
  @moduletag :tmp_dir

  @protocol File.read!("examples/protocols/checkout.md")
  @cart File.read!("test/fixtures/cart.ex")
  @declined ~r/\n  def handle_cast\(\{:declined.*?\n  end\n/s

  defp project(dir, cart, opts \\ "state: :status", compilers \\ "Mix.compilers() ++ [:writ]") do
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Shop.MixProject do
      use Mix.Project
      def project, do: [app: :shop, version: "0.1.0", prune_code_paths: false, compilers: #{compilers}]
    end
    """)

    File.write!(Path.join(dir, "lib/checkout.md"), @protocol)
    use = "use GenServer\n  use Writ.Protocol, file: \"checkout.md\", process: :cart, #{opts}\n"
    File.write!(Path.join(dir, "lib/cart.ex"), edit(cart, "use GenServer\n", use))
  end

  defp edit(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end

  defp compile(dir, args \\ []), do: mix(dir, "compile", args)

  defp mix(dir, task, args, env \\ "dev") do
    ebin = Path.dirname(to_string(:code.which(Writ)))

    System.cmd("elixir", ["-pa", ebin, "-S", "mix", task | args],
      cd: dir,
      env: [{"MIX_ENV", env}, {"MIX_BUILD_PATH", nil}, {"MIX_EXS", nil}],
      stderr_to_stdout: true
    )
  end

  defp line(text),
    do: 1 + (@protocol |> String.split("\n") |> Enum.find_index(&String.contains?(&1, text)))

  test "a server fails to compile until it covers its protocol", %{tmp_dir: dir} do
    project(dir, edit(@cart, @declined, ""))
    missing = "Cart has no clause for declined while paying"
    row = line("| cart    | paying         | declined")

    assert {output, 1} = compile(dir)
    assert output =~ "error: lib/checkout.md:#{row}: #{missing}"

    # Nothing is left to compile, but the server is still incomplete.
    assert {output, 1} = compile(dir)
    assert output =~ missing

    project(dir, @cart)
    assert {output, 0} = compile(dir, ["--warnings-as-errors"])
    refute output =~ "warning"
  end

  test "a change to only the protocol is checked", %{tmp_dir: dir} do
    project(dir, @cart)
    assert {_, 0} = compile(dir)
    path = Path.join(dir, "lib/checkout.md")

    File.write!(
      path,
      edit(@protocol, "receipt → shopper | closed      |", "receipt → shopper | open        |")
    )

    assert {output, 1} = compile(dir)

    assert output =~
             ~r/error: lib\/cart.ex:\d+: Cart moves to closed on charged while paying, but the protocol says it moves to open/

    File.write!(
      path,
      edit(@protocol, "| cart    | paying         | charged ", "| cart | nowhere | charged")
    )

    assert {output, 1} = compile(dir)
    assert output =~ ~r/error: lib\/checkout.md:\d+: /

    File.rm!(path)
    assert {output, 1} = compile(dir)
    assert output =~ "error: lib/cart.ex:3: couldn't read the protocol lib/checkout.md"
  end

  test "what can't be read fails unless strict is false", %{tmp_dir: dir} do
    unread = edit(@cart, "    send(state.shopper, :receipt)\n", "")

    project(dir, unread)
    assert {output, 1} = compile(dir)
    assert output =~ "couldn't find where Cart sends the info receipt"

    project(dir, unread, "state: :status, strict: false")
    assert {output, 0} = compile(dir)
    assert output =~ "warning: lib/checkout.md:"

    project(dir, @cart, "state: :status, init: :receipt")
    assert {output, 1} = compile(dir)
    assert output =~ "error: lib/cart.ex:3: init: :receipt is not a message to cart"
  end

  test "a message to a server is checked wherever it is sent", %{tmp_dir: dir} do
    project(dir, @cart)
    page = Path.join(dir, "lib/page.ex")

    write = fn message ->
      File.write!(
        page,
        "defmodule Page do\n  def run(cart), do: GenServer.call(cart, #{message})\nend\n"
      )
    end

    write.(":checkout")
    assert {_, 0} = compile(dir, ["--warnings-as-errors"])

    write.("{:checkout, 1}")
    File.write!(page, String.replace(File.read!(page), "(cart, {", "(Cart, {"))
    assert {output, 1} = compile(dir)

    # A name without a Pattern is what the server's clauses take.
    assert output =~
             "error: lib/page.ex:2: Page.run/1 calls Cart {:checkout, integer()}, but " <>
               "lib/checkout.md has no such call to cart; it has the call :checkout"

    write.(":chekout")
    File.write!(page, String.replace(File.read!(page), "(cart, :", "(Cart, :"))
    assert {output, 1} = compile(dir)

    assert output =~
             "error: lib/page.ex:2: Page.run/1 calls Cart :chekout, but lib/checkout.md has no such call to cart"

    # Only the protocol changes, and the caller is still checked.
    write.(":checkout")
    File.write!(page, String.replace(File.read!(page), "(cart, :", "(Cart, :"))
    assert {_, 0} = compile(dir)
    path = Path.join(dir, "lib/checkout.md")
    File.write!(path, String.replace(@protocol, "checkout ", "purchase "))
    assert {output, 1} = compile(dir)
    assert output =~ "error: lib/page.ex:2: Page.run/1 calls Cart :checkout"

    # Every call has to be compared with a protocol.
    File.write!(path, @protocol)
    write.(":hello")
    assert {_, 0} = compile(dir)
    mix = Path.join(dir, "mix.exs")
    File.write!(mix, edit(File.read!(mix), "app: :shop,", "app: :shop, writ: [calls: :all],"))
    assert {output, 1} = compile(dir)
    assert output =~ "couldn't tell which server Page.run/1 calls :hello"
  end

  test "a protocol that can deadlock fails to compile", %{tmp_dir: dir} do
    project(dir, @cart)
    path = Path.join(dir, "lib/checkout.md")
    assert {_, 0} = compile(dir)

    # The shopper calls, and the cart never answers.
    changed =
      edit(
        @protocol,
        "| cart    | open           | checkout            | accepted |",
        "| cart | open | checkout | later |"
      )

    File.write!(path, changed)
    assert {output, 1} = compile(dir)
    assert output =~ ~r/error: lib\/checkout.md:\d+: .*shopper.* wait/
    assert output =~ "\n  1. shopper (browsing)"

    # The result is kept, and still fails.
    assert {again, 1} = compile(dir)
    assert again =~ "\n  1. shopper (browsing)"
  end

  test "a server that names its protocol can be tested against it", %{tmp_dir: dir} do
    project(dir, @cart)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()")

    File.write!(Path.join(dir, "test/cart_test.exs"), """
    defmodule CartTest do
      use Writ.ProtocolCase, server: Cart
      def start(%{payment: p, shopper: s}), do: GenServer.start_link(Cart, {p, s})
      def message(:declined), do: {:declined, :card_expired}
    end
    """)

    assert {output, 0} = mix(dir, "test", [], "test")
    assert output =~ "3 passed" or output =~ "3 tests, 0 failures"

    # What the compiler can't read, the test does.
    helper = edit(@cart, "%{state | status: :closed}", "Map.merge(state, %{status: :open})")
    project(dir, helper)
    assert {_, 0} = compile(dir)
    assert {output, code} = mix(dir, "test", [], "test")
    assert code != 0

    assert output =~
             "paying: charged → moves to closed: the server is open, but the protocol says it's closed"

    assert output =~ ~r/lib\/checkout.md:\d+/
  end

  test "warns when the project doesn't run the compiler", %{tmp_dir: dir} do
    project(dir, @cart, "state: :status", "Mix.compilers()")
    assert {output, 0} = compile(dir)
    assert output =~ "Cart isn't checked against lib/checkout.md"
  end

  test "@writs names the protocol", %{tmp_dir: dir} do
    project(dir, edit(@cart, @declined, ""))
    path = Path.join(dir, "lib/cart.ex")
    source = File.read!(path)
    option = "use Writ.Protocol, file: \"checkout.md\", process"

    File.write!(
      path,
      edit(source, option, "@writs \"checkout.md\"\n  use Writ.Protocol, process")
    )

    assert {output, 1} = compile(dir)
    assert output =~ "Cart has no clause for declined while paying"
    refute output =~ "never used"
  end

  test "says when there is nothing to check", %{tmp_dir: dir} do
    project(dir, @cart)
    path = Path.join(dir, "lib/cart.ex")
    checked = File.read!(path)
    File.write!(path, @cart)
    text = "Writ: no policies and no protocols, so nothing was checked."

    assert {output, 0} = compile(dir, ["--warnings-as-errors"])
    assert output =~ text <> " These GenServers have no protocol:\n  Cart\n"

    # Once is enough, until it changes.
    assert {output, 0} = compile(dir)
    refute output =~ text

    File.write!(
      Path.join(dir, "lib/till.ex"),
      "defmodule Till do\n  use GenServer\n  def init(s), do: {:ok, s}\nend"
    )

    assert {output, 0} = compile(dir)
    assert output =~ "no protocol:\n  Cart\n  Till\n"

    File.write!(path, checked)
    assert {output, 0} = compile(dir, ["--force"])
    refute output =~ text
  end

  test "a protocol in the module itself is checked and tested", %{tmp_dir: dir} do
    project(dir, @cart)
    File.rm!(Path.join(dir, "lib/checkout.md"))
    path = Path.join(dir, "lib/cart.ex")
    option = "use Writ.Protocol, file: \"checkout.md\", process"

    inline =
      "import Writ.Sigil\n  @writs ~WRIT\"\"\"\n#{@protocol}\n\"\"\"\n  use Writ.Protocol, process"

    whole = path |> File.read!() |> edit(option, inline)
    File.write!(path, whole)

    assert {output, 0} = compile(dir, ["--warnings-as-errors"])
    refute output =~ "warning"

    # The line of the module that has the row.
    File.write!(path, edit(whole, @declined, ""))
    [_, row] = String.split(whole, "| cart    | paying         | declined", parts: 2)
    line = 1 + length(String.split(whole, "\n")) - length(String.split(row, "\n"))
    missing = "error: lib/cart.ex:#{line}: Cart has no clause for declined while paying"
    assert {output, 1} = compile(dir)
    assert output =~ missing

    # Alone, the compiler finds the same, but Mix only makes `mix compile` fail for it.
    assert {alone, _} = mix(dir, "compile.writ", ["--force"])
    problems = &(~r/^(error|warning): .*/m |> Regex.scan(&1, capture: :first) |> Enum.sort())
    assert problems.(alone) == problems.(output)

    # Tests read it from the server.
    File.write!(path, whole)
    assert {_, 0} = compile(dir)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()")

    File.write!(Path.join(dir, "test/cart_test.exs"), """
    defmodule CartTest do
      use Writ.ProtocolCase, server: Cart
      def start(%{payment: payment, shopper: shopper}), do: GenServer.start_link(Cart, {payment, shopper})
      def message(:declined), do: {:declined, :card_expired}
    end
    """)

    assert {output, 0} = mix(dir, "test", [], "test")
    assert output =~ "3 passed"
  end

  test "the order events example fails as its page says", %{tmp_dir: dir} do
    project(dir, @cart)
    source = File.read!("examples/protocols/orders.ex")

    protocols =
      for name <- ["packing.md", "revenue.md"],
          do: {name, File.read!("examples/protocols/#{name}")}

    without = fn text, part -> edit(text, ~r/^.*#{Regex.escape(part)}.*\n/m, "") end
    write = fn name, text -> File.write!(Path.join([dir, "lib", name]), text) end

    [_, sent, packing, revenue] =
      Regex.run(
        ~r/^error: (lib.orders.ex.*?)\n.*^error: (lib.packing.*?)\nerror: (lib.revenue.*?)\n/ms,
        File.read!("docs/order_events.md")
      )

    write.("orders.ex", without.(source, "handle_info({:cancelled"))
    for {name, text} <- protocols, do: write.(name, without.(text, "cancelled"))
    assert {output, 1} = compile(dir)
    assert output =~ sent

    for {name, text} <- protocols, do: write.(name, text)
    assert {output, 1} = compile(dir)
    assert output =~ packing
    assert output =~ revenue

    write.("orders.ex", source)
    assert {_, 0} = compile(dir)
  end
end
