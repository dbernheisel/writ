defmodule Writ.DependenciesTest do
  use ExUnit.Case, async: true

  # Builds a small Mix project with a dependency that has a server.
  @moduletag :tmp_dir

  # The state called running was once taken for Writ's own word for not having stopped.
  @protocol """
  # Ticker

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | ticker | server | running | running |
  | page | server | live | live |
  | mount | client | loading, waiting, done | loading |
  | exchange | client | open, trading, closed | open |

  ## Messages

  | Message | Kind | From | To | Pattern | Replies |
  | --- | --- | --- | --- | --- | --- |
  | subscribe | call | mount | ticker | `{:subscribe, pid}` | subscribed, full |
  | trade | cast | exchange | ticker | `{:trade, string, integer}` | |
  | halt | cast | exchange | ticker | | |
  | price | info | ticker | page | `{:price, string, integer}` | |
  | halted | info | ticker | page | `:halted` | |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | ticker | running | subscribe | subscribed or full | | |
  | ticker | running | trade | | price → page | |
  | ticker | running | halt | | halted → page | |
  | exchange | open | | | trade → ticker | trading |
  | exchange | trading | | | halt → ticker | closed |
  | mount | loading | | | subscribe → ticker | waiting |
  | mount | waiting | subscribe → subscribed | | | done |
  | mount | waiting | subscribe → full | | | done |
  | page | live | price | | | |
  | page | live | halted | | | |

  ## Finished

  | Process | In |
  | --- | --- |
  | exchange | closed |
  | mount | done |
  """

  @ticker """
  defmodule Ticker do
    use GenServer

    def subscribe(ticker), do: GenServer.call(ticker, {:subscribe, self()})

    def init(page), do: {:ok, %{page: page}}
    def handle_call({:subscribe, _pid}, _from, %{page: nil} = state), do: {:reply, :full, state}
    def handle_call({:subscribe, pid}, _from, state), do: {:reply, :subscribed, %{state | page: pid}}

    def handle_cast({:trade, symbol, cents}, state) do
      send(state.page, {:price, symbol, cents})
      {:noreply, state}
    end

    def handle_cast(:halt, state) do
      send(state.page, :halted)
      {:noreply, state}
    end
  end
  """

  # The callbacks that a LiveView has.
  @page """
  defmodule Page do
    use Writ.Protocol, file: "../ticker.md", process: :page

    def mount(_params, _session, socket) do
      case Ticker.subscribe(Ticker) do
        :subscribed -> {:ok, socket}
        :full -> {:ok, socket}
      end
    end

    def handle_event("trade", _value, socket) do
      GenServer.cast(Ticker, {:trade, "ACME", 100})
      {:noreply, socket}
    end

    def handle_info({:price, _symbol, _cents}, socket), do: {:noreply, socket}
    def handle_info(:halted, socket), do: {:noreply, socket}
  end
  """

  @named ~s([{Ticker, file: "ticker.md", process: :ticker}])

  defp project(dir, files \\ []) do
    files = Map.new(files)
    File.mkdir_p!(Path.join(dir, "ticker/lib"))
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "ticker/mix.exs"), """
    defmodule Ticker.MixProject do
      use Mix.Project
      def project, do: [app: :ticker, version: "0.1.0", prune_code_paths: false]
    end
    """)

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Shop.MixProject do
      use Mix.Project

      def project do
        [
          app: :shop,
          version: "0.1.0",
          prune_code_paths: false,
          compilers: Mix.compilers() ++ [:writ],
          writ: [protocols: #{files[:named] || @named}],
          deps: [{:ticker, path: "ticker"}]
        ]
      end
    end
    """)

    File.write!(Path.join(dir, "ticker.md"), files[:protocol] || @protocol)
    File.write!(Path.join(dir, "ticker/lib/ticker.ex"), files[:ticker] || @ticker)
    File.write!(Path.join(dir, "lib/page.ex"), files[:page] || @page)
  end

  defp edit(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end

  defp compile(dir, args \\ []) do
    ebin = Path.dirname(to_string(:code.which(Writ)))

    System.cmd("elixir", ["-pa", ebin, "-S", "mix", "compile" | args],
      cd: dir,
      env: [{"MIX_ENV", "dev"}, {"MIX_BUILD_PATH", nil}, {"MIX_EXS", nil}],
      stderr_to_stdout: true
    )
  end

  test "an upgrade that sends another message fails", %{tmp_dir: dir} do
    project(dir)
    assert {output, 0} = compile(dir, ["--warnings-as-errors"])
    refute output =~ "warning"

    # Only the dependency changes.
    for {from, to, message} <- [
          {"send(state.page, :halted)", "send(state.page, {:halted, :now})",
           "Ticker sends the info {:halted, :now}, which the protocol doesn't have"},
          {"send(state.page, :halted)",
           "send(state.page, :halted)\n      send(state.page, :resumed)",
           "Ticker sends the info :resumed, which the protocol doesn't have"},
          {"{:price, symbol, cents})", "{:price, symbol})",
           "couldn't find where Ticker sends the info price"}
        ] do
      project(dir, ticker: edit(@ticker, from, to))
      assert {output, 1} = compile(dir)
      assert output =~ message
    end

    project(dir)
    assert {_, 0} = compile(dir)
  end

  test "an upgrade that takes another message fails", %{tmp_dir: dir} do
    project(dir, ticker: edit(@ticker, "{:trade, symbol, cents}", "{:trade, symbol, cents, _at}"))
    assert {output, 1} = compile(dir)
    assert output =~ "Ticker has no clause for trade while running"
  end

  test "a clause of the dependency that can't be decided isn't the project's problem", %{
    tmp_dir: dir
  } do
    ticker =
      edit(
        @ticker,
        "{:trade, symbol, cents}, state) do",
        "{:trade, symbol, cents}, state) when map_size(state) > 0 do"
      )

    project(dir, ticker: ticker)
    assert {output, 0} = compile(dir, ["--warnings-as-errors"])
    refute output =~ "may have no clause"
  end

  test "what the project sends to it is compared", %{tmp_dir: dir} do
    project(dir, page: edit(@page, ~s({:trade, "ACME", 100}), ~s({:trade, "ACME"})))
    assert {output, 1} = compile(dir)

    assert output =~
             "error: lib/page.ex:12: Page.handle_event/3 casts to Ticker {:trade, binary()}, but ticker.md has no such cast"
  end

  test "a case has to take each of its replies", %{tmp_dir: dir} do
    project(dir, page: edit(@page, "      :full -> {:ok, socket}\n", ""))
    assert {output, 1} = compile(dir)
    assert output =~ "Ticker.subscribe/1 can return :full, but this case doesn't handle it"
  end

  test "a page has to take each message that it sends", %{tmp_dir: dir} do
    project(dir,
      page: edit(@page, "  def handle_info(:halted, socket), do: {:noreply, socket}\n", "")
    )

    assert {output, 1} = compile(dir)
    assert output =~ "Page has no clause for halted while live"
  end

  test "a protocol in the dependency's own module is found", %{tmp_dir: dir} do
    inline =
      "use GenServer\n  import Writ.Sigil\n  @writs ~WRIT\"\"\"\n#{@protocol}\n\"\"\"\n" <>
        "  use Writ.Protocol, process: :ticker\n"

    ticker = edit(@ticker, "use GenServer\n", inline)
    page = edit(@page, "  use Writ.Protocol, file: \"../ticker.md\", process: :page\n", "")
    wrong = edit(page, ~s({:trade, "ACME", 100}), ~s({:trade, "ACME"}))
    project(dir, named: "[]", ticker: ticker, page: wrong)
    File.rm!(Path.join(dir, "ticker.md"))

    assert {output, 1} = compile(dir)
    assert output =~ "Ticker {:trade, binary()}, but ticker/lib/ticker.ex has no such cast"

    File.write!(Path.join(dir, "lib/page.ex"), page)
    assert {_, 0} = compile(dir)
  end

  test "a protocol that the dependency names itself is found", %{tmp_dir: dir} do
    ticker =
      edit(
        @ticker,
        "use GenServer\n",
        "use GenServer\n  use Writ.Protocol, file: \"ticker.md\", process: :ticker\n"
      )

    page = edit(@page, "  use Writ.Protocol, file: \"../ticker.md\", process: :page\n", "")
    wrong = edit(page, ~s({:trade, "ACME", 100}), ~s({:trade, "ACME"}))
    project(dir, named: "[]", ticker: ticker, page: wrong)

    # Without its file there is nothing to compare with.
    File.rm!(Path.join(dir, "ticker.md"))
    assert {_, 0} = compile(dir)

    # One that can't be read is the dependency's mistake.
    File.write!(
      Path.join(dir, "ticker/lib/ticker.md"),
      edit(@protocol, "| page | server |", "| page | sever |")
    )

    assert {output, 0} = compile(dir)
    assert output =~ ~r{warning: ticker/lib/ticker.md:\d+: Ticker's protocol can't be used: }

    File.write!(Path.join(dir, "ticker/lib/ticker.md"), @protocol)
    assert {output, 1} = compile(dir)
    assert output =~ "Ticker {:trade, binary()}, but ticker/lib/ticker.md has no such cast"

    File.write!(Path.join(dir, "lib/page.ex"), page)
    assert {_, 0} = compile(dir)
  end

  test "a module that no dependency has is an error", %{tmp_dir: dir} do
    project(dir, named: ~s([{Tikcer, file: "ticker.md", process: :ticker}]))
    assert {output, 1} = compile(dir)

    assert output =~
             "error: mix.exs:1: writ: [protocols: ...]: no dependency has the module Tikcer"
  end
end
