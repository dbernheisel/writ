defmodule Writ.CacheTest do
  # Compiler options are global.
  use ExUnit.Case, async: false

  # Checks a small project again after each edit, from the results of the time
  # before, as the :writ compiler does.
  alias Writ.{Beams, Cache, Callers}
  alias Writ.Protocol.Servers

  @moduletag :tmp_dir

  # As Mix compiles a project. `mix test` turns the types off for the tests.
  setup_all do
    for {option, value} <- [debug_info: true, infer_signatures: [:elixir]] do
      before = Code.get_compiler_option(option)
      Code.put_compiler_option(option, value)
      on_exit(fn -> Code.put_compiler_option(option, before) end)
    end

    :ok
  end

  @protocol """
  # Till

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | clerk | client | idle, waiting | idle |
  | till | server | open | open |

  ## Messages

  | Message | Kind | From | To | Pattern | Replies |
  | --- | --- | --- | --- | --- | --- |
  | add | call | clerk | till | `{:add, integer}` | added |

  ## Patterns

  | Name | Pattern |
  | --- | --- |
  | added | `:ok` |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | clerk | idle | | | add → till | waiting |
  | clerk | waiting | add → added | | | idle |
  | till | open | add | added | | open |
  """

  @project %{
    "Till" => """
    defmodule CacheTest.Till do
      use GenServer
      use Writ.Protocol, file: "till.md", process: :till

      def add(message), do: GenServer.call(__MODULE__, message)
      def init(_), do: {:ok, %{}}
      def handle_call({:add, _}, _from, state), do: {:reply, CacheTest.Reply.added(), state}
    end
    """,
    "Reply" => """
    defmodule CacheTest.Reply do
      def added, do: :ok
    end
    """,
    "Price" => """
    defmodule CacheTest.Price do
      def of(_item), do: 5
    end
    """,
    "Shop" => """
    defmodule CacheTest.Shop do
      def buy(item), do: CacheTest.Till.add({:add, CacheTest.Price.of(item)})
    end
    """,
    "Clock" => """
    defmodule CacheTest.Clock do
      def now, do: 1
    end
    """
  }

  defp compile(dir, project, protocol) do
    File.write!(Path.join(dir, "till.md"), protocol)
    dir |> Path.join("*.beam") |> Path.wildcard() |> Enum.each(&File.rm!/1)

    {modules, _} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Enum.flat_map(project, fn {name, source} ->
          source = String.replace(source, ~s("till.md"), inspect(Path.join(dir, "till.md")))
          Code.compile_string(source, Path.join(dir, name <> ".ex"))
        end)
      end)

    for {module, binary} <- modules do
      File.write!(Path.join(dir, "#{module}.beam"), binary)
      :code.purge(module)
      :code.delete(module)
    end
  end

  @nothing %{calls: %{}, callers: Cache.nothing(), servers: {%{}, Cache.nothing()}}

  # The type checker finds modules on the code path.
  defp check(dir, before) do
    Code.prepend_path(dir)

    Task.await(
      Task.async(fn ->
        modules = Beams.read(dir)
        reader = Cache.reader()
        calls = Callers.calls(modules, before.calls)
        {servers, compared} = Servers.check(modules, before.servers, calls, reader, [])
        {callers, read} = Callers.check(modules, before.callers, calls, reader, [])

        found = for one <- servers ++ callers, do: {one.severity, one.message, one.line}
        {found, %{calls: calls, callers: read, servers: compared}}
      end),
      :infinity
    )
  after
    Code.delete_path(dir)
  end

  # Checks after an edit. Gives the problems, which functions and which servers were read
  # again, and the results to go on from.
  defp again(dir, before, project, protocol \\ @protocol) do
    compile(dir, project, protocol)
    {found, now} = check(dir, before)
    # Nothing old may be left in it.
    assert {^found, _} = check(dir, @nothing)

    {marked, _} = check(dir, mark(before))
    kept = for {:mark, name, _} <- marked, do: name
    {callers, _} = now.callers
    {_, {servers, _}} = now.servers

    result = %{
      problems: for({severity, message, _} when severity != :note <- found, do: message),
      lines: for({severity, _, line} when severity != :note <- found, do: line),
      callers: Enum.sort(for name <- names(callers), ("caller " <> name) not in kept, do: name),
      servers: for(name <- names(servers), ("server " <> name) not in kept, do: name)
    }

    {result, now}
  end

  defp names(entries), do: for({name, _} <- entries, do: name(name))

  defp name({module, name, _arity}), do: "#{name(module)}.#{name}"
  defp name(module), do: List.last(Module.split(module))

  # Has each result that is used again say so.
  defp mark(%{callers: callers, servers: {explored, compared}} = before) do
    mark = fn {entries, answers}, what, found ->
      entries =
        Map.new(entries, fn {item, {key, asked, _}} ->
          finding = %{severity: :mark, message: "#{what} #{name(item)}", file: "", line: 0}
          {item, {key, asked, found.(finding)}}
        end)

      {entries, answers}
    end

    callers = mark.(callers, "caller", &%{sends: [], joins: [], findings: [&1]})
    %{before | callers: callers, servers: {explored, mark.(compared, "server", &[&1])}}
  end

  defp put(project, name, from, to) do
    edited = String.replace(project[name], from, to)
    refute edited == project[name]
    %{project | name => edited}
  end

  test "only reads again what an edit can change", %{tmp_dir: dir} do
    all = ~w(Shop.buy Till.add)
    {first, now} = again(dir, @nothing, @project)
    assert %{problems: [], callers: ^all, servers: ["Till"]} = first

    # Compiled again, but the same.
    assert {%{problems: [], callers: [], servers: []}, _} = again(dir, now, @project)

    # Nothing leads from there to the server.
    project = put(@project, "Clock", "do: 1", "do: 2")
    assert {%{problems: [], callers: [], servers: []}, _} = again(dir, now, project)

    # Another body with the same type doesn't matter to the caller, and another type does.
    project = put(@project, "Price", "do: 5", "do: 5 + 1 - 1")
    assert {%{problems: [], callers: [], servers: []}, _} = again(dir, now, project)

    project = put(@project, "Price", "do: 5", ~s(do: "five"))
    {second, later} = again(dir, now, project)
    assert %{problems: [problem], callers: ["Shop.buy"], servers: []} = second
    assert problem =~ "Shop.buy/1 calls CacheTest.Till"

    # A problem is still reported when nothing changed, and is gone when it's fixed.
    assert {%{problems: [^problem], callers: []}, _} = again(dir, later, project)
    assert {%{problems: [], callers: ["Shop.buy"]}, _} = again(dir, later, @project)
  end

  test "reads nothing again for what is next to a function", %{tmp_dir: dir} do
    # A problem of each kind of line: in the function, and in one that it calls.
    project =
      @project
      |> put("Price", "do: 5", ~s(do: "five"))
      |> put("Shop", "def buy", """
      def both(x) do
          CacheTest.Till.add({:gone, x})
          pass({:gone, x})
        end

        defp pass(message), do: CacheTest.Till.add(message)

        def buy\
      """)

    {first, now} = again(dir, @nothing, project)
    assert %{problems: [_, _, _], lines: lines, callers: [_, _, _, _]} = first

    # A function above the others, and lines in the module that the messages go through.
    moved =
      project
      |> put("Shop", "def both", "def more(x), do: x\n\n\n  def both")
      |> put("Till", "def add", "# Another line.\n  def add")

    {second, later} = again(dir, now, moved)
    assert %{callers: [], servers: []} = second
    assert second.problems == first.problems
    assert second.lines == Enum.map(lines, &(&1 + 3))

    # One function of a module is read without the others.
    edited =
      put(moved, "Shop", "defp pass(message), do: ", "defp pass(message), do: {:ok, 1} && ")

    assert {%{callers: ["Shop.both", "Shop.pass"], servers: []}, _} = again(dir, later, edited)
  end

  test "reads a server again when code that it runs changes", %{tmp_dir: dir} do
    {_, now} = again(dir, @nothing, @project)
    project = put(@project, "Reply", "do: :ok", "do: :error")
    {second, later} = again(dir, now, project)
    assert %{problems: [problem], callers: [], servers: ["Till"]} = second
    assert problem =~ "CacheTest.Till"

    protocol = String.replace(@protocol, "| added | `:ok` |", "| added | `:error` |")
    assert {%{problems: [], servers: ["Till"]}, _} = again(dir, later, project, protocol)
  end

  test "follows calls that weren't there before", %{tmp_dir: dir} do
    # Its module doesn't exist yet.
    caller = """
    defmodule CacheTest.Desk do
      def run, do: CacheTest.Relay.pass({:add, "one"})
    end
    """

    project = Map.put(@project, "Desk", caller)
    {first, now} = again(dir, @nothing, project)
    assert first.problems == []

    relay = """
    defmodule CacheTest.Relay do
      def pass(message), do: CacheTest.Till.add(message)
    end
    """

    {second, later} = again(dir, now, Map.put(project, "Relay", relay))
    assert %{problems: [problem], callers: ["Desk.run", "Relay.pass"], servers: []} = second
    assert problem =~ "Desk.run/0 calls CacheTest.Till"

    # And no longer once it's gone.
    assert {%{problems: [], callers: [], servers: []}, _} = again(dir, later, project)
  end

  # What each module can be, so that any of them can be next to any other. A kept result that
  # should have been read again shows as a difference from checking everything, in again/4.
  @variants %{
    "Till" => [
      {"handle_call({:add, _}", "handle_call({:add, n}"},
      {"handle_call({:add, _}, _from, state)",
       "handle_call({:add, n}, _from, state) when is_integer(n)"},
      {"handle_call({:add, _}", "handle_call({:add, :all}"},
      {"def init(_), do: {:ok, %{}}",
       "def init(_), do: {:ok, %{}}\n  def handle_info(:tick, state), do: {:noreply, state}"},
      {"def init(_), do: {:ok, %{}}",
       "def init(_), do: {:ok, %{}}\n  def handle_info({:tick, _}, state), do: {:noreply, state}"},
      {"GenServer.call(__MODULE__, message)", "CacheTest.Relay.pass(__MODULE__, message)"}
    ],
    "Reply" => [{"do: :ok", "do: :error"}, {"do: :ok", "do: CacheTest.Clock.now()"}],
    "Price" => [
      {"do: 5", "do: \"5\""},
      {"of(_item), do: 5", "of(item), do: item"},
      {"do: 5", "do: CacheTest.Clock.now()"}
    ],
    "Shop" => [
      {"def buy", "\n\n  def other, do: 1\n  def buy"},
      {"CacheTest.Till.add({:add, CacheTest.Price.of(item)})",
       "(case CacheTest.Till.add({:add, CacheTest.Price.of(item)}) do\n :error -> 1\n end)"},
      {"def buy(item), do: ", "def tick, do: send(CacheTest.Till, :tick)\n  def buy(item), do: "},
      {"{:add, CacheTest.Price.of(item)}", "{:sub, item}"}
    ],
    "Clock" => [{"do: 1", "do: :ok"}, {"do: 1", "do: \"1\""}],
    "Relay" => [
      {"GenServer.call(to, message)", "GenServer.call(to, {:add, message})"},
      {"GenServer.call(to, message)", "GenServer.cast(to, message)"}
    ]
  }

  @relay """
  defmodule CacheTest.Relay do
    def pass(to, message), do: GenServer.call(to, message)
  end
  """

  test "never keeps what an edit changed, whatever the edits", %{tmp_dir: dir} do
    ticking =
      @protocol
      |> put_text(
        "| added |\n\n## Patterns",
        "| added |\n| tick | info | clerk | till | | |\n\n## Patterns"
      )
      |> put_text("| added | | open |\n", "| added | | open |\n| till | open | tick | | | |\n")

    protocols = [@protocol, ticking, put_text(@protocol, "{:add, integer}", "{:add, _}")]
    whole = Map.put(@project, "Relay", @relay)
    modules = Map.keys(@variants)

    {_, _, _, seen} =
      Enum.reduce(1..60, {whole, @protocol, @nothing, MapSet.new()}, fn _,
                                                                        {project, protocol, now,
                                                                         seen} ->
        name = Enum.random(modules)

        project =
          case Enum.random([nil | @variants[name]]) do
            nil -> Map.put(project, name, whole[name])
            {from, to} -> Map.put(project, name, put_text(whole[name], from, to))
          end

        protocol = if :rand.uniform(4) == 1, do: Enum.random(protocols), else: protocol
        {found, now} = again(dir, now, project, protocol)
        {project, protocol, now, MapSet.put(seen, found.problems)}
      end)

    # The edits do lead to different problems.
    assert MapSet.size(seen) > 5
  end

  defp put_text(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end
end
