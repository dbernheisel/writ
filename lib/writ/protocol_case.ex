defmodule Writ.ProtocolCase do
  @moduledoc """
  Tests a GenServer against its protocol, one test for each transition.

  The `:writ` compiler checks that a server takes every message in every state. What it does
  with them can depend on any code, so that is tested by running it. The tests come from
  the protocol alone: Writ reads there what the server must reply, send, start, and
  become, and never learns it from the code.

      defmodule MyApp.CartTest do
        use Writ.ProtocolCase, server: MyApp.Cart, async: true

        def start(%{payment: payment, shopper: shopper}),
          do: MyApp.Cart.start_link({payment, shopper})

        def message(:declined), do: {:declined, :card_expired}
      end

  For the [checkout](https://github.com/dbernheisel/writ/blob/main/examples/protocols/checkout.md) protocol that gives three tests:

      test open: checkout → replies accepted, moves to paying
      test paying: charged → moves to closed
      test paying: declined → moves to open

  Each one starts the server, brings it to the state along the shortest way through the
  protocol, sends the message, and checks:

    * the reply, or that there is none yet
    * the answers to callers that were waiting
    * each message to another process or to itself, that nothing the protocol lacks is
      sent, and that nothing is sent twice
    * the calls it makes, once for each reply they can get, `exit` included
    * the tasks it starts
    * the state it's in afterwards, or that it stopped

  A row that is added to the protocol is a new test.

  ## What to define

    * `start(processes)` starts the server and returns `{:ok, pid}`. It gets a stand-in's
      pid for each other process of the protocol, by name. If the server finds one by a
      registered name, register the stand-in: `Process.register(payment, MyApp.Payment)`.

      It also gets a function for each of the server's tasks. The task must call it and
      return its result, so that the test decides how the task ends:

          def start(%{store: store}), do: MyApp.Sending.start_link(fn -> store.() end)

    * `message(name)` gives a value for a message, reply, or task result. Without it, a
      name stands for its atom, and a Pattern without `_` for itself. Define it for the
      others.

  Both can take a second argument, the step, to give different data for different
  outcomes. It is a map with:

    * `:state` - the state the server is in
    * `:on` - the message, `{:finish, task, result}`, or `{:crash, task}`
    * `:reply` - the reply that the protocol calls for, or `nil`
    * `:next` - the state it moves to, or `:stopped`
    * `:data` - what the server holds before the message, or `nil` in `start`
    * `:calls` - how its calls are answered, as `[{call, reply}]`
    * `:processes` - what `start` got

  A protocol that says `underway or nothing` gets a test for each, so the data has to
  bring about both:

      def message(:find, %{reply: :nothing, processes: processes}), do: {:find, "unknown"}
      def message(:find, _step), do: {:find, "known"}

  A next state can depend on data too, such as a timer's token. The server's own data
  is there to choose with, but the test's expectations never come from it:

      def message(:expire, %{next: :stopped, data: data}), do: {:expire, data.token}
      def message(:expire, _step), do: {:expire, make_ref()}

  When one row has a choice of replies and of next states, it doesn't say which go
  together. Each then gets a test that accepts any of the other, and the step has the list
  of those. With a row for each outcome, each gets one test.

  ## Random walks

  The tests above take the shortest way to a state and try one transition there. What goes
  wrong only the second time, or for some data, needs more. With `walks: 100` there is one
  more test, which takes the server along 100 random ways through its protocol:

      use Writ.ProtocolCase, server: MyApp.Cart, walks: 100

  Each move is something that can come in the state that the server is really in: a message, or
  the end of one of its tasks. Calls that the server makes are answered in any way that the protocol has. After each
  move, one outcome of the protocol has to have everything that the server did. What it sends itself is
  part of the walk, and a timer goes off at once when its turn comes. A failure is made
  as short as possible:

      cart doesn't follow its protocol

        1. open: checkout → replied :accepted, moved to paying
        2. paying: declined, {:declined, "late"} → moved to open
        3. open: checkout → replied :accepted, moved to paying

      paying: charged: the server didn't send receipt to shopper.

  Run `mix test` with the same `--seed` to repeat it.

  This needs `{:stream_data, "~> 1.2", only: :test}`. Data comes from the types in a Pattern, such as
  `{:book, string, integer}`, or from:

    * `generate(name)` or `generate(name, step)` - a `StreamData` generator, used like
      `message` and before it: `def generate(:declined), do: {:declined, StreamData.string(:ascii)}`
    * `message(name)` or `message(name, step)`, the same value each time for the same step

  A Pattern with `_` needs one of them. In `start`, the step of a walk has only the
  `:state` and `:processes`; the rest is `nil` or empty.

  When the walks pass, the test prints each transition that none of them took:

      cart: 1 of 12 transitions weren't reached in 100 random walks
        paying: charge → crash → moves to open (checkout.md:52)

  Take more or longer walks then, or give data that leads there. One that data can't lead to may not
  belong in the protocol. When the server does something that fits several outcomes, all of them count as
  reached. The list doesn't make the test fail.

  A message that the server sends itself, such as a timer, isn't made up unless one of these gives a
  value for it, so a value for a timer means that it can also come when it's out of date.

  ## Options

    * `:server` - the GenServer. Required.
    * `:file`, `:process`, `:state`, `:init` - as for `use Writ.Protocol`, which the
      server already has if it names its protocol. Otherwise name the file with `@writs`
      above `use Writ.ProtocolCase`, or with `:file`. It's relative to the test.
    * `:timeout` - how long to wait for each step, in milliseconds. Defaults to `1_000`.
    * `:walks` - how many random walks to take. Defaults to none. 100 take about two seconds
      for a small server.
    * `:walk_length` - how many moves a walk has at most. Defaults to `20`.

  Other options, such as `:async`, go to `ExUnit.Case`.

  ## What it doesn't cover

  Each transition runs with the data you give it, so this shows that a transition can go
  right, not that it always does. It sees what the server process itself sends, not what
  its tasks do. A message that the server sets a timer for is sent at once instead. A
  transition where the protocol repeats a call without end has no test.

  Walks are a sample. They send one message at a time and wait until the server is done with it, so they don't
  find what depends on two messages arriving together.
  """

  alias Writ.{Protocol, Source}
  alias Writ.Protocol.{Conformance, Finding, Runner}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      {writ, case_opts} =
        Keyword.split(opts, [
          :server,
          :file,
          :process,
          :state,
          :init,
          :timeout,
          :walks,
          :walk_length
        ])

      use ExUnit.Case, case_opts

      @moduletag capture_log: true

      {writ_path, writ_plan, writ_tests} = Writ.ProtocolCase.plan!(writ, __ENV__)
      @external_resource writ_path
      @writ_plan writ_plan
      def __writ_plan__, do: @writ_plan

      for {name, index} <- writ_tests do
        test name do
          with {:error, message} <- Writ.ProtocolCase.run(__MODULE__, unquote(index)),
               do: flunk(message)
        end
      end

      if writ_plan.walks > 0 do
        property_name = "#{writ_plan.process}: random walks follow the protocol"

        @tag timeout: :infinity
        test property_name do
          case Writ.ProtocolCase.walk(__MODULE__) do
            {:error, message} -> flunk(message)
            {:ok, missed} -> IO.write(Writ.ProtocolCase.missed(missed, @writ_plan))
          end
        end
      end
    end
  end

  @doc false
  def plan!(opts, env) do
    {path, protocol, process, options, table} = read!(opts, env)
    plan = Runner.plan(protocol, process, table, options[:init])

    plan =
      Map.merge(plan, %{
        server: opts[:server],
        timeout: opts[:timeout] || 1_000,
        init: options[:init],
        walks: walks!(opts),
        walk_length: positive!(opts, :walk_length, 20)
      })

    states = protocol.processes[process].states

    # The tests are named after the state that the server moves to, so they have to see it.
    if table == nil and length(states) > 1 do
      raise ArgumentError,
            "the tests need to know the state of #{inspect(opts[:server])}, which can be " <>
              "#{Enum.join(states, ", ")}; give state: or add a States table"
    end

    tests =
      for {step, index} <- Enum.with_index(plan.steps),
          do: {String.to_atom(Runner.title(step)), index}

    {path, plan, tests}
  end

  defp walks!(opts) do
    walks = if opts[:walks] in [nil, false], do: 0, else: positive!(opts, :walks, 0)

    if walks > 0 and not Code.ensure_loaded?(Writ.Protocol.Walk) do
      raise ArgumentError,
            "walks: needs StreamData, so add {:stream_data, \"~> 1.2\", only: :test} to your " <>
              "dependencies and run mix deps.compile writ --force"
    end

    walks
  end

  defp positive!(opts, name, default) do
    case Keyword.get(opts, name, default) do
      number when is_integer(number) and number > 0 ->
        number

      other ->
        raise ArgumentError, "expected #{name}: to be a positive number, got: #{inspect(other)}"
    end
  end

  @doc false
  # The protocol that a server names, or that the options do, and how the server's data stands
  # for its states.
  def read!(opts, env) do
    opts = Source.named(opts, :file, env.module)
    server = opts[:server] || raise ArgumentError, "a protocol's tests need a server:"
    Code.ensure_compiled!(server)

    {source, process, named} =
      case server.__info__(:attributes)[:writ_protocol] do
        [{source, process, named, _file, _line}] -> {source, process, named}
        _ -> {nil, nil, []}
      end

    source = if opts[:file], do: Source.one!(opts, env, "Writ.ProtocolCase"), else: source

    process = opts[:process] || process

    unless source && process,
      do:
        raise(
          ArgumentError,
          "#{inspect(server)} has no use Writ.Protocol, so name the file with @writs and give process:"
        )

    path = Source.name(source)

    protocol =
      case Protocol.parse(path, Source.read!(source)) do
        {:ok, protocol} ->
          protocol

        {:error, findings} ->
          raise ArgumentError, Enum.map_join(findings, "\n", &Finding.format/1)
      end

    options =
      named |> Keyword.merge(Keyword.take(opts, [:state, :init])) |> Keyword.take([:state, :init])

    options = Conformance.options!(protocol, process, options)
    {path, protocol, process, options, Conformance.table(protocol, process, options)}
  end

  @doc false
  def run(module, index), do: Runner.run(module, module.__writ_plan__(), index)

  @doc false
  # Not known when Writ is compiled without StreamData.
  def walk(module),
    do:
      apply(Writ.Protocol.Walk, :run, [
        module,
        module.__writ_plan__(),
        ExUnit.configuration()[:seed]
      ])

  @doc false
  # What to print about the transitions that no walk took.
  def missed([], _plan), do: ""

  def missed(steps, plan) do
    [
      "\n#{plan.process}: #{length(steps)} of #{length(plan.steps)} transitions weren't reached " <>
        "in #{plan.walks} random walks\n",
      for(step <- steps, do: "  #{Runner.title(step)} (#{plan.protocol.source}:#{step.line})\n")
    ]
  end
end
