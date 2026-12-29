defmodule Writ.TopicsTest do
  # Keeping debug information is a global option.
  use ExUnit.Case, async: false

  # Compiles small sets of modules to .beam files and reads those. Nothing runs, so
  # Phoenix.PubSub needn't be there.
  alias Writ.{Beams, Callers, Protocol}

  @moduletag :tmp_dir

  setup_all do
    debug_info = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)
    on_exit(fn -> Code.put_compiler_option(:debug_info, debug_info) end)
  end

  @protocol """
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
  | count | call | inventory | shelf | | counted |

  ## Topics

  | Topic | In | To |
  | --- | --- | --- |
  TOPIC

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | shelf | open | in_stock | | | |
  | shelf | open | sold_out | | | |
  | shelf | open | count | counted | | |
  """

  @pubsub ~S(| `"stock"` | `Shop.PubSub` | shelf |)
  @registry ~S(| `{:stock, _}` | `Shop.Registry` | shelf |)
  @pg "| `:stock` | `:pg` | shelf |"

  @join_pubsub ~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock")|
  @join_registry "Registry.register(Shop.Registry, {:stock, 1}, [])"
  @join_pg ":pg.join(:stock, self())"

  defp shelf(join, more \\ "") do
    """
    defmodule Shelf do
      use GenServer
      use Writ.Protocol, file: "stock.md", process: :shelf

      def init(_) do
        #{join}
        {:ok, %{}}
      end

      def handle_info({:stock, _, status}, state) when status in [:in_stock, :sold_out],
        do: {:noreply, state}

      def handle_call(:count, _from, state), do: {:reply, :counted, state}
      #{more}
    end
    """
  end

  # Names are global, so each test has its own.
  defp check(dir, topic, sources, opts \\ []) do
    id = "T#{System.unique_integer([:positive])}"
    {protocol, opts} = Keyword.pop(opts, :protocol, @protocol)
    {endpoint, opts} = Keyword.pop(opts, :endpoint)
    {full?, opts} = Keyword.pop(opts, :full, false)

    opts =
      if endpoint,
        do: [endpoints: %{Module.concat(id, endpoint) => Shop.PubSub}] ++ opts,
        else: opts

    protocol = String.replace(protocol, "TOPIC", topic)
    assert {:ok, _} = Protocol.parse("stock.md", protocol)
    File.write!(Path.join(dir, "stock.md"), protocol)
    dir |> Path.join("*.beam") |> Path.wildcard() |> Enum.each(&File.rm!/1)

    names = for source <- sources, [_, name] <- Regex.scan(~r/defmodule (\w+)/, source), do: name

    code =
      Enum.map_join(sources, "\n", fn source ->
        Regex.replace(~r/(?<![.\w])(#{Enum.join(names, "|")})\b/, source, "#{id}.\\1")
      end)

    code = String.replace(code, ~s("stock.md"), inspect(Path.join(dir, "stock.md")))
    path = Path.join(dir, "code.ex")
    File.write!(path, code)
    {modules, _} = ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(code, path) end)

    for {module, binary} <- modules do
      File.write!(Path.join(dir, "#{module}.beam"), binary)
      :code.purge(module)
      :code.delete(module)
    end

    file = dir |> Path.join("stock.md") |> Path.relative_to_cwd()
    text = &(&1 |> String.replace(id <> ".", "") |> String.replace(file, "stock.md"))

    for finding <- Callers.check(Beams.read(dir), opts) do
      if full?,
        do: %{finding | message: text.(finding.message)},
        else: {finding.severity, text.(finding.message)}
    end
  end

  defp problems(findings), do: for({severity, text} <- findings, severity != :note, do: text)

  # One function that sends a message to the topic, in each of the ways there are.
  @senders [
    {@pubsub, @join_pubsub,
     [
       ~S|Phoenix.PubSub.broadcast(Shop.PubSub, "stock", MESSAGE)|,
       ~S|Phoenix.PubSub.broadcast!(Shop.PubSub, "stock", MESSAGE)|,
       ~S|Phoenix.PubSub.local_broadcast(Shop.PubSub, "stock", MESSAGE)|,
       ~S|Phoenix.PubSub.broadcast_from(Shop.PubSub, self(), "stock", MESSAGE)|,
       ~S|Phoenix.PubSub.direct_broadcast(node(), Shop.PubSub, "stock", MESSAGE)|
     ]},
    {@registry, @join_registry,
     [
       """
       Registry.dispatch(Shop.Registry, {:stock, 1}, fn entries ->
         for {pid, _} <- entries, do: send(pid, MESSAGE)
       end)
       """,
       """
       Registry.dispatch(Shop.Registry, {:stock, 1}, fn entries ->
         Enum.each(entries, fn {pid, _value} -> send(pid, MESSAGE) end)
       end, parallel: true)
       """,
       """
       Shop.Registry
       |> Registry.lookup({:stock, 1})
       |> Enum.each(fn {pid, _} -> send(pid, MESSAGE) end)
       """,
       """
       case Registry.lookup(Shop.Registry, {:stock, 1}) do
         [{pid, _}] -> send(pid, MESSAGE)
         [] -> :none
       end
       """
     ]},
    {@pg, @join_pg,
     [
       "for pid <- :pg.get_members(:stock), do: send(pid, MESSAGE)",
       "Enum.each(:pg.get_members(:pg, :stock), &send(&1, MESSAGE))",
       "for pid <- :pg.get_local_members(:stock), node(pid) == node(), do: send(pid, MESSAGE)",
       """
       members = :pg.get_members(:stock)
       Enum.map(members, fn pid -> send(pid, MESSAGE) end)
       """
     ]}
  ]

  for {{topic, join, ways}, index} <- Enum.with_index(@senders), way <- ways do
    @topic_row topic
    @join join
    @way way
    test "#{index}: compares what goes through #{way}", %{tmp_dir: dir} do
      sender = fn message ->
        """
        defmodule Inventory do
          def tell(sku) do
            #{String.replace(@way, "MESSAGE", message)}
          end
        end
        """
      end

      assert check(dir, @topic_row, [shelf(@join), sender.("{:stock, sku, :sold_out}")]) == []

      assert [text] =
               problems(
                 check(dir, @topic_row, [shelf(@join), sender.("{:stock, sku, :retired}")])
               )

      assert text =~ "Inventory.tell/1 sends Shelf {:stock, "
      assert text =~ ":retired} on the topic"
      assert text =~ "but stock.md has no such info to shelf"
      assert text =~ "; it has the info {:stock, _, :in_stock} and"
    end
  end

  test "reads the message in the function that makes it", %{tmp_dir: dir} do
    sender = """
    defmodule Inventory do
      @topic "stock"
      def sold_out(sku), do: publish(sku, :sold_out)
      def retire(sku), do: publish(sku, :retired)

      def either(sku, gone?) do
        status = if gone?, do: :gone, else: :in_stock
        publish(sku, status)
      end

      defp publish(sku, status) do
        with :ok <- Phoenix.PubSub.broadcast(Shop.PubSub, @topic, {:stock, sku, status}), do: :ok
      end
    end
    """

    assert [either, retire] =
             dir |> check(@pubsub, [shelf(@join_pubsub), sender]) |> problems() |> Enum.sort()

    assert either =~ "Inventory.either/2 sends Shelf {:stock, "
    assert either =~ ":gone}"
    assert retire =~ "Inventory.retire/1 sends Shelf {:stock, "
  end

  test "knows a topic by how its name starts", %{tmp_dir: dir} do
    topic = ~S(| `"stock:" <> _` | `Shop.PubSub` | shelf |)

    context = """
    defmodule Stock do
      def subscribe(id), do: Phoenix.PubSub.subscribe(Shop.PubSub, topic(id))
      def sold_out(id), do: tell(id, {:stock, id, :sold_out})
      def retire(id), do: tell(id, {:stock, id, :retired})
      def fixed, do: Phoenix.PubSub.broadcast(Shop.PubSub, "stock:all", :closed)
      def joined(id), do: Phoenix.PubSub.broadcast(Shop.PubSub, "stock:" <> id, :closed)
      def other(id), do: Phoenix.PubSub.broadcast(Shop.PubSub, "stocks#{"\#{id}"}", :closed)
      defp tell(id, message), do: Phoenix.PubSub.broadcast(Shop.PubSub, topic(id), message)
      defp topic(id), do: "stock:\#{id}"
    end
    """

    found = check(dir, topic, [shelf("Stock.subscribe(1)"), context])
    assert [fixed, joined, retire] = found |> problems() |> Enum.sort()

    assert fixed =~
             ~s(Stock.fixed/0 sends Shelf :closed on the topic "stock:" <> _ in Shop.PubSub)

    assert joined =~ "Stock.joined/1 sends Shelf :closed"
    assert retire =~ "Stock.retire/1 sends Shelf {:stock, "
  end

  test "compares a call through a Registry's name", %{tmp_dir: dir} do
    client = """
    defmodule Inventory do
      def count(id), do: GenServer.call(via(id), :count)
      def wrong(id), do: GenServer.call(via(id), :size)
      def case(id) do
        case GenServer.call(via(id), :count) do
          :other -> 1
        end
      end
      defp via(id), do: {:via, Registry, {Shop.Registry, {:stock, id}}}
    end
    """

    # A server that is started with the name needn't register itself.
    start = """
    def start_link(id), do: GenServer.start_link(__MODULE__, id, name: via(id))
    defp via(id), do: {:via, Registry, {Shop.Registry, {:stock, id}}}
    """

    # The name can also have a value to register.
    for name <- ["{:stock, id}", "{:stock, id}, :attached"] do
      sources =
        for source <- [shelf(":ok", start), client],
            do:
              String.replace(source, "{Shop.Registry, {:stock, id}}", "{Shop.Registry, #{name}}")

      assert [reply, wrong] = dir |> check(@registry, sources) |> problems() |> Enum.sort()
      assert reply =~ "GenServer.call/2 can return :counted, but this case doesn't handle it"
      assert wrong =~ "Inventory.wrong/1 calls Shelf :size on the topic {:stock, _} in Shop."
    end
  end

  test "a server has to join its topics, and no others", %{tmp_dir: dir} do
    assert [missing] = problems(check(dir, @pubsub, [shelf(":ok")]))
    assert missing == ~s(couldn't find where Shelf joins the topic "stock" in Shop.PubSub)

    two = @join_pubsub <> "\n" <> ~S|Phoenix.PubSub.subscribe(Shop.PubSub, "prices")|
    assert [other] = problems(check(dir, @pubsub, [shelf(two)]))
    assert other =~ ~s(Shelf joins the topic "prices" in Shop.PubSub, which stock.md doesn't have)

    # One that can't be read could be the right one.
    unread = "Phoenix.PubSub.subscribe(Shop.PubSub, Application.get_env(:shop, :topic))"
    assert problems(check(dir, @pubsub, [shelf(unread)])) == []
  end

  test "a server's own broadcast has to be one that it takes", %{tmp_dir: dir} do
    tell = fn fun ->
      """
      def handle_cast(:close, state) do
        #{fun}
        {:noreply, state}
      end
      """
    end

    own = tell.(~S|Phoenix.PubSub.broadcast(Shop.PubSub, "stock", :closed)|)
    assert [text] = problems(check(dir, @pubsub, [shelf(@join_pubsub, own)]))
    assert text =~ "Shelf.handle_cast/2 sends Shelf :closed on the topic"

    others = tell.(~S|Phoenix.PubSub.broadcast_from(Shop.PubSub, self(), "stock", :closed)|)
    assert problems(check(dir, @pubsub, [shelf(@join_pubsub, others)])) == []
  end

  test "a topic that no protocol has is only an error with calls: :all", %{tmp_dir: dir} do
    sender = """
    defmodule Inventory do
      def tell, do: Phoenix.PubSub.broadcast(Shop.PubSub, "stokc", {:stock, 1, :sold_out})
    end
    """

    sources = [shelf(@join_pubsub), sender]
    assert [{:note, text}] = check(dir, @pubsub, sources)
    assert text =~ "Inventory.tell/0 broadcasts {:stock"
    assert text =~ "on a topic that no protocol has"
    assert [^text] = problems(check(dir, @pubsub, sources, calls: :all))
  end

  describe "a Phoenix endpoint" do
    @endpoint """
    defmodule Endpoint do
      @behaviour Phoenix.Endpoint
      def subscribe(topic, opts \\\\ []), do: Phoenix.PubSub.subscribe(pubsub(), topic, opts)
      def broadcast(topic, event, payload), do: {pubsub(), topic, event, payload}
      def broadcast_from(from, topic, event, payload), do: {from, topic, event, payload}
      defp pubsub, do: Application.get_env(:shop, __MODULE__)[:pubsub_server]
    end
    """

    @stock """
    defmodule Stock do
      def subscribe(id), do: Endpoint.subscribe(topic(id))
      def sold_out(id), do: Endpoint.broadcast(topic(id), "sold_out", %{})
      def restocked(id), do: Endpoint.broadcast_from(self(), topic(id), "restocked", %{count: 3})
      defp topic(id), do: "stock:\#{id}"
    end
    """

    @page """
    defmodule Page do
      use GenServer
      use Writ.Protocol, file: "stock.md", process: :shelf
      def init(id) do
        Stock.subscribe(id)
        {:ok, %{}}
      end
      def handle_info(%{event: _}, state), do: {:noreply, state}
      def handle_call(:count, _from, state), do: {:reply, :counted, state}
    end
    """

    @topic ~S(| `"stock:" <> _` | `Shop.PubSub` | shelf |)

    setup do
      protocol =
        @protocol
        |> String.replace(
          "`{:stock, _, :in_stock}`",
          ~S(`%{event: "restocked", payload: %{count: integer}}`)
        )
        |> String.replace(
          "`{:stock, _, :sold_out}`",
          ~S(`%Phoenix.Socket.Broadcast{event: "sold_out"}`)
        )

      %{opts: [protocol: protocol, endpoint: "Endpoint"]}
    end

    test "broadcasts what the listeners take", %{tmp_dir: dir, opts: opts} do
      assert problems(check(dir, @topic, [@endpoint, @stock, @page], opts)) == []

      event = String.replace(@stock, ~s("sold_out"), ~s("soldout"))
      assert [text] = problems(check(dir, @topic, [@endpoint, event, @page], opts))
      assert text =~ "Stock.sold_out/1 sends Page %"
      assert text =~ ~s(event: "soldout")
      assert text =~ ~s(it has the info %{event: "restocked", payload: %{count: integer}} and)
      assert text =~ ~s(the info %Phoenix.Socket.Broadcast{event: "sold_out"})

      payload = String.replace(@stock, "%{count: 3}", "%{left: 3}")
      assert [text] = problems(check(dir, @topic, [@endpoint, payload, @page], opts))
      assert text =~ "Stock.restocked/1 sends Page"
    end

    test "is where a server can join its topic", %{tmp_dir: dir, opts: opts} do
      page = String.replace(@page, "Stock.subscribe(id)", "id")
      assert [text] = problems(check(dir, @topic, [@endpoint, @stock, page], opts))
      assert text =~ "couldn't find where Page joins the topic"
    end
  end

  test "the table is checked" do
    parse = fn topic ->
      {:error, findings} = Protocol.parse("s.md", String.replace(@protocol, "TOPIC", topic))
      Enum.map_join(findings, "\n", & &1.message)
    end

    assert parse.("| `\"a\" <> \"b\"` | `Shop.PubSub` | shelf |") =~ "expected a topic such as"
    assert parse.("| `\"stock\"` | `\"x\"` | shelf |") =~ "In must be the name of a PubSub"
    assert parse.("| `\"stock\"` | `Shop.PubSub` | shlef |") =~ "names unknown process shlef"
    assert parse.("| `\"stock\"` | `Shop.PubSub` | inventory |") =~ "but no message does"
    assert parse.(@pubsub <> "\n" <> @pubsub) =~ "already declared"
  end

  # What Voxus, a large project, has around its broadcasts.
  test "reads code that matches on strings and binaries", %{tmp_dir: dir} do
    row = ~S(| `"stock:" <> _` | `Shop.PubSub` | shelf |)

    source = fn body, status ->
      """
      defmodule Inventory do
        def run(x) do
          #{body}
          Phoenix.PubSub.broadcast(Shop.PubSub, "stock:1", {:stock, 1, #{status}})
          r
        end
      end
      """
    end

    for body <- [
          ~S("stock:" <> r = x),
          ~S(r = <<_, _::binary>> = x),
          ~S|IO.inspect("stock:" <> r = x)|,
          ~S|r = for <<byte <- x>>, do: byte|,
          ~S|r = "a" <> for(<<a, b <- x>>, a > b, into: "", do: <<a>>)|
        ] do
      shelf = shelf(~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock:1")|)
      assert check(dir, row, [shelf, source.(body, ":sold_out")]) == [], body
      assert [wrong] = dir |> check(row, [shelf, source.(body, ":retired")]) |> problems(), body
      assert wrong =~ ~r/Inventory.run\/1 sends Shelf {:stock, .*, :retired}/
    end
  end

  # As in Voxus: the function that broadcasts once a transaction is over, with a helper for the
  # topic, is in another module than the one that says what to send.
  test "follows a broadcast through another module's helpers", %{tmp_dir: dir} do
    row = ~S(| `"stock:" <> _` | `Shop.PubSub` | shelf |)

    stock = """
    defmodule Stock do
      def changed(id, message) do
        after_commit(fn -> Phoenix.PubSub.broadcast(Shop.PubSub, topic(id), message) end)
      end

      defp topic(id), do: "stock:\#{id}"

      defp after_commit(fun) do
        case Process.get(:queued) do
          nil -> fun.()
          queued -> Process.put(:queued, [fun | queued])
        end
      end
    end
    """

    source = """
    defmodule Inventory do
      def run(id), do: Stock.changed(id, {:stock, 1, :sold_out})
    end
    """

    shelf = shelf(~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock:1")|)
    assert check(dir, row, [shelf, stock, source]) == []

    wrong = String.replace(source, ":sold_out", ":retired")
    assert [text] = dir |> check(row, [shelf, stock, wrong]) |> problems()
    assert text =~ "Inventory.run/1 sends Shelf"
  end

  # As in Voxus, where an Ash resource says which event a change announces.
  describe "options that a resource gives a module" do
    @announce """
    defmodule Announce do
      @behaviour Ash.Resource.Change
      def init(opts), do: if(is_atom(opts[:status]), do: {:ok, opts}, else: {:error, "no"})

      def change(changeset, opts, _context) do
        Ash.Changeset.after_transaction(changeset, fn
          _changeset, {:ok, record} ->
            Phoenix.PubSub.broadcast(Shop.PubSub, "stock", {:stock, record.id, opts[:status]})
            {:ok, record}

          _changeset, error ->
            error
        end)
      end

      def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
    end
    """

    @resource """
    defmodule Item do
      def entities(_), do: [%{change: {Announce, [status: :in_stock]}}, OTHER]
    end
    """

    test "of a call can be the caller's own values", %{tmp_dir: dir} do
      row = ~S(| `"stock"` | `Shop.PubSub` | shelf |)
      shelf = shelf(~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock")|)

      source = """
      defmodule Inventory do
        def run(id, status), do: tell(id: id, status: status, at: System.os_time())
        def sold_out(id), do: tell(id: id, status: :sold_out)

        defp tell(opts) do
          opts = Keyword.validate!(opts, [:id, :status, at: nil])
          Phoenix.PubSub.broadcast(Shop.PubSub, "stock", {:stock, opts[:id], opts[:status]})
        end
      end
      """

      assert dir |> check(row, [shelf, source]) |> problems() == []
    end

    test "are what its callbacks are read with", %{tmp_dir: dir} do
      row = ~S(| `"stock"` | `Shop.PubSub` | shelf |)
      shelf = shelf(~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock")|)

      problems = fn announce, other ->
        resource = String.replace(@resource, "OTHER", other)
        dir |> check(row, [shelf, announce, resource]) |> problems()
      end

      assert problems.(@announce, "{Announce, [status: :sold_out]}") == []
      assert [wrong] = problems.(@announce, "{Announce, [status: :retired]}")

      assert wrong =~
               ~r/Announce.change\/3 with status: :retired from Item sends Shelf {:stock, .*, :retired}/

      # One that isn't there is nil.
      assert [wrong] = problems.(@announce, "{Announce, [state: :sold_out]}")
      assert wrong =~ ~r/{:stock, .*, nil}/

      # Any string is said once, not with each that Writ tells apart.
      text = String.replace(@announce, "record.id", ~s("" <> record.id))
      assert [wrong] = problems.(text, "{Announce, [status: :retired]}")
      assert wrong =~ "{:stock, binary(), :retired}"

      # A value that isn't plain can become another one, and so can what init/1 changes.
      assert problems.(@announce, "{Announce, [status: {:_arg, :status}]}") == []
      changed = String.replace(@announce, "do: {:ok, opts}", "do: {:ok, Enum.reverse(opts)}")
      refute changed == @announce
      assert problems.(changed, "{Announce, [status: :retired]}") == []

      # Nobody else calls change/3 with these.
      plain = String.replace(@announce, "  @behaviour Ash.Resource.Change\n", "")
      assert problems.(plain, "{Announce, [status: :retired]}") == []
    end

    # What Spark keeps of `change {Announce, status: status}` on a line of a resource.
    defp change(line, options) do
      """
      %{
        __spark_metadata__: %{
          __struct__: Spark.Dsl.Entity.Meta,
          anno: [file: "/shop/item.ex", location: #{line}],
          properties_anno: %{}
        },
        change: {Announce, #{inspect(options)}}
      }
      """
    end

    defp found(dir, announce, servers, changes) do
      row = ~s(| `"stock"` | `Shop.PubSub` | shelf |)

      item =
        "defmodule Item do\ndef entities(_), do: [#{Enum.map_join(changes, ", ", &String.trim/1)}]\nend"

      check(dir, row, servers ++ [announce, item], full: true)
    end

    test "are wrong where the resource has them", %{tmp_dir: dir} do
      shelf = shelf(~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock")|)
      window = String.replace(shelf, "Shelf", "Window")

      changes = [
        change(7, status: :sold_out),
        change(12, status: :retired),
        change(30, status: :retired)
      ]

      # One error for each wrong line, however many servers listen.
      assert [%{file: "/shop/item.ex", line: 12} = first, %{file: "/shop/item.ex", line: 30}] =
               found(dir, @announce, [shelf, window], changes)

      assert first.message =~
               ~r/^Item uses Announce with status: :retired, whose change\/3 \(.*code.ex:\d+\) sends {:stock, .*, :retired} on the topic "stock" in Shop.PubSub, but 2 servers that listen there have no such info: Shelf \(stock.md\), Window \(stock.md\); among them they have the info/

      assert [%{line: 12, message: one}, %{line: 30}] = found(dir, @announce, [shelf], changes)
      assert one =~ "sends Shelf {:stock, "
      assert one =~ "but stock.md has no such info to shelf; it has the info"

      # An option that has a place of its own.
      own =
        String.replace(
          change(12, status: :retired),
          "properties_anno: %{}",
          ~s(properties_anno: %{change: [file: "/shop/item.ex", location: {14, 9}]})
        )

      assert [%{line: 14}] = found(dir, @announce, [shelf], [own])
    end

    test "aren't to blame for a message that is wrong with each of them", %{tmp_dir: dir} do
      shelf = shelf(~S|Phoenix.PubSub.subscribe(Shop.PubSub, "stock")|)
      changes = [change(7, status: :sold_out), change(12, status: :in_stock)]
      wrong = String.replace(@announce, "record.id, opts[:status]", "record.id, :gone")
      refute wrong == @announce

      assert [%{file: file, message: text}] = found(dir, wrong, [shelf], changes)
      assert Path.basename(file) == "code.ex"
      assert text =~ "Announce.change/3 sends Shelf {:stock, "
    end
  end
end
