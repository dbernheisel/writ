if Code.ensure_loaded?(StreamData) do
  defmodule Writ.Protocol.Walk do
    @moduledoc false

    # Walks a server along random ways through its protocol, for Writ.ProtocolCase.
    #
    # A walk is a list of moves, which are only numbers. What they stand for is decided as the
    # walk goes, from what the server can get in the state it's really in. So any part of a list
    # is a walk too, and StreamData can shorten a list that fails.
    #
    # Unlike a single step, a walk also has what the server sends itself. The trace shows each
    # message that a callback starts with, and the server's data then. That divides what the
    # server did into steps, also those that nobody waited for.

    import Writ.Protocol.Runner,
      only: [
        ask: 1,
        begin: 3,
        callback: 4,
        caller: 2,
        check_replies!: 4,
        check_sends!: 4,
        check_tasks!: 3,
        data!: 1,
        describe_step: 3,
        either: 1,
        fail!: 1,
        plain: 1,
        receiver: 2,
        task!: 3,
        way: 1
      ]

    alias Writ.Protocol
    alias Writ.Protocol.{Conformance, Pattern, States, Steps}

    @callbacks [handle_call: 3, handle_cast: 2, handle_info: 2]
    # How often to wait for a server that keeps sending itself messages.
    @rounds 200

    @doc """
    Answers `{:ok, missed}` or `{:error, message}`. `missed` are the steps of the plan that no
    walk did anything like.
    """
    def run(module, plan, seed) do
      steps = plan.steps
      plan = prepare(plan)
      Process.put(:writ_reached, MapSet.new())

      result =
        StreamData.check_all(
          moves(plan.walk_length),
          [initial_seed: {0, 0, seed}, max_runs: plan.walks, max_shrinking_steps: 200],
          fn moves ->
            case alone(module, plan, moves) do
              :ok -> {:ok, nil}
              {:error, message} -> {:error, message}
            end
          end
        )

      case result do
        {:ok, _} ->
          reached = Process.get(:writ_reached)
          {:ok, Enum.reject(steps, fn step -> Enum.any?(reached, &reached?(step, &1)) end)}

        {:error, %{shrunk_failure: message}} ->
          {:error, message <> "\n\nTo repeat it: mix test --seed #{seed}"}
      end
    end

    # A step with a list, such as two next states, leaves that open.
    defp reached?(step, {state, on, way, reply, next}) do
      step.state == state and step.on == on and step.way == way and
        (step.reply == nil or reply in List.wrap(step.reply)) and next in List.wrap(step.next)
    end

    defp prepare(plan) do
      %{protocol: p, process: process, init: init} = plan
      groups = p |> Steps.groups(process, init) |> Map.new()

      runs =
        Map.new(groups, fn {{state, trigger}, rules} ->
          runs = p |> Steps.runs(process, rules, state) |> Enum.reject(& &1.looped?)
          {{state, trigger}, Enum.map(runs, &expected(&1, state, trigger, p))}
        end)

      triggers =
        for {{_, trigger}, _} <- Enum.sort_by(groups, fn {_, [rule | _]} -> rule.line end),
            uniq: true,
            do: trigger

      Map.merge(plan, %{runs: runs, triggers: triggers, first: p.processes[process].initial})
    end

    # In the form of a step of Writ.Protocol.Runner.
    defp expected(run, state, trigger, p) do
      reply =
        with {:receive, name} <- trigger,
             :call <- p.messages[name].kind,
             do: run |> Steps.replies(name) |> Enum.uniq(),
             else: (_ -> nil)

      %{
        state: state,
        on: trigger,
        reply: reply,
        next: run.state,
        choice?: false,
        calls: run.path,
        actions: Enum.flat_map(run.steps, & &1.actions),
        line: hd(run.steps).line,
        way: way(run)
      }
    end

    # Which trigger comes, which outcome its data is for, how calls are answered, and what the
    # data is made from.
    defp moves(length) do
      number = StreamData.integer(0..999)

      move =
        {number, number, StreamData.list_of(number, length: 3), number, StreamData.integer(0..20)}

      move |> StreamData.list_of(max_length: length) |> StreamData.resize(length)
    end

    # Each walk has a process of its own, whose end takes everything with it. Names that the
    # test registered are free again for the next one.
    defp alone(module, plan, moves) do
      test = self()
      callers = [test | Process.get(:"$callers", [])]

      {pid, monitor} =
        spawn_monitor(fn ->
          Process.put(:"$callers", callers)
          Process.flag(:trap_exit, true)
          Process.put(:writ_reached, MapSet.new())
          result = walk(module, plan, moves)
          send(test, {self(), result, Process.get(:writ_reached)})
          exit(:shutdown)
        end)

      result =
        receive do
          {^pid, result, reached} ->
            Process.put(:writ_reached, MapSet.union(Process.get(:writ_reached), reached))
            result

          {:DOWN, ^monitor, _, _, reason} ->
            {:error, Exception.format_exit(reason)}
        end

      receive do
        {:DOWN, ^monitor, _, _, _} -> result
      after
        0 ->
          receive do
            {:DOWN, ^monitor, _, _, _} -> result
          after
            5_000 -> result
          end
      end
    end

    defp walk(module, plan, moves) do
      start = %{state: plan.initial, on: nil, reply: nil, next: nil, calls: []}

      Process.put(:writ_history, [])

      try do
        ctx = begin(module, plan, start)
        Process.put(:writ_ctx, ctx)
        watch(ctx)

        ctx =
          Map.merge(ctx, %{
            data: data!(ctx),
            states: [plan.initial],
            # Callbacks that aren't compared yet, the newest first.
            seen: [],
            timers: [],
            count: 0,
            arrived?: false,
            asked: nil,
            asked_after: 0,
            setting: nil,
            answers: %{},
            history: [],
            doing: nil,
            move: {0, 0, [0], 0, 0}
          })

        ctx = %{ctx | states: now!(ctx, ctx.data) || ctx.states}
        ctx = started(ctx)

        Enum.reduce_while(moves, ctx, fn move, ctx ->
          case step(%{ctx | move: move}) do
            {:cont, ctx} -> {:cont, ctx}
            :halt -> {:halt, ctx}
          end
        end)

        :ok
      catch
        {:writ_failed, message} -> {:error, told(message, plan)}
        kind, reason -> {:error, told(Exception.format(kind, reason, __STACKTRACE__), plan)}
      after
        with %{} = ctx <- Process.get(:writ_ctx), do: clean(ctx)
      end
    end

    defp watch(%{session: session, plan: plan}) do
      for {name, arity} <- @callbacks,
          do: :trace.function(session, {plan.server, name, arity}, [], [:global])

      # The timer that it sets is returned.
      for arity <- 3..4 do
        :trace.function(session, {:erlang, :send_after, arity}, [{:_, [], [{:return_trace}]}], [
          :global
        ])
      end
    end

    defp clean(ctx) do
      :trace.session_destroy(ctx.session)
      stop(ctx.server, :shutdown)
      for {pid, _} <- ctx.names, do: stop(pid, :kill)
    end

    defp stop(pid, reason) do
      monitor = Process.monitor(pid)
      Process.exit(pid, reason)

      receive do
        {:DOWN, ^monitor, _, _, _} -> :ok
      after
        500 -> Process.exit(pid, :kill)
      end
    end

    # The tasks that a server starts in init/1.
    defp started(%{plan: %{init: nil}} = ctx), do: ctx

    defp started(%{p: p, plan: plan} = ctx) do
      actions =
        for %{process: process, trigger: {:receive, message}} = rule <- p.rules,
            process == plan.process and message == plan.init and plan.first in rule.states,
            action <- rule.actions,
            do: action

      check_tasks!(ctx, %{actions: actions}, "when it started")
    end

    defp told(message, plan) do
      steps =
        for {step, index} <-
              (Process.get(:writ_history) || []) |> Enum.reverse() |> Enum.with_index(1),
            do: "  #{index}. #{step}\n"

      line = with nil <- Process.get(:writ_line), do: plan.protocol.processes[plan.process].line

      IO.iodata_to_binary([
        "#{plan.process} doesn't follow its protocol\n\n",
        if(steps == [], do: [], else: [steps, "\n"]),
        message,
        "\n\n#{plan.protocol.source}:#{line}"
      ])
    end

    ## One move

    defp step(ctx) do
      {which, _, _, _, _} = ctx.move
      ready = Enum.flat_map(ctx.plan.triggers, &List.wrap(ready(&1, ctx)))
      going = Enum.reject(ready, fn {trigger, _} -> ends?(trigger, ctx) end)

      # Most walks should go on for a while. A number stands for the same trigger in most states,
      # so that a shorter list still means much the same.
      ready = if going == [] or rem(which, 4) == 0, do: ready, else: going

      case Enum.min_by(ready, fn {trigger, _} -> :erlang.phash2({which, trigger}) end, fn ->
             nil
           end) do
        nil ->
          :halt

        {trigger, how} ->
          ctx = %{ctx | doing: trigger}
          {value, ctx} = give(how, trigger, ctx)
          ctx = quiet(ctx, {trigger, value})
          if ctx.states == [:stopped], do: :halt, else: {:cont, %{ctx | doing: nil}}
      end
    end

    defp ends?(trigger, ctx) do
      for(state <- ctx.states, run <- ctx.plan.runs[{state, trigger}] || [], do: run.next)
      |> Enum.all?(&(&1 == :stopped))
    end

    defp ready(trigger, ctx) do
      if Enum.any?(ctx.states, &is_map_key(ctx.plan.runs, {&1, trigger})) do
        case trigger do
          {:receive, name} ->
            message = ctx.p.messages[name]

            if message.from == [ctx.plan.process],
              do: own(message, trigger, ctx),
              else: {trigger, :make}

          {_, task} ->
            if is_map_key(ctx.tasks, task), do: {trigger, :end}

          {_, task, _} ->
            if is_map_key(ctx.tasks, task), do: {trigger, :end}
        end
      end
    end

    # What it sends itself comes by itself, except that nobody waits for a timer. One that
    # the test module has a value for can come at any time, such as a timer that is out of date.
    defp own(message, trigger, ctx) do
      {_, _, _, seed, _} = ctx.move

      timer =
        Enum.find(ctx.timers, fn {ref, value} ->
          Pattern.matches?(message.pattern, value) and :erlang.read_timer(ref) != false
        end)

      given? = given(message.name, trigger, ctx) != :undefined

      cond do
        timer != nil and not (given? and rem(seed, 2) == 1) -> {trigger, {:timer, timer}}
        given? -> {trigger, :make}
        true -> nil
      end
    end

    defp give({:timer, {ref, value}}, _trigger, ctx) do
      # The timer goes off now. It can't go off again.
      if :erlang.cancel_timer(ref) != false, do: send(ctx.server, value)
      {value, %{ctx | timers: List.keydelete(ctx.timers, ref, 0)}}
    end

    defp give(:make, {:receive, name} = trigger, ctx) do
      message = ctx.p.messages[name]
      value = value!(ctx, name, message.pattern, trigger)

      case message.kind do
        :call -> send(caller(ctx, message), {:writ_call, ctx.server, value})
        :cast -> GenServer.cast(ctx.server, value)
        :info -> send(ctx.server, value)
      end

      {value, ctx}
    end

    defp give(:end, {:finish, task, result} = trigger, ctx) do
      value = value!(ctx, result, Protocol.pattern(ctx.p, result), trigger)
      {pid, ctx} = task!(ctx, task, "")
      send(pid, {:writ_finish, value})
      {value, ctx}
    end

    defp give(:end, {:crash, task}, ctx) do
      {pid, ctx} = task!(ctx, task, "")
      send(pid, :writ_crash)
      {:writ_crash, ctx}
    end

    ## Data

    # The outcome that the test module can give data for.
    defp intent(trigger, ctx) do
      {_, which, _, _, _} = ctx.move
      state = hd(ctx.states)

      case Enum.filter(ctx.plan.steps, &(&1.state == state and &1.on == trigger)) do
        [] -> %{state: state, on: trigger, reply: nil, next: nil, calls: []}
        steps -> Enum.at(steps, rem(which, length(steps)))
      end
      |> describe_step(ctx.processes, ctx.data)
    end

    defp given(name, trigger, ctx) do
      step = intent(trigger, ctx)

      with :undefined <- callback(ctx.module, :generate, name, step) do
        with {:ok, value} <- callback(ctx.module, :message, name, step),
             do: {:value, value}
      else
        {:ok, generator} -> {:generate, generator}
      end
    end

    defp value!(ctx, name, pattern, trigger) do
      {from, value} =
        case given(name, trigger, ctx) do
          {:generate, generator} ->
            {"generate", pick(generator, ctx)}

          {:value, value} ->
            {"message", value}

          :undefined ->
            with :error <- plain(pattern), {:ok, generator} <- generator(pattern, ctx) do
              {nil, pick(generator, ctx)}
            else
              {:ok, value} ->
                {nil, value}

              :error ->
                fail!(
                  "define generate(#{inspect(name)}) or message(#{inspect(name)}) in #{inspect(ctx.module)} " <>
                    "to give a value like #{Pattern.describe(pattern)}"
                )
            end
        end

      unless Pattern.matches?(pattern, value),
        do:
          fail!(
            "#{from}(#{inspect(name)}) gave #{inspect(value)}, which isn't a #{Pattern.describe(pattern)}"
          )

      value
    end

    defp pick(generator, ctx) do
      {_, _, _, seed, size} = ctx.move
      sample(generator, seed, size)
    end

    @doc "The value that a generator always gives for a seed."
    def sample(generator, seed, size),
      do: generator |> StreamData.resize(size) |> StreamData.seeded(seed) |> Enum.at(0)

    defp generator({:is, value}, _ctx), do: {:ok, StreamData.constant(value)}
    defp generator({:tag, name}, _ctx), do: {:ok, StreamData.constant(name)}
    defp generator(:map, ctx), do: generator({:type, :map}, ctx)

    defp generator({:map, fields}, ctx) do
      items = for {key, item} <- fields, do: {key, generator(item, ctx)}

      if Enum.any?(items, &match?({_, :error}, &1)),
        do: :error,
        else: {:ok, items |> Map.new(fn {key, {:ok, item}} -> {key, item} end) |> made(fields)}
    end

    defp generator({:tuple, items}, ctx) do
      items = Enum.map(items, &generator(&1, ctx))

      if :error in items,
        do: :error,
        else: {:ok, items |> Enum.map(&elem(&1, 1)) |> List.to_tuple() |> StreamData.tuple()}
    end

    defp generator({:type, type}, ctx) do
      case type do
        :string -> {:ok, StreamData.string(:printable)}
        :integer -> {:ok, StreamData.integer()}
        :float -> {:ok, StreamData.float()}
        :number -> {:ok, StreamData.one_of([StreamData.integer(), StreamData.float()])}
        :boolean -> {:ok, StreamData.boolean()}
        :atom -> {:ok, StreamData.member_of([nil, true, :ok, :error, :writ])}
        :list -> {:ok, StreamData.list_of(StreamData.integer())}
        :map -> {:ok, StreamData.map_of(StreamData.string(:alphanumeric), StreamData.integer())}
        :pid -> {:ok, ctx.names |> Map.keys() |> Enum.sort() |> StreamData.member_of()}
        :reference -> {:ok, StreamData.constant(make_ref())}
        _ -> :error
      end
    end

    defp generator(_pattern, _ctx), do: :error

    # A struct also has the fields that the pattern leaves out.
    defp made(items, fields) do
      map = StreamData.fixed_map(items)

      case fields[:__struct__] do
        {:is, struct} -> StreamData.map(map, &struct(struct, Map.delete(&1, :__struct__)))
        nil -> map
      end
    end

    ## Waiting

    # Until the server has taken the message and everything that it sent itself since.
    defp quiet(ctx, sent), do: quiet(ctx, sent, deadline(ctx), 0)

    defp quiet(ctx, sent, deadline, rounds) do
      before = ctx.count
      ref = ask(ctx)
      {ended, ctx} = finish(%{ctx | asked: ref, asked_after: 0}, ref, deadline)
      ctx = pull(ctx)
      arrived? = ctx.arrived? or Enum.any?(ctx.seen, &arrived?(&1, sent, ctx))
      ctx = %{ctx | arrived?: arrived?}

      case ended do
        {:stopped, reason} ->
          ctx = settle(ctx, {:stopped, reason})
          %{ctx | states: [:stopped]}

        {:data, data} ->
          ctx = settle(ctx, {:data, data})

          cond do
            not arrived? and left(deadline) == 0 ->
              fail!("#{doing(ctx)}: the server didn't get the message")

            rounds > @rounds ->
              %{ctx | arrived?: false}

            not arrived? ->
              Process.sleep(1)
              quiet(ctx, sent, deadline, 0)

            ctx.count != before or ctx.seen != [] ->
              quiet(ctx, sent, deadline(ctx), rounds + 1)

            true ->
              %{ctx | arrived?: false}
          end
      end
    end

    defp arrived?(seen, {{:receive, name}, value}, ctx),
      do: seen.kind == ctx.p.messages[name].kind and seen.message === value

    defp arrived?(seen, {trigger, _value}, ctx),
      do:
        seen.kind == :info and
          Pattern.matches?(Conformance.pattern_of(ctx.p, trigger), seen.message)

    # Until it answers `ref`, answering its calls in a way that the protocol has.
    defp finish(ctx, ref, deadline) do
      monitor = ctx.monitor

      receive do
        {^ref, {:ok, data}} ->
          {{:data, data}, ctx}

        {:DOWN, ^monitor, _, _, reason} ->
          {{:stopped, reason}, ctx}

        {:writ_called, name, {_, tag} = from, message} ->
          ctx = ctx |> pull() |> settle(:going)
          {call, reply, trigger} = answer!(ctx, name, message)

          if reply == :exit do
            send(ctx.processes[name], :writ_exit)
          else
            value = value!(ctx, reply, Protocol.pattern(ctx.p, reply), trigger)
            send(ctx.processes[name], {:writ_reply, from, value})
          end

          finish(put_in(ctx.answers[tag], {call, reply}), ref, deadline)
      after
        left(deadline) ->
          fail!("#{doing(ctx)}: the server didn't finish in #{ctx.plan.timeout} ms")
      end
    end

    defp answer!(%{seen: []} = ctx, name, message),
      do: fail!("#{doing(ctx)}: the server called #{name} with #{inspect(message)} on its own")

    defp answer!(%{seen: [seen | _]} = ctx, name, message) do
      {_, before} = ctx |> path(seen) |> List.pop_at(-1)
      {_, _, picks, _, _} = ctx.move

      options =
        for run <- runs(ctx, seen),
            List.starts_with?(run.calls, before),
            {call, reply} <- [Enum.at(run.calls, length(before))],
            %{to: ^name, pattern: pattern} <- [ctx.p.messages[call]],
            Pattern.matches?(pattern, message),
            uniq: true,
            do: {call, reply, run.on}

      if options == [],
        do:
          fail!(
            "#{while(ctx, seen)}: the server called #{name} with #{inspect(message)}, which the protocol doesn't have there"
          )

      pick = Enum.at(picks, rem(length(before), length(picks)))
      Enum.at(options, rem(pick, length(options)))
    end

    ## What the server did

    # Reads the trace up to now into `seen`.
    defp pull(ctx) do
      server = ctx.server
      delivered = :trace.delivered(ctx.session, server)

      receive do
        {:trace_delivered, ^server, ^delivered} -> :ok
      end

      read(ctx)
    end

    defp read(ctx) do
      server = ctx.server

      receive do
        trace when elem(trace, 0) == :trace and elem(trace, 1) == server ->
          trace |> Tuple.to_list() |> Enum.drop(2) |> noted(ctx) |> read()
      after
        0 -> ctx
      end
    end

    defp noted([:call, {_, name, args}], ctx)
         when name in [:handle_call, :handle_cast, :handle_info] do
      {kind, message, from, data} =
        case {name, args} do
          {:handle_call, [message, {_, tag}, data]} -> {:call, message, tag, data}
          {:handle_cast, [message, data]} -> {:cast, message, nil, data}
          {:handle_info, [message, data]} -> {:info, message, nil, data}
        end

      seen = %{kind: kind, message: message, from: from, data: data, sent: []}
      %{ctx | seen: [seen | ctx.seen], count: ctx.count + 1}
    end

    defp noted([:call, {:erlang, :send_after, [_time, to, message | _]}], ctx),
      do: ctx |> sent({to, message}) |> Map.put(:setting, {to, message})

    defp noted([:return_from, {:erlang, :send_after, _}, ref], %{setting: {to, message}} = ctx) do
      own? = to == ctx.server or (is_atom(to) and Process.whereis(to) == ctx.server)
      if own?, do: %{ctx | timers: ctx.timers ++ [{ref, message}]}, else: ctx
    end

    defp noted([:send, {ref, {:ok, _data}}, _to], %{asked: ref} = ctx) when ref != nil,
      do: %{ctx | asked_after: length(ctx.seen)}

    defp noted([kind, message, to], ctx) when kind in [:send, :send_to_non_existing_process],
      do: sent(ctx, {to, message})

    defp noted(_trace, ctx), do: ctx

    # What it sends before its first callback was compared with nothing before either.
    defp sent(%{seen: []} = ctx, _sent), do: ctx

    defp sent(%{seen: [seen | rest]} = ctx, sent),
      do: %{ctx | seen: [%{seen | sent: [sent | seen.sent]} | rest]}

    # Compares each callback that is over with the protocol. The data at the start of the next
    # one is what it left.
    defp settle(ctx, last) do
      seen = Enum.reverse(ctx.seen)

      {over, going} =
        case last do
          :going -> Enum.split(seen, -1)
          {:data, _} -> Enum.split(seen, ctx.asked_after)
          {:stopped, _} -> {seen, []}
        end

      ends =
        for({%{data: data}, index} <- Enum.with_index(over), index > 0, do: {:data, data}) ++
          if(last == :going, do: Enum.map(going, &{:data, &1.data}), else: [last])

      ctx =
        over
        |> Enum.zip(ends)
        |> Enum.reduce(ctx, fn {seen, ended}, ctx -> settled(seen, ended, ctx) end)

      with {:stopped, reason} <- last, [] <- over, do: crashed!(doing(ctx), reason)
      %{ctx | seen: Enum.reverse(going)}
    end

    defp settled(seen, ended, ctx) do
      case runs(ctx, seen) do
        [] ->
          undeclared(seen, ended, ctx)

        runs ->
          Process.put(:writ_line, hd(runs).line)
          ctx = %{ctx | data: seen.data}

          with {:stopped, reason} <- ended,
               true <- crash?(reason) or Enum.all?(runs, &(&1.next != :stopped)),
               do: crashed!(while(ctx, seen), reason)

          results = Enum.map(runs, &{&1, compare(&1, seen, ended, ctx)})

          case for {run, {:ok, ctx}} <- results, do: {run, ctx} do
            [] ->
              {run, {:error, _right, message}} =
                Enum.max_by(results, fn {_, {:error, right, _}} -> right end)

              Process.put(:writ_line, run.line)

              others =
                if match?([_, _ | _], results),
                  do:
                    " The protocol has #{length(results)} outcomes there, and none of them fits.",
                  else: ""

              fail!("#{while(ctx, seen)}: #{message}.#{others}")

            fits ->
              [{run, ctx} | _] = fits
              nexts = fits |> Enum.map(fn {run, _} -> run.next end) |> Enum.uniq()
              ctx = check_tasks!(ctx, run, while(ctx, seen))
              for {run, _} <- fits, do: reach(run, seen, ctx)

              callers =
                Map.new(ctx.callers, fn {tag, caller} -> {tag, %{caller | own?: false}} end)

              line = did(seen, run, nexts, ctx)
              Process.put(:writ_history, [line | Process.get(:writ_history)])
              data = with {:data, data} <- ended, do: data, else: (_ -> nil)
              %{ctx | states: nexts, callers: callers, data: data}
          end
      end
    end

    # When what it did fits several outcomes, nobody can tell which it was, so all of them count.
    defp reach(run, seen, ctx) do
      sent = for {_, {tag, value}} <- seen.sent, seen.from != nil, tag == seen.from, do: value

      replies =
        case {run.reply, sent} do
          {nil, _} -> [nil]
          {_, []} -> [:later]
          {names, [value | _]} -> Enum.filter(names, &(&1 != :later and like?(ctx, &1, value)))
        end

      reached = for reply <- replies, do: {run.state, run.on, run.way, reply, run.next}
      Process.put(:writ_reached, MapSet.union(Process.get(:writ_reached), MapSet.new(reached)))
    end

    defp like?(ctx, name, value), do: Pattern.matches?(Protocol.pattern(ctx.p, name), value)

    # One outcome of the protocol has to have all of what the server did.
    defp compare(run, seen, ended, ctx) do
      sent = Enum.reverse(seen.sent)

      ctx =
        with {:receive, name} <- run.on,
             :call <- seen.kind,
             do: put_in(ctx.callers[seen.from], %{message: name, own?: true}),
             else: (_ -> ctx)

      checks = [
        fn -> check_calls!(path(ctx, seen), run) end,
        fn -> check_next!(ctx, run, ended) end,
        fn -> check_replies!(ctx, run, sent, "") end,
        fn -> check_sends!(ctx, run, sent, "") end
      ]

      results =
        for check <- checks do
          try do
            {:ok, check.()}
          catch
            {:writ_failed, message} -> {:error, String.trim_leading(message, ": ")}
          end
        end

      case Enum.find(results, &match?({:error, _}, &1)) do
        nil ->
          {:ok, ctx} = Enum.at(results, 2)
          {:ok, ctx}

        {:error, message} ->
          {:error, Enum.count(results, &match?({:ok, _}, &1)), message}
      end
    end

    defp check_calls!(path, %{calls: path}), do: :ok

    defp check_calls!(path, run) do
      case Enum.drop(run.calls, length(path)) do
        [{call, _} | _] -> fail!("the server never made the call #{call}")
        [] -> fail!("the server made a call that the protocol doesn't have there")
      end
    end

    defp check_next!(_ctx, %{next: :stopped}, {:stopped, _}), do: :ok
    defp check_next!(_ctx, %{next: :stopped}, _data), do: fail!("the server keeps running")

    defp check_next!(_ctx, run, {:stopped, _}),
      do: fail!("the server stopped, but the protocol says it's #{run.next}")

    defp check_next!(ctx, run, {:data, data}) do
      case now!(ctx, data) do
        nil ->
          :ok

        states ->
          unless run.next in states,
            do: fail!("the server is #{either(states)}, but the protocol says it's #{run.next}")
      end
    end

    # The state that the data stands for, or nil when nothing tells.
    defp now!(%{plan: %{table: nil}}, _data), do: nil

    defp now!(ctx, data) do
      case States.name(ctx.plan.table, data) do
        {:ok, state} -> [state]
        {:error, held} -> fail!("the server is in none of its states, with #{held}")
      end
    end

    # Such as the exit of a task. The protocol has nothing to say about it, so it may not
    # do anything that the protocol would have.
    defp undeclared(seen, ended, ctx) do
      state = either(ctx.states)
      name = Enum.find_value(ctx.plan.triggers, &(fits?(&1, seen, ctx) && Steps.describe(&1)))
      what = if name, do: "#{name}, #{inspect(seen.message)}", else: inspect(seen.message)
      where = "#{state}: #{what}"

      with {:stopped, reason} <- ended, do: crashed!(where, reason)

      if name,
        do:
          fail!(
            "the server got #{what} while #{state}, and the protocol has no transition for that"
          )

      run = %{state: nil, on: nil, reply: nil, next: nil, actions: [], calls: []}
      sent = Enum.reverse(seen.sent)
      check_sends!(ctx, run, sent, "#{where}, which isn't in the protocol")
      ctx = check_replies!(ctx, run, sent, "#{where}, which isn't in the protocol")
      {:data, data} = ended

      with [now] <- now!(ctx, data), true <- now not in ctx.states do
        fail!("#{where}, which isn't in the protocol: the server is #{now} afterwards")
      end

      %{ctx | data: data}
    end

    defp runs(ctx, seen) do
      triggers = Enum.filter(ctx.plan.triggers, &fits?(&1, seen, ctx))

      for state <- ctx.states,
          trigger <- triggers,
          run <- ctx.plan.runs[{state, trigger}] || [],
          do: run
    end

    defp fits?({:receive, name} = trigger, seen, ctx) do
      ctx.p.messages[name].kind == seen.kind and
        Pattern.matches?(Conformance.pattern_of(ctx.p, trigger), seen.message)
    end

    # Only the task that was ended just now can have.
    defp fits?(trigger, seen, ctx) do
      trigger == ctx.doing and seen.kind == :info and
        Pattern.matches?(Conformance.pattern_of(ctx.p, trigger), seen.message)
    end

    # The calls that it made, with the answers. A stand-in that has exited doesn't get one.
    defp path(ctx, seen) do
      for {to, {:"$gen_call", {_, tag}, message}} <- Enum.reverse(seen.sent),
          name = receiver(ctx, to),
          name != ctx.plan.process do
        ctx.answers[tag] ||
          Enum.find_value(ctx.p.messages, {:unknown, :exit}, fn {call, declared} ->
            if declared.kind == :call and declared.to == name and
                 Pattern.matches?(declared.pattern, message),
               do: {call, :exit}
          end)
      end
    end

    ## Words

    defp crash?(reason),
      do: not (reason in [:normal, :shutdown, :noproc] or match?({:shutdown, _}, reason))

    defp crashed!(where, reason) do
      how = if crash?(reason), do: "crashed\n\n" <> Exception.format_exit(reason), else: "stopped"
      fail!("#{where}: the server #{how}")
    end

    defp doing(%{doing: nil} = ctx), do: either(ctx.states)
    defp doing(ctx), do: "#{either(ctx.states)}: #{Steps.describe(ctx.doing)}"

    defp while(ctx, seen), do: "#{either(ctx.states)}: #{got(seen, ctx)}"

    defp got(seen, ctx) do
      case Enum.find(ctx.plan.triggers, &fits?(&1, seen, ctx)) do
        nil ->
          show(seen.message)

        {:receive, name} ->
          if seen.message == name, do: "#{name}", else: "#{name}, #{show(seen.message)}"

        trigger ->
          Steps.describe(trigger)
      end
    end

    defp did(seen, run, nexts, ctx) do
      calls = Enum.map(run.calls, fn {call, reply} -> "#{call} → #{reply}" end)

      reply =
        for {_, {tag, value}} <- seen.sent,
            seen.from != nil,
            tag == seen.from,
            do: "replied #{show(value)}"

      next =
        case nexts do
          [:stopped] -> "stopped"
          [next] when next == run.state -> "stayed #{next}"
          nexts -> "moved to #{either(nexts)}"
        end

      "#{run.state}: #{got(seen, ctx)} → " <> Enum.join(calls ++ reply ++ [next], ", ")
    end

    defp show(value), do: inspect(value, limit: 8, printable_limit: 60, width: :infinity)

    defp deadline(ctx), do: System.monotonic_time(:millisecond) + ctx.plan.timeout
    defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
  end
end
