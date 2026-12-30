defmodule Writ.Protocol do
  @moduledoc """
  A Markdown description of processes and the messages between
  them, and the checks Writ runs on it.

  A protocol is a Markdown file. Its tables declare the processes, the tasks
  they start, and the messages they exchange. Its Transitions table says what
  each process does, one row per rule:

      | Process | In     | On               | Reply    | Send            | Next   |
      | ------- | ------ | ---------------- | -------- | --------------- | ------ |
      | cart    | open   | checkout         | accepted | charge          | paying |
      | cart    | paying | charge → charged |          | receipt → buyer | closed |

  A server can answer a call in a later transition, as `GenServer.reply/2`
  does. Write `later` in `Reply` where the call arrives, and `call → reply`
  in the `Reply` of the transition that answers it:

      | Process | In      | On             | Reply         | Send | Next    |
      | ------- | ------- | -------------- | ------------- | ---- | ------- |
      | upload  | storing | await          | later         |      | storing |
      | upload  | storing | store → stored | await → saved |      | done    |

  That answers every caller still waiting on the call, or nobody when none
  is. With `await → first or repeat`, each of them may get either reply.

  When the next state depends on data that the protocol doesn't have, list each one:

      | Process | In   | On     | Reply | Send | Next         |
      | ------- | ---- | ------ | ----- | ---- | ------------ |
      | upload  | done | expire |       |      | stop or done |

  Every one of them is explored. When the reply, the messages, or a call go with the next state,
  write a row for each outcome instead:

      | Process | In   | On    | Reply   | Send | Next |
      | ------- | ---- | ----- | ------- | ---- | ---- |
      | upload  | done | fetch | file    |      | done |
      | upload  | done | fetch | expired |      | stop |

  In the same way, `receipt or nothing → buyer` in `Send`
  is a message that isn't always sent.

  A caller that catches the exit from calling a stopped process has a
  transition on `call → exit`. Without one, the exit is reported.

  A Decisions table names a compiled Writ policy whose decision one process
  sends to another. The receiver needs a transition for every value the
  decision declares. It also needs one for `uncovered` and `not_applicable`
  when the policy can return them, written `decision → uncovered` in `On`.

  `check/2` explores the runs of the protocol, with one instance of each process, in every
  order the BEAM could deliver its messages, and reports:

    * a message that can arrive in a state where no rule handles it
    * a call reply that the caller has no transition for
    * a deadlock, where processes wait on each other's calls, also while the
      rest of the system keeps running
    * a call that can wait forever, because nothing that can still happen
      answers it
    * a run that stops before its Finished table is satisfied
    * a call to a process that has stopped, or that stops before it answers
    * an inbox that can grow without limit

  A message that a process never gets because it has stopped is a finding with the severity
  `:note` and the code `:lost_message`. It doesn't fail, since it's often meant.

  Call timeouts, monitors, and crashes aren't explored, and a run that never stops isn't
  compared with the Finished table.

  ## Holding a GenServer to its protocol

  A GenServer names the process it implements:

      defmodule MyApp.Cart do
        use GenServer
        @writs "checkout.md"
        use Writ.Protocol, process: :cart, state: :status
        ...
      end

  With the `:writ` compiler in `mix.exs`, compilation then fails until the
  module covers every transition of that process:

      def project do
        [
          compilers: Mix.compilers() ++ [:writ],
          ...
        ]
      end

  `@writs` names the protocol file, relative to the module's source file, and goes above
  `use Writ.Protocol`. `Writ.Sigil` puts the protocol in the module itself. The `:file` option does the same, and wins over it. The other options are those
  of `check_module/4`, except that `:strict` defaults to `true`: a clause that may
  not take its message, or a send that Writ can't find, also fails. With
  `strict: false` those become warnings.

  What a function body does can't always be read. `Writ.ProtocolCase` tests that,
  with a test for each transition.

  The compiler also runs `check/2` on the protocol, so one that can deadlock
  doesn't compile either.

  See the [protocol guide](protocols.md) for the full grammar.
  """

  alias Writ.Source
  alias Writ.Protocol.{Conformance, Explorer, Finding, Markdown, Pattern, Report}

  defstruct [
    :name,
    :source,
    processes: %{},
    order: [],
    tasks: %{},
    messages: %{},
    topics: [],
    decisions: %{},
    patterns: %{},
    states: %{},
    rules: [],
    finished: []
  ]

  @type t() :: %__MODULE__{}

  @doc """
  Declares that the module implements a server of a protocol, for the `:writ`
  compiler to check. See
  [Holding a GenServer to its protocol](#module-holding-a-genserver-to-its-protocol).
  """
  defmacro __using__(opts) do
    quote do
      Module.register_attribute(__MODULE__, :writ_protocol, persist: true)
      Writ.Protocol.implement!(unquote(opts), __ENV__)
    end
  end

  @doc false
  def implement!(opts, env) do
    if Module.get_attribute(env.module, :writ_protocol),
      do: raise(ArgumentError, "#{inspect(env.module)} already implements a protocol")

    markdown = Source.one!(opts, env, "Writ.Protocol")

    {process, opts} =
      opts
      |> Keyword.validate!([:file, :process, :state, :init, strict: true])
      |> Keyword.delete(:file)
      |> Keyword.pop!(:process)

    source = Path.relative_to_cwd(env.file)

    unless compiler?() do
      IO.warn(
        "#{inspect(env.module)} isn't checked against #{Source.name(markdown)}, because mix.exs doesn't " <>
          "have the :writ compiler; add compilers: Mix.compilers() ++ [:writ]",
        env
      )
    end

    Module.put_attribute(env.module, :writ_protocol, {markdown, process, opts, source, env.line})
  end

  # Outside a Mix project there is nothing to configure.
  defp compiler? do
    not Code.ensure_loaded?(Mix.Project) or Mix.Project.get() == nil or
      :writ in Keyword.get(Mix.Project.config(), :compilers, [])
  end

  @doc """
  Parses a protocol from Markdown. `source` names the file in diagnostics.

  Returns every grammar and cross-reference error at once.
  """
  @spec parse(String.t(), String.t()) :: {:ok, t()} | {:error, [Finding.t()]}
  def parse(source, markdown) when is_binary(source) and is_binary(markdown),
    do: Markdown.parse(source, markdown)

  @doc false
  # What a reply or a task's result looks like in the code.
  def pattern(%__MODULE__{patterns: patterns}, name),
    do: Map.get_lazy(patterns, name, fn -> Pattern.named(name) end)

  @doc """
  Explores a protocol, in every order of its messages, and reports what can go wrong.

  ## Options

    * `:inbox_limit` - the most messages one sender may have waiting in one
      receiver's inbox before Writ reports that it can grow without limit.
      Defaults to `3`.
    * `:max_states` - the most distinct system states to explore. Writ
      reports an error, never a pass, when it runs out. Defaults to `200_000`.
  """
  @spec check(t(), keyword()) :: {:ok, Report.t()} | {:error, Report.t()}
  def check(%__MODULE__{} = protocol, opts \\ []) do
    opts = Keyword.validate!(opts, inbox_limit: 3, max_states: 200_000)
    report = Explorer.run(protocol, opts)
    if Report.errors(report) == [], do: {:ok, report}, else: {:error, report}
  end

  @doc """
  Compares a server in the protocol with the GenServer that implements it.

  Reads the module's compiled code, without running it. It reports an error
  where the code disagrees with the protocol:

    * a message, task result, or crash that no clause handles
    * a message the code handles or sends itself that the protocol lacks
    * a reply, a later reply, or a next state the protocol doesn't allow there
    * a later reply that is never sent with `GenServer.reply/2`
    * a reply to a call, or a caught exit, that no branch handles
    * `:DOWN` and `:EXIT` messages the code causes and doesn't handle

  After a call to another process, it compares each branch of the code with the
  protocol's transition on that reply, so `call → reply` needs a branch that
  does what the transition says. It follows a `case`, `with`, `if`, match, or
  helper function on the reply, also when a client function makes the call.

  Whether a clause takes each message in each state is decided from the function
  heads. A clause with a condition that the protocol doesn't know, such as
  `map_size(state.jobs) > 0`, doesn't count, and gives a warning unless another
  clause takes the rest.

  What the bodies do is compared as far as it can be read. The rest, such as a next
  state that a helper computes, is a finding with the severity `:note`, which never
  fails. `Writ.ProtocolCase` tests it. It never explores the protocol; use
  `check/2` for that.

      Writ.Protocol.check_module(protocol, :sending, MyApp.Sending,
        state: :status,
        init: :start
      )

  ## Options

    * `:state` - the struct or map field that holds the protocol state, or
      `:self` when the whole GenServer state is that atom. Leave it out when the
      protocol has a [States table](protocols.md#states) for the process, or when the
      process has one state. Otherwise states aren't compared without it.
    * `:init` - the message that stands for starting the process, handled by
      `init/1` instead of a callback. The states it arrives in come before the
      process exists, so they aren't compared.
    * `:strict` - report warnings as errors, except for a branch that disagrees
      with the protocol next to one that agrees, since it may never run in that state.
      Then `{:ok, report}` means that the
      server takes every message in every state, and that nothing it visibly does
      disagrees with the protocol. Defaults to `false`.

  The module has to cover the whole protocol. A transition without a clause of
  its own, or a reply or next state that the code never gives, is an error even
  when everything the code does do is allowed.

  A message is matched by its atom or the first element of its tuple, or by its
  [Pattern](protocols.md#messages). The
  module needs its debug info, which Mix keeps by default. `mix test` drops it for
  modules defined in test files, so check modules from `lib`.
  """
  @spec check_module(t(), atom(), module(), keyword()) :: {:ok, Report.t()} | {:error, Report.t()}
  def check_module(%__MODULE__{} = protocol, process, module, opts \\ []) do
    report = Conformance.run(protocol, process, module, opts)
    if Report.errors(report) == [], do: {:ok, report}, else: {:error, report}
  end

  @doc """
  Reads, parses, and checks a protocol file. Grammar errors come back in a
  report with no explored states.
  """
  @spec check_file(Path.t(), keyword()) :: {:ok, Report.t()} | {:error, Report.t()}
  def check_file(path, opts \\ []) do
    case parse(Path.relative_to_cwd(path), File.read!(path)) do
      {:ok, protocol} -> check(protocol, opts)
      {:error, findings} -> {:error, %Report{protocol: nil, findings: findings, states: 0}}
    end
  end
end
