if Code.ensure_loaded?(Lynx.Case) do
  defmodule Writ.LynxCase do
    @moduledoc """
    Proves with [Lynx](https://hexdocs.pm/lynx) that a GenServer follows its protocol.

    `Writ.ProtocolCase` runs each transition once. This explores every run of up to `:turns`
    turns instead: every choice that the other processes can make, in every order that their messages can arrive.
    Lynx translates the server's compiled code to Lean, whose kernel checks the result.

        defmodule MyApp.OrderLawTest do
          use Writ.LynxCase, server: MyApp.Order

          def start(%{gateway: gateway}), do: {%Sale{region: "NORTH"}, gateway}
        end

    It fails with the steps that lead to the problem:

        order doesn't follow lib/order.md

          1. shopper calls order with pay
          2. order casts {charge, standard} to gateway
          3. gateway sends rejected to order
          4. order moves from open to charging
          5. order answers shopper with declined
          6. order moves from charging to open

        On rejected while charging, order moved to open. The protocol says:
          * moves to closed

    Add Lynx to your own dependencies, for tests only, and install Lean as its documentation
    describes. Without Lynx this module doesn't exist.

        {:lynx, "~> 0.4.0", only: :test}

    ## What to define

      * `start(processes)` returns the argument for the server's `init/1`. It gets the pid of each
        other process in the protocol, by name, and a function for each of the server's tasks,
        which the task must call and return the result of.
      * `message(name)` or `message(name, processes)` gives a value for a message, reply, or task result, as in
        `Writ.ProtocolCase`. A name without one stands for its atom, and a Pattern without `_`
        for itself.

    Lynx translates both, so keep them simple.

    ## Options

      * `:server` - the GenServer. Required.
      * `:file`, `:process`, `:state`, `:init` - as for `Writ.ProtocolCase`.
      * `:turns` - how many turns each client process takes at most. Defaults to `3`. A turn is
        one transition with the replies that follow it. Runs multiply with each turn.
      * `:depth` - how many callbacks a process may run, and how deep calls may go. Defaults to `100`.
      * `:cutoff` - modules and functions, such as `[Logger, &MyApp.Mailer.send/1]`, to leave
        out, because Lynx can't translate them or they bring in too much. A run that reaches one fails,
        so this can't hide a mistake.
      * `:cutoff_impls` - protocols to leave out, except for some types, such as
        `[{Enumerable, except: [List, Map]}]`.
      * `:trust` - `:native` to run the check in compiled code, for more than Lean's kernel can do in
        reasonable time. That trusts Lean's compiler too. Defaults to `:kernel`.

    Other options go to `ExUnit.Case`.

    ## Code that Lynx can't translate

    Lynx has to translate everything that the server could reach, also in Elixir and Erlang.
    Error messages, logs and files are always left out, and so is each function that Lynx says it can't
    translate. A run that reaches one fails and names it. Set `LYNX_DEBUG=lean` to print what is left
    out. ETS, `Registry`, and code that calls out to much of the standard library often don't fit;
    use `Writ.ProtocolCase` for such a server.

    ## What a proof covers

    The values that `start` and `message` give, one process of each kind, and the turns that the clients
    take. A transition that takes more turns to reach isn't checked, and isn't listed. The proof relies
    on Lynx's translation, and on the loop that Writ puts in place of the GenServer's. It checks each reply, each state, and what the server sends to other processes. Of what
    it sends itself it checks only what arrives. A GenServer timeout isn't supported, nor a name
    that a process is registered under. A process that the server calls never stops, so `call → exit` isn't explored.
    """

    alias Writ.Law.{Check, Trace}
    alias Writ.Protocol
    alias Writ.Protocol.{Conformance, Pattern, Steps}

    defmacro __using__(opts) do
      quote bind_quoted: [opts: opts] do
        {law, opts} = Keyword.split(opts, [:turns, :depth, :cutoff, :cutoff_impls, :trust])
        {writ, case_opts} = Keyword.split(opts, [:server, :file, :process, :state, :init])

        # Before ExUnit's own, which collects the tests.
        @before_compile Writ.LynxCase
        use ExUnit.Case, case_opts
        # Laws read the code of this module, which isn't in a file.
        use Lynx.Recorder

        {path, plan} = Writ.LynxCase.plan!(writ, law, __ENV__)
        @external_resource path
        @writ_law plan
      end
    end

    defmacro __before_compile__(env) do
      plan = Module.get_attribute(env.module, :writ_law)

      quote do
        unquote_splicing(values(env.module, plan))
        unquote(server(env.module, plan))
        unquote_splicing(for other <- plan.others, do: stand_in(env.module, other))

        # Lean needs longer for a large server than ExUnit gives a test.
        @tag timeout: 600_000
        test unquote("#{plan.process} follows #{plan.path}") do
          Writ.LynxCase.run(__MODULE__, unquote(Macro.escape(plan)))
        end
      end
    end

    ## Planning

    @doc false
    def plan!(opts, law, env) do
      # `Lynx.Recorder` keeps the code of modules compiled from here on.
      {:ok, _} = Application.ensure_all_started(:lynx)
      {path, protocol, process, options, table} = Writ.ProtocolCase.read!(opts, env)
      server = opts[:server]
      init = options[:init]
      others = protocol.order -- [process]
      kinds = kinds(protocol)

      if table == nil,
        do:
          raise(
            ArgumentError,
            "a law needs to know the state of #{inspect(server)}; give state: or add a States table"
          )

      clients = for name <- others, client?(protocol, name), do: name
      if clients == [], do: raise(ArgumentError, "a law needs a process that starts something")

      turns = law[:turns] || 3

      %{
        server: server,
        process: process,
        path: path,
        file: env.file,
        line: env.line,
        init: init,
        clients: clients,
        # In the order that Lynx starts them, which is how it numbers them.
        names: [process | others -- clients] ++ clients,
        spec: %{
          steps: steps(protocol, process, init, others),
          states: states(table),
          initial: initial(protocol, process, init),
          others: others
        },
        unstarted: unstarted(protocol, process, init),
        allowed: allowed(protocol, process, init),
        others:
          for(
            name <- others,
            do: other(protocol, name, process, init, name in clients, kinds, turns)
          ),
        tasks:
          for({name, %{owner: ^process} = task} <- protocol.tasks, do: {name, results(task)}),
        patterns: patterns(protocol, init),
        turns: turns,
        depth: law[:depth] || 100,
        trust: law[:trust] || :kernel,
        cutoffs: law[:cutoff] || [],
        cutoff_impls: law[:cutoff_impls] || []
      }
      |> then(&{path, &1})
    end

    defp kinds(p), do: Map.new(p.messages, fn {name, message} -> {name, message.kind} end)

    defp client?(p, name),
      do: Enum.any?(p.rules, &(&1.process == name and &1.trigger == :spontaneous))

    defp results(task), do: task.results ++ if(task.crash?, do: [:writ_crash], else: [])

    defp initial(p, process, nil), do: p.processes[process].initial

    defp initial(p, process, init) do
      rule = Enum.find(p.rules, &(&1.process == process and &1.trigger == {:receive, init}))
      hd(Steps.nexts(rule, p.processes[process].initial))
    end

    # The answers to messages that come before the server has started.
    defp unstarted(_p, _process, nil), do: []

    defp unstarted(p, process, init) do
      state = p.processes[process].initial

      for %{process: ^process, trigger: {:receive, message}} = rule <- p.rules,
          state in rule.states,
          {:reply, _, replies} <- rule.actions,
          do:
            {if(message == init, do: :init, else: Check.flat(p.messages[message].pattern)),
             replies}
    end

    defp states(table) do
      for {state, cells, _line} <- table.rows, state != :impossible do
        {state,
         for(
           {path, cell} <- cells,
           cell != :any,
           do: {path, if(cell == :set, do: cell, else: Check.flat(cell))}
         )}
      end
    end

    defp steps(p, process, init, others) do
      for {{state, trigger}, rules} <- Steps.groups(p, process, init) do
        kind = with({:receive, name} <- trigger, do: p.messages[name].kind, else: (_ -> :info))

        runs =
          for run <- Steps.runs(p, process, rules, state), not run.looped? do
            actions = Enum.flat_map(run.steps, & &1.actions)

            {replies(p, run, trigger), run.state, run.path, answers(p, actions, trigger),
             for(name <- others, sends = sends(p, actions, name), sends != [], do: {name, sends})}
          end

        {state, kind, Check.flat(Conformance.pattern_of(p, trigger)), name(trigger),
         Enum.uniq(runs)}
      end
    end

    # What the protocol has for each state and message, in words, for a failure to show.
    defp allowed(p, process, init) do
      for {{state, trigger}, rules} <- Steps.groups(p, process, init), into: %{} do
        runs =
          for run <- Steps.runs(p, process, rules, state), not run.looped? do
            calls = for {call, reply} <- run.path, do: "after #{call} → #{reply}"

            reply =
              with {:receive, name} <- trigger,
                   replies when replies != [] <- Steps.replies(run, name),
                   do: ["replies #{replies |> Enum.uniq() |> Enum.join(" or ")}"],
                   else: (_ -> [])

            next = if run.state == state, do: "stays #{state}", else: next(run.state)
            Enum.join(calls ++ reply ++ [next], ", ")
          end

        {{"#{state}", "#{name(trigger)}"}, Enum.uniq(runs)}
      end
    end

    defp next(:stopped), do: "stops"
    defp next(state), do: "moves to #{state}"

    defp name({:receive, name}), do: name
    defp name({:finish, task, result}), do: :"#{task} → #{result}"
    defp name({:crash, task}), do: :"#{task} → crash"

    defp replies(p, run, {:receive, name}) do
      if p.messages[name].kind == :call do
        for reply <- run |> Steps.replies(name) |> Enum.uniq(),
            do: if(reply == :later, do: :later, else: pattern(p, reply))
      else
        []
      end
    end

    defp replies(_p, _run, _trigger), do: []

    defp answers(p, actions, trigger) do
      for {:answer, _, message, replies} <- actions, trigger != {:receive, message} do
        {Check.flat(p.messages[message].pattern), Enum.map(replies, &pattern(p, &1))}
      end
    end

    defp sends(p, actions, name) do
      Enum.flat_map(actions, fn
        {:send, _, messages, ^name} ->
          [Enum.map(messages, &sent(p, &1))]

        {:decision, _, decision, ^name} ->
          [Enum.map(p.decisions[decision].outcomes, &sent(p, &1))]

        _ ->
          []
      end)
    end

    defp sent(_p, :nothing), do: :nothing
    defp sent(p, name), do: {p.messages[name].kind, Check.flat(p.messages[name].pattern)}

    defp pattern(p, name), do: Check.flat(Protocol.pattern(p, name))

    ## The other processes

    defp other(p, name, process, init, client?, kinds, turns) do
      rules = for rule <- p.rules, rule.process == name, do: rule(p, rule, name, kinds)

      if client? and Enum.any?(rules, &match?({_, {:receive, _, :call, _}, _}, &1)),
        do: raise(ArgumentError, "a law can't have #{name} both start something and take calls")

      finished = Enum.find(p.finished, &(&1.process == name))

      %{
        name: name,
        client?: client?,
        spec: %{
          server: process,
          init: init,
          turns: turns,
          rules: rules,
          initial: p.processes[name].initial,
          finished: if(finished, do: finished.states, else: :any)
        }
      }
    end

    defp rule(p, rule, name, kinds) do
      trigger =
        case rule.trigger do
          {:receive, message} ->
            {:receive, message, kinds[message], Check.flat(p.messages[message].pattern)}

          {:reply, call, replies} ->
            {:reply, call,
             for(
               reply <- replies,
               do: if(reply == :exit, do: :exit, else: {reply, pattern(p, reply)})
             )}

          {:finish, task, :any} ->
            {:finish, task, p.tasks[task].results}

          other ->
            other
        end

      states = if rule.states == :any, do: p.processes[name].states, else: rule.states
      actions = Enum.flat_map(rule.actions, &action(&1, p, kinds))
      # The state changes before a call is made, and the call is last.
      {calls, rest} = Enum.split_with(actions, &match?({:call, _, _}, &1))
      {states, trigger, rest ++ calls}
    end

    defp action({:send, _, messages, to}, p, kinds) do
      case Enum.filter(messages, &from_runtime?(p, &1)) do
        [] -> [{:send, to, for(m <- messages, do: if(m == :nothing, do: m, else: {m, kinds[m]}))}]
        [message | _] -> [{:exit, message}]
      end
    end

    defp action({:decision, _, decision, to}, p, kinds),
      do: [{:send, to, for(m <- p.decisions[decision].outcomes, do: {m, kinds[m]})}]

    defp action({:call, _, to, message}, _p, _kinds), do: [{:call, to, message}]
    defp action({:reply, _, replies}, _p, _kinds), do: [{:reply, replies}]
    defp action({:answer, _, call, replies}, _p, _kinds), do: [{:answer, call, replies}]
    defp action({:start, _, task}, p, _kinds), do: [{:start, task, results(p.tasks[task])}]
    defp action({:become, _, state}, _p, _kinds), do: [{:next, [state]}]
    defp action({:stop, _}, _p, _kinds), do: [{:next, [:stopped]}]

    defp action({:choose, _, choices}, _p, _kinds) do
      states =
        Enum.map(choices, fn
          {:become, _, state} -> state
          {:stop, _} -> :stopped
        end)

      [{:next, states}]
    end

    # The runtime sends these when the process ends.
    defp from_runtime?(p, name),
      do: name != :nothing and Pattern.first(p.messages[name].pattern) in [:DOWN, :EXIT]

    ## Generated code

    # What each name stands for, unless the module says so itself.
    defp patterns(p, init) do
      replies = for {_, %{replies: replies}} <- p.messages, reply <- replies, do: reply
      results = for {_, %{results: results}} <- p.tasks, result <- results, do: result

      Map.merge(
        Map.new(replies ++ results, &{&1, Protocol.pattern(p, &1)}),
        for({name, message} <- p.messages, name != init, into: %{}, do: {name, message.pattern})
      )
    end

    defp values(module, plan) do
      unless Module.defines?(module, {:start, 1}),
        do:
          raise(ArgumentError, "define start(processes) in #{inspect(module)}; see Writ.LynxCase")

      used = used(plan)

      clauses =
        for {name, pattern} <- plan.patterns, name in used do
          value =
            cond do
              takes?(module, 1, name) ->
                quote(do: message(unquote(name)))

              takes?(module, 2, name) ->
                quote(do: message(unquote(name), processes))

              Pattern.first(pattern) in [:DOWN, :EXIT] ->
                quote(do: {:DOWN, nil, :process, nil, :normal})

              true ->
                case plain(pattern) do
                  {:ok, value} ->
                    Macro.escape(value)

                  :error ->
                    raise ArgumentError,
                          "define message(#{inspect(name)}) in #{inspect(module)} to give a value like #{Pattern.describe(pattern)}"
                end
            end

          quote do
            def __writ_value__(unquote(name), processes) do
              _ = processes
              unquote(value)
            end
          end
        end

      tasks =
        for {task, results} <- plan.tasks do
          quote do
            def __writ_task__(unquote(task)) do
              case Lynx.Client.choose(unquote(results)) do
                # An exit would log, which laws leave out.
                :writ_crash -> Process.exit(self(), :kill)
                result -> __writ_value__(result, %{})
              end
            end
          end
        end

      if clauses == [],
        do: [quote(do: def(__writ_value__(name, _processes), do: name)) | tasks],
        else: clauses ++ tasks
    end

    # The names that a stand-in or a task gives a value for.
    defp used(plan) do
      given =
        for %{spec: spec} <- plan.others, {_, _, actions} <- spec.rules, action <- actions do
          case action do
            {:send, _, messages} -> for {name, _} <- messages, do: name
            {:exit, name} -> [name]
            {:call, _, name} -> [name]
            {:reply, replies} -> replies
            {:answer, _, replies} -> replies
            _ -> []
          end
        end

      List.flatten([given, for({_, results} <- plan.tasks, do: results)])
    end

    # Whether the module has a clause of message/1 or message/2 for a name.
    defp takes?(module, arity, name) do
      case Module.get_definition(module, {:message, arity}) do
        {:v1, _, _, clauses} ->
          Enum.any?(clauses, fn {_, [first | _], _, _} -> not is_atom(first) or first == name end)

        nil ->
          false
      end
    end

    defp plain({:is, value}), do: {:ok, value}
    defp plain({:tag, name}), do: {:ok, name}

    defp plain({:tuple, items}) do
      items = Enum.map(items, &plain/1)

      if :error in items,
        do: :error,
        else: {:ok, items |> Enum.map(&elem(&1, 1)) |> List.to_tuple()}
    end

    defp plain(_), do: :error

    defp server(module, plan) do
      %{server: server, spec: spec} = plan
      stand_ins = Enum.map(plan.others, & &1.name) -- plan.clients
      kinds = Enum.uniq([:call | for({_, kind, _, _, _} <- spec.steps, do: kind)])
      continues? = function_exported?(server, :handle_continue, 2)

      tasks =
        for {task, _} <- plan.tasks,
            do: {task, quote(do: fn -> unquote(module).__writ_task__(unquote(task)) end)}

      quote do
        defmodule unquote(Module.concat(module, Server)) do
          @moduledoc false
          use Lynx.Recorder
          use GenServer

          alias Writ.Law.Server

          @impl true
          def init(_), do: {:ok, {:booting, %{}, []}}

          @impl true
          def handle_call({:writ_boot, client}, from, state) do
            case Server.boot(client, from, state, unquote(length(plan.clients))) do
              {:wait, state} ->
                {:noreply, state}

              {:ready, pids, callers} ->
                Server.introduce(unquote(stand_ins), pids)

                state =
                  unquote(
                    if plan.init, do: quote(do: {:unstarted, pids}), else: quote(do: begin(pids))
                  )

                Server.answer(callers, pids)
                {:noreply, state}
            end
          end

          unquote_splicing(unstarted_calls(plan))

          def handle_call(_message, _from, {:stopped, _}),
            do: {:reply, :writ_exit, {:stopped, :any}}

          def handle_call(message, from, {:up, _, _, {_, _, data}} = state) do
            unquote(server).handle_call(message, from, data)
            |> continue()
            |> Server.step(:call, message, from, state, unquote(Macro.escape(spec)))
          end

          unquote_splicing(
            for {kind, callback} <- [cast: :handle_cast, info: :handle_info], kind in kinds do
              quote do
                @impl true
                def unquote(callback)(message, {:up, _, _, {_, _, data}} = state) do
                  unquote(server).unquote(callback)(message, data)
                  |> continue()
                  |> Server.step(unquote(kind), message, nil, state, unquote(Macro.escape(spec)))
                end

                def unquote(callback)(_message, {:stopped, _}), do: {:noreply, {:stopped, :any}}
              end
            end
          )

          defp begin(pids) do
            pids
            |> Map.merge(%{unquote_splicing(tasks)})
            |> unquote(module).start()
            |> unquote(server).init()
            |> begun()
            |> Server.started(pids, unquote(Macro.escape(spec)))
          end

          unquote_splicing(continue(server, continues?))
        end
      end
    end

    defp unstarted_calls(%{init: nil}), do: []

    defp unstarted_calls(plan) do
      for {pattern, replies} <- plan.unstarted do
        if pattern == :init do
          quote do
            def handle_call(:writ_start, _from, {:unstarted, pids}),
              do: {:reply, {:writ_reply, unquote(hd(replies))}, begin(pids)}
          end
        else
          quote do
            def handle_call(message, _from, {:unstarted, _} = state) do
              true = Writ.Law.Check.matches?(unquote(Macro.escape(pattern)), message)
              {:reply, {:writ_reply, Lynx.Client.choose(unquote(replies))}, state}
            end
          end
        end
      end
    end

    # A handle_continue runs before the next message, so it is part of the same step.
    defp continue(server, true) do
      [
        quote do
          defp begun({:ok, data, {:continue, more}}) do
            {:noreply, data} = continue(unquote(server).handle_continue(more, data))
            {:ok, data}
          end

          defp begun(other), do: other

          defp continue({:noreply, data, {:continue, more}}),
            do: continue(unquote(server).handle_continue(more, data))

          defp continue({:reply, reply, data, {:continue, more}}),
            do: Server.replied(reply, continue(unquote(server).handle_continue(more, data)))

          defp continue(other), do: other
        end
      ]
    end

    defp continue(_server, false) do
      [
        quote do
          defp begun(started), do: started
          defp continue(did), do: did
        end
      ]
    end

    defp stand_in(module, %{client?: true} = other) do
      quote do
        defmodule unquote(named(module, other.name)) do
          @moduledoc false
          use Lynx.Recorder
          use Lynx.Client
          alias Writ.Law.StandIn

          @impl true
          def init(pids, _) do
            unquote(other.name)
            |> StandIn.new(unquote(Macro.escape(other.spec)), &unquote(module).__writ_value__/2)
            |> StandIn.join(pids)
          end

          @impl true
          def turn(state), do: StandIn.turn(state)
        end
      end
    end

    defp stand_in(module, other) do
      quote do
        defmodule unquote(named(module, other.name)) do
          @moduledoc false
          use Lynx.Recorder
          use GenServer
          alias Writ.Law.StandIn

          @impl true
          def init(_) do
            {:ok,
             StandIn.new(
               unquote(other.name),
               unquote(Macro.escape(other.spec)),
               &unquote(module).__writ_value__/2
             )}
          end

          @impl true
          def handle_call(message, from, state), do: StandIn.call(message, from, state)
          @impl true
          def handle_cast(message, state), do: StandIn.got(:cast, message, state)
          @impl true
          def handle_info(message, state), do: StandIn.got(:info, message, state)
        end
      end
    end

    defp named(module, name), do: Module.concat([module, "StandIn", Macro.camelize("#{name}")])

    # Error messages, logs, and files, which bring in most of the standard library. No server
    # needs them to follow a protocol, except to say what went wrong.
    @always [
      {Writ.Answers, :check!, 6},
      {Writ.Answers, :facts!, 2},
      {Kernel, :inspect, 1},
      {Kernel, :inspect, 2},
      {ArgumentError, :exception, 1},
      {KeyError, :exception, 1},
      {Task, :invalid_owner_error, 1},
      {Task.Supervised, :get_running, 1},
      {Task.Supervised, :format_report, 1},
      {:proc_lib, :get_label, 1},
      Elixir.Protocol.UndefinedError,
      Exception,
      Inspect.Algebra,
      IO,
      Logger,
      :logger,
      :io,
      :io_lib,
      :code,
      :file,
      :prim_file
    ]

    # Each use of a protocol brings in all its implementations.
    @impls [
      {Enumerable, except: [List, Map]},
      {Collectable, except: [List, Map]},
      {String.Chars, except: [Atom, BitString, Integer]}
    ]

    defp law(module, plan, extra) do
      %{process: process, clients: clients} = plan
      servers = Enum.map(plan.others, & &1.name) -- clients

      specs =
        for name <- [process | servers] do
          target =
            if name == process, do: Module.concat(module, Server), else: named(module, name)

          {name, {target, nil}}
        end

      cutoffs =
        for target <- Enum.uniq(@always ++ plan.cutoffs ++ extra.cutoffs) do
          target =
            case target do
              fun when is_function(fun) ->
                {:module, m} = Function.info(fun, :module)
                {:name, f} = Function.info(fun, :name)
                {:arity, a} = Function.info(fun, :arity)
                {m, f, a}

              other ->
                other
            end

          case target do
            {m, f, a} -> quote(do: cutoff(&(unquote(m).unquote(f) / unquote(a))))
            m -> quote(do: cutoff(unquote(m)))
          end
        end

      defaults =
        for {protocol, _} = impl <- @impls,
            not List.keymember?(plan.cutoff_impls, protocol, 0),
            do: impl

      impls =
        for {protocol, opts} <- plan.cutoff_impls ++ defaults,
            do: quote(do: cutoff_impls(unquote(protocol), unquote(opts)))

      suffixes =
        for {m, f, a} <- extra.partial do
          quote do
            termination_suffix(&(unquote(m).unquote(f) / unquote(a)), %Lynx.Lean{
              source: "partial_fixpoint",
              file: unquote(plan.file),
              indentation: 0,
              span: unquote(plan.line)
            })
          end
        end

      proof =
        "first | lynx_check (depth := #{plan.depth}) | lynx_counterexample (depth := #{plan.depth})"

      quiet =
        for name <- servers, do: quote(do: Writ.Law.StandIn.quiet?(var!(servers).unquote(name)))

      done =
        for name <- clients,
            do: quote(do: Writ.Law.StandIn.finished?(var!(clients).unquote(name)))

      ensures = Enum.reduce(quiet ++ done, &quote(do: unquote(&2) and unquote(&1)))

      quote do
        defmodule unquote(Module.concat(module, Law)) do
          @moduledoc false
          # The module that uses Writ.LynxCase has the test, so that it can explain a failure.
          use ExUnit.Case, register: false
          use Lynx.Case

          laws "follows" do
            # How a task calls the function it was given.
            dynamic(&:erlang.apply/2)
            unquote_splicing(cutoffs ++ impls ++ suffixes)

            server_law(follows_its_protocol,
              servers: unquote(specs),
              clients: unquote(for name <- clients, do: {name, {named(module, name), nil}}),
              # The last one is only for what is still in the inbox.
              turns: unquote(plan.turns + 1),
              instances: 1,
              history: {Writ.Law.Check, nil},
              invariants: [
                {unquote(process), Writ.Law.Check.answered?(var!(state), var!(history))}
              ],
              ensures: unquote(ensures),
              trust: unquote(plan.trust),
              proof: %Lynx.Lean{
                source: unquote(proof),
                file: unquote(plan.file),
                indentation: 0,
                span: unquote(plan.line)
              }
            )
          end
        end
      end
    end

    ## Running

    @doc false
    def run(module, plan) do
      {:ok, _} = Application.ensure_all_started(:lynx)
      attempt(module, plan, %{cutoffs: [], partial: []})
    end

    # Lynx has to translate all the code that a server could reach. What it can't translate is
    # left out, one function at a time, until the rest can be. That can't hide a mistake,
    # because a run that reaches what is left out fails.
    defp attempt(module, plan, extra) do
      try do
        verify(module, plan, extra)
      rescue
        error in [CompileError, ArgumentError, ExUnit.AssertionError, ExUnit.MultiError] ->
          message = Exception.message(error)

          case leave_out(message, extra) do
            {:ok, extra} ->
              attempt(module, plan, extra)

            :error ->
              if System.get_env("LYNX_DEBUG", "") != "", do: IO.puts(message)
              ExUnit.Assertions.flunk(Trace.explain(message, plan))
          end
      end
    end

    defp verify(module, plan, extra) do
      if System.get_env("LYNX_DEBUG", "") != "" and extra != %{cutoffs: [], partial: []},
        do: IO.puts("Writ leaves out #{inspect(extra, limit: :infinity)}")

      name = Module.concat(module, Law)
      :code.purge(name)
      :code.delete(name)
      Code.compile_quoted(law(module, plan, extra), plan.file)
      [test] = for %{name: test} <- name.__ex_unit__().tests, do: test
      apply(name, test, [%{}])
    end

    @unsupported ~r/unsupported built-in function (\S+)\/(\d+)\./
    @cyclic ~r/cyclic module call to (\S+)\/(\d+) \(/
    # The function that has code Lynx can't translate is the first of the calls it lists.
    @untranslated ~r/unsupported .*?\n\s+\S+:\d*: (\S+)\/(\d+)\n/s
    @endless ~r/fail to show termination for\s+(\S+)\.«([^»]+)\/(\d+)»/

    defp leave_out(message, extra) do
      partial = Regex.scan(@endless, message, capture: :all_but_first)
      error = exception_in_cycle(message)

      cut =
        Enum.find_value([@unsupported, @cyclic, @untranslated], fn regex ->
          with [_, name, arity] <- Regex.run(regex, message) do
            {{:., _, [module, function]}, _, _} = Code.string_to_quoted!(name <> "()")
            {module, _} = Code.eval_quoted(module)
            {module, function, String.to_integer(arity)}
          end
        end)

      cond do
        error != nil and error not in extra.cutoffs ->
          added(error, :cutoffs, extra)

        cut != nil ->
          added(cut, :cutoffs, extra)

        partial != [] ->
          Enum.reduce(partial, :error, fn [module, function, arity], found ->
            extra = with({:ok, extra} <- found, do: extra, else: (_ -> extra))
            module = String.replace_prefix(module, "Erlang.", "")
            mfa = {String.to_atom(module), String.to_atom(function), String.to_integer(arity)}
            with :error <- added(mfa, :partial, extra), do: found
          end)

        true ->
          :error
      end
    end

    # Modules that need each other often do so only to raise an error.
    defp exception_in_cycle(message) do
      with [_, cycle] <- Regex.run(~r/cyclic module call.*?\((\S+ -> [^)]*)\)/, message) do
        cycle
        |> String.split(" -> ")
        |> Enum.map(&(&1 |> String.trim_leading(":") |> name_to_module()))
        |> Enum.find(&(Code.ensure_loaded?(&1) and function_exported?(&1, :exception, 1)))
      end
    end

    defp name_to_module(name),
      do: if(name =~ ~r/\A[A-Z]/, do: Module.concat([name]), else: String.to_atom(name))

    # Leaving the same function out twice wouldn't help.
    defp added(mfa, key, extra) do
      if mfa in extra[key], do: :error, else: {:ok, Map.update!(extra, key, &[mfa | &1])}
    end
  end
end
