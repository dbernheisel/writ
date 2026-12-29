defmodule Writ.Protocol.Runner do
  @moduledoc false

  # Runs a server through the steps of its protocol, for Writ.ProtocolCase. Writ.Protocol.Walk
  # uses the same stand-ins and checks for more than one step.
  #
  # The test process stands in for the rest of the system. It watches the
  # server with a trace, which shows what arrives and what is sent without a
  # change to the server, and in the order the server did it. After each step it
  # asks for the server's data with a system message, which is only answered once the
  # step, with any handle_continue, is done.

  alias Writ.Protocol
  alias Writ.Protocol.{Conformance, Pattern, States, Steps}

  ## Planning

  # What starts a step. A handle_continue belongs to the callback that asked for it.
  @callbacks [handle_call: 3, handle_cast: 2, handle_info: 2]

  # One step for each thing that can happen, each way its calls can be
  # answered, and each reply and next state it can lead to.
  def plan(p, process, table, init) do
    steps =
      for {{state, trigger}, rules} <- Steps.groups(p, process, init),
          runs = p |> Steps.runs(process, rules, state) |> Enum.reject(& &1.looped?),
          {_path, runs} <- Enum.group_by(runs, & &1.path),
          rows = runs |> Enum.group_by(&way/1) |> Enum.sort() |> Enum.map(&elem(&1, 1)),
          outcomes = for(runs <- rows, outcome <- outcomes(runs, trigger, p), do: {runs, outcome}),
          {runs, {reply, next}} <- outcomes do
        [run | _] = runs

        %{
          state: state,
          on: trigger,
          reply: reply,
          next: next,
          choice?: match?([_, _ | _], outcomes),
          calls: run.path,
          actions: Enum.flat_map(run.steps, & &1.actions),
          line: hd(run.steps).line,
          way: way(run)
        }
      end

    initial = if init, do: started_in(p, process, init), else: p.processes[process].initial
    %{protocol: p, process: process, table: table, initial: initial, steps: steps}
  end

  @doc "The rows of the protocol that a run takes, which tells it from others."
  def way(run), do: Enum.map(run.steps, & &1.id)

  defp started_in(p, process, init) do
    %{initial: initial} = p.processes[process]
    rule = Enum.find(p.rules, &(&1.process == process and &1.trigger == {:receive, init}))
    if rule, do: hd(Steps.nexts(rule, initial)), else: initial
  end

  # One row doesn't say which reply goes with which next state. So when it has
  # a choice of both, each is tested with the other left open, as a
  # list.
  defp outcomes([run | _] = runs, trigger, p) do
    replies = replies(run, trigger, p)
    nexts = runs |> Enum.map(& &1.state) |> Enum.uniq()

    if match?([_, _ | _], replies) and match?([_, _ | _], nexts),
      do: Enum.map(replies, &{&1, nexts}) ++ Enum.map(nexts, &{replies, &1}),
      else: for(reply <- replies, next <- nexts, do: {reply, next})
  end

  defp replies(run, {:receive, message}, p) do
    if p.messages[message].kind == :call,
      do: run |> Steps.replies(message) |> Enum.uniq(),
      else: [nil]
  end

  defp replies(_run, _trigger, _p), do: [nil]

  def title(step) do
    calls = Enum.map_join(step.calls, "", fn {call, reply} -> ", #{call} → #{reply}" end)
    reply = if step.reply, do: "replies #{either(step.reply)}, ", else: ""

    next =
      step.next
      |> List.wrap()
      |> Enum.map_join(" or ", fn
        :stopped -> "stops"
        next when next == step.state -> "stays #{next}"
        next -> "moves to #{next}"
      end)

    "#{step.state}: #{describe(step.on)}#{calls} → #{reply}#{next}"
  end

  def either(names), do: names |> List.wrap() |> Enum.join(" or ")

  defp describe({:receive, message}), do: "#{message}"
  defp describe({:finish, task, result}), do: "#{task} → #{result}"
  defp describe({:crash, task}), do: "#{task} → crash"

  # The shortest way to a state, avoiding calls that exit where it can, since
  # the stand-in that was called is gone afterwards.
  defp route(plan, target) do
    calm = Enum.reject(plan.steps, fn step -> Enum.any?(step.calls, &(elem(&1, 1) == :exit)) end)

    search(calm, [{plan.initial, []}], [plan.initial], target) ||
      search(plan.steps, [{plan.initial, []}], [plan.initial], target)
  end

  defp search(_steps, [], _seen, _target), do: nil
  defp search(_steps, [{target, route} | _], _seen, target), do: Enum.reverse(route)

  defp search(steps, [{state, route} | rest], seen, target) do
    found =
      for step <- steps,
          step.state == state,
          is_atom(step.next),
          step.next not in [:stopped | seen],
          uniq: true,
          do: step

    found = Enum.uniq_by(found, & &1.next)

    search(
      steps,
      rest ++ Enum.map(found, &{&1.next, [&1 | route]}),
      seen ++ Enum.map(found, & &1.next),
      target
    )
  end

  ## Running

  # Answers `:ok` or `{:error, message}`.
  def run(module, plan, index) do
    step = Enum.at(plan.steps, index)

    case route(plan, step.state) do
      nil ->
        {:error,
         "the protocol has no way from #{plan.initial} to #{step.state} that a test can take"}

      route ->
        # A server that stops must not take the test with it.
        Process.flag(:trap_exit, true)
        ctx = begin(module, plan, step)

        try do
          data = data!(ctx)
          check_state!(ctx, plan.initial, data, "after it started")
          ctx = %{ctx | data: data}
          ctx = Enum.reduce(route, ctx, &perform(&2, &1, "on the way to #{step.state}: "))
          ctx = Enum.reduce(waiting(plan, step), ctx, &perform(&2, &1, "with a caller waiting: "))
          stayed!(ctx, step)
          perform(ctx, step, "")
          :ok
        after
          :trace.session_destroy(ctx.session)
          Process.exit(ctx.server, :shutdown)
        end
    end
  catch
    {:writ_failed, message} ->
      {:error, "#{message}\n\n#{plan.protocol.source}:#{Enum.at(plan.steps, index).line}"}
  end

  # A server that sends itself a message can leave the state before the step comes.
  defp stayed!(%{plan: %{table: nil}}, _step), do: :ok

  defp stayed!(ctx, step) do
    with {:ok, state} when state != step.state <- States.name(ctx.plan.table, ctx.data) do
      fail!(
        "#{title(step)}: couldn't be tested on its own, because the server went on from " <>
          "#{step.state} to #{state} with a message that it sent itself. " <>
          "Random walks, with walks: 100, test such a server"
      )
    end
  end

  def fail!(message), do: throw({:writ_failed, message})

  # When a step answers waiting callers, there have to be some: one for each
  # answer, so that `first or repeat` has two.
  defp waiting(plan, step) do
    for {:answer, _, message, replies} <- step.actions,
        step.on != {:receive, message},
        earlier =
          Enum.find(plan.steps, fn earlier ->
            earlier.on == {:receive, message} and earlier.state == step.state and
              earlier.next == step.state and earlier.reply == :later
          end),
        _ <- replies,
        do: earlier
  end

  def begin(module, plan, step) do
    test = self()
    %{protocol: p, process: process} = plan

    stand_ins =
      for name <- p.order,
          name != process,
          into: %{},
          do: {name, spawn_link(fn -> stand_in(test, name) end)}

    tasks =
      for {name, %{owner: ^process}} <- p.tasks, into: %{}, do: {name, fn -> task(test, name) end}

    processes = Map.merge(stand_ins, tasks)

    server =
      case callback(module, :start, processes, describe_step(step, processes, nil)) do
        {:ok, {:ok, server}} when is_pid(server) ->
          server

        {:ok, server} when is_pid(server) ->
          server

        {:ok, other} ->
          fail!("start should return {:ok, pid}, but it returned #{inspect(other)}")

        :undefined ->
          fail!(
            "define start(processes) in #{inspect(module)}, to start the server; see Writ.ProtocolCase"
          )
      end

    session = :trace.session_create(:writ, test, [])
    :trace.process(session, server, true, [:send, :receive, :call])
    for arity <- 3..4, do: :trace.function(session, {:erlang, :send_after, arity}, [], [:global])

    {server_module, _, _} = :proc_lib.translate_initial_call(server)

    for {name, arity} <- @callbacks,
        do: :trace.function(session, {server_module, name, arity}, [], [:global])

    %{
      module: module,
      plan: plan,
      p: p,
      server: server,
      monitor: Process.monitor(server),
      session: session,
      processes: processes,
      names: Map.new(stand_ins, fn {name, pid} -> {pid, name} end),
      # The callers without an answer yet, by the tag of their call.
      callers: %{},
      tasks: %{},
      data: nil
    }
  end

  def describe_step(step, processes, data) do
    step
    |> Map.take([:state, :on, :reply, :next, :calls])
    |> Map.merge(%{processes: processes, data: data})
  end

  # Calls the test module's function, with the step if it takes one. A
  # function without a clause for the arguments is one that isn't defined.
  def callback(module, name, value, step) do
    args = if function_exported?(module, name, 2), do: [value, step], else: [value]
    arity = length(args)

    if function_exported?(module, name, arity) do
      try do
        {:ok, apply(module, name, args)}
      rescue
        error in FunctionClauseError ->
          if match?(%{module: ^module, function: ^name, arity: ^arity}, error),
            do: :undefined,
            else: reraise(error, __STACKTRACE__)
      end
    else
      :undefined
    end
  end

  defp value!(ctx, name, pattern, step) do
    step = describe_step(step, ctx.processes, ctx.data)

    case given(ctx.module, name, step) do
      {:ok, value} ->
        unless Pattern.matches?(pattern, value),
          do:
            fail!(
              "message(#{inspect(name)}) gave #{inspect(value)}, which isn't a #{Pattern.describe(pattern)}"
            )

        value

      :undefined ->
        case plain(pattern) do
          {:ok, value} ->
            value

          :error ->
            fail!(
              "define message(#{inspect(name)}) to give a value like #{Pattern.describe(pattern)}"
            )
        end
    end
  end

  # A generator for the walks serves here too, with a value of a moderate size.
  defp given(module, name, step) do
    with :undefined <- callback(module, :message, name, step),
         {:ok, generator} <- callback(module, :generate, name, step),
         do:
           {:ok,
            apply(Writ.Protocol.Walk, :sample, [generator, ExUnit.configuration()[:seed], 10])}
  end

  def plain({:is, value}), do: {:ok, value}
  def plain({:tag, name}), do: {:ok, name}

  def plain({:tuple, items}) do
    items = Enum.map(items, &plain/1)

    if :error in items,
      do: :error,
      else: {:ok, items |> Enum.map(&elem(&1, 1)) |> List.to_tuple()}
  end

  def plain(_), do: :error

  ## The rest of the system

  defp stand_in(test, name) do
    receive do
      {:writ_call, server, message} -> :gen_server.send_request(server, message)
      {:"$gen_call", from, message} -> send(test, {:writ_called, name, from, message})
      {:writ_reply, from, reply} -> GenServer.reply(from, reply)
      :writ_exit -> exit(:normal)
      _ -> :ok
    end

    stand_in(test, name)
  end

  defp task(test, name) do
    send(test, {:writ_task, name, self()})

    receive do
      {:writ_finish, result} -> result
      :writ_crash -> exit(:writ_crash)
    end
  end

  ## One step

  defp perform(ctx, step, prefix) do
    where = prefix <> title(step)
    ctx = trigger(ctx, step, where)
    arrived = await_arrival(ctx, step, where)

    ctx =
      case arrived do
        {:"$gen_call", {_, tag}, _} ->
          {:receive, message} = step.on
          put_in(ctx.callers[tag], %{message: message, own?: true})

        _ ->
          ctx
      end

    ref = ask(ctx)
    {ended, log} = finish(ctx, step, step.calls, ref, where, {arrived, []})
    {seen, next, later} = own({arrived, log ++ log(ctx)})

    ctx = check_replies!(ctx, step, seen, where)
    check_sends!(ctx, step, seen, where)
    ctx = check_tasks!(ctx, step, where)

    nexts = List.wrap(step.next)

    # What the server sent itself may have been handled already. The next callback has the data
    # that this one left.
    left =
      case next do
        nil -> ended
        {_name, args} -> {:data, List.last(args)}
      end

    data =
      case left do
        :stopped ->
          unless :stopped in nexts,
            do:
              fail!(
                "#{where}: the server stopped, but the protocol says it's #{either(nexts)}" <>
                  hint(step)
              )

          nil

        {:data, data} ->
          if nexts == [:stopped], do: fail!("#{where}: the server keeps running" <> hint(step))
          check_state!(ctx, nexts -- [:stopped], data, where, hint(step))
          # A value for the next message has to fit what the server holds by now.
          with({:data, now} <- ended, do: now, else: (_ -> data))
      end

    answered = for {_, {tag, _}} <- later, is_map_key(ctx.callers, tag), do: tag
    ctx = %{ctx | callers: Map.drop(ctx.callers, answered)}
    callers = Map.new(ctx.callers, fn {tag, caller} -> {tag, %{caller | own?: false}} end)
    %{ctx | callers: callers, data: data}
  end

  # When the data decides, the test may have given the wrong data.
  defp hint(%{choice?: true, on: {:receive, message}}),
    do: ". If it depends on the data, give message(#{inspect(message)}, step) that leads to it"

  defp hint(%{choice?: true}),
    do: ". If it depends on the data, have start(processes, step) lead to it"

  defp hint(_step), do: ""

  defp trigger(ctx, %{on: {:receive, name}} = step, _where) do
    message = ctx.p.messages[name]
    value = value!(ctx, name, message.pattern, step)

    case message.kind do
      :call -> send(caller(ctx, message), {:writ_call, ctx.server, value})
      :cast -> GenServer.cast(ctx.server, value)
      :info -> send(ctx.server, value)
    end

    ctx
  end

  defp trigger(ctx, %{on: {:finish, task, result}} = step, where) do
    {pid, ctx} = task!(ctx, task, where)
    send(pid, {:writ_finish, value!(ctx, result, Protocol.pattern(ctx.p, result), step)})
    ctx
  end

  defp trigger(ctx, %{on: {:crash, task}}, where) do
    {pid, ctx} = task!(ctx, task, where)
    send(pid, :writ_crash)
    ctx
  end

  def caller(ctx, message) do
    Enum.find_value(message.from, &ctx.processes[&1]) ||
      fail!("#{message.name} has no caller to stand in for")
  end

  # The process of a task that the server started.
  def task!(ctx, name, where) do
    case Map.pop(ctx.tasks, name) do
      {nil, _} ->
        receive do
          {:writ_task, ^name, pid} -> {pid, ctx}
        after
          ctx.plan.timeout ->
            fail!(
              "#{where}: the task #{name} didn't start; the server's task has to call the function #{name} that start gets"
            )
        end

      {pid, tasks} ->
        {pid, %{ctx | tasks: tasks}}
    end
  end

  # The trace shows the message once it's in the inbox. Asking for the data
  # before that could be answered too early.
  defp await_arrival(ctx, step, where) do
    pattern = Conformance.pattern_of(ctx.p, step.on)
    kind = with({:receive, name} <- step.on, do: ctx.p.messages[name].kind, else: (_ -> :info))
    %{server: server, monitor: monitor} = ctx
    deadline = deadline(ctx)

    loop = fn loop ->
      receive do
        {:trace, ^server, :receive, received} ->
          value =
            case received do
              {:"$gen_call", _, value} when kind == :call -> {:ok, value}
              {:"$gen_cast", value} when kind == :cast -> {:ok, value}
              value when kind == :info -> {:ok, value}
              _ -> :other
            end

          if match?({:ok, _}, value) and Pattern.matches?(pattern, elem(value, 1)),
            do: received,
            else: loop.(loop)

        {:DOWN, ^monitor, _, _, reason} ->
          fail!("#{where}: the server crashed\n\n" <> Exception.format_exit(reason))
      after
        left(deadline) -> fail!("#{where}: the server didn't get the message")
      end
    end

    loop.(loop)
  end

  # Waits until the step is done, answering its calls as the step says.
  defp finish(ctx, step, calls, ref, where, {arrived, log}) do
    monitor = ctx.monitor
    never = &"#{where}: the server never made the call #{elem(hd(&1), 0)}"

    receive do
      {^ref, {:ok, data}} ->
        if calls != [], do: fail!(never.(calls))
        {{:data, data}, log}

      {:DOWN, ^monitor, _, _, reason} ->
        # Another process may need to know, so it stays known.
        send(self(), {:DOWN, monitor, :process, ctx.server, reason})

        expected? =
          :stopped in List.wrap(step.next) and
            (reason in [:normal, :shutdown, :noproc] or match?({:shutdown, _}, reason))

        log = log ++ log(ctx)

        case own({arrived, log}) do
          {_, nil, _} ->
            unless expected?,
              do: fail!("#{where}: the server crashed\n\n" <> Exception.format_exit(reason))

          {_, {_, [message | _]}, _} ->
            unless reason in [:normal, :shutdown, :noproc] or match?({:shutdown, _}, reason),
              do:
                fail!(
                  "#{where}: afterwards the server crashed on another message, such as " <>
                    "#{inspect(message)}\n\n" <> Exception.format_exit(reason)
                )
        end

        {:stopped, log}

      {:writ_called, name, from, message} ->
        log = log ++ log(ctx)
        {_, next, _} = own({arrived, log})

        case calls do
          [_ | _] when next != nil ->
            fail!(never.(calls))

          # It's already at the next message, which is a step of its own.
          [] when next != nil ->
            answer_aside(ctx, name, from, message, step, where)
            finish(ctx, step, [], ref, where, {arrived, log})

          [{call, reply} | rest] ->
            %{to: to, pattern: pattern} = ctx.p.messages[call]

            unless to == name and Pattern.matches?(pattern, message),
              do:
                fail!(
                  "#{where}: the server called #{name} with #{inspect(message)}, but the protocol says #{call} → #{to}"
                )

            if reply == :exit,
              do: send(ctx.processes[name], :writ_exit),
              else:
                send(
                  ctx.processes[name],
                  {:writ_reply, from, value!(ctx, reply, Protocol.pattern(ctx.p, reply), step)}
                )

            finish(ctx, step, rest, ref, where, {arrived, log})

          [] ->
            fail!(
              "#{where}: the server called #{name} with #{inspect(message)}, which the protocol doesn't have there"
            )
        end
    after
      ctx.plan.timeout -> fail!("#{where}: the server didn't finish in #{ctx.plan.timeout} ms")
    end
  end

  defp answer_aside(ctx, name, from, message, step, where) do
    call =
      Enum.find(Map.values(ctx.p.messages), fn declared ->
        declared.kind == :call and declared.to == name and
          Pattern.matches?(declared.pattern, message)
      end)

    case call do
      %{replies: [reply | _]} ->
        value = value!(ctx, reply, Protocol.pattern(ctx.p, reply), step)
        send(ctx.processes[name], {:writ_reply, from, value})

      _ ->
        fail!(
          "#{where}: afterwards the server called #{name} with #{inspect(message)}, which the protocol doesn't have"
        )
    end
  end

  # The request that :sys.get_state/1 makes.
  def ask(ctx) do
    ref = make_ref()
    send(ctx.server, {:system, {self(), ref}, :get_state})
    ref
  end

  def data!(ctx) do
    ref = ask(ctx)
    monitor = ctx.monitor

    receive do
      {^ref, {:ok, data}} ->
        data

      {:DOWN, ^monitor, _, _, reason} ->
        fail!("the server stopped when it started: " <> Exception.format_exit(reason))
    after
      ctx.plan.timeout -> fail!("the server didn't answer after it started")
    end
  end

  defp check_state!(ctx, states, data, where, hint \\ "")
  defp check_state!(%{plan: %{table: nil}}, _states, _data, _where, _hint), do: :ok

  defp check_state!(ctx, states, data, where, hint) do
    states = List.wrap(states)

    case States.name(ctx.plan.table, data) do
      {:ok, state} ->
        unless state in states,
          do:
            fail!(
              "#{where}: the server is #{state}, but the protocol says it's #{either(states)}" <>
                hint
            )

      {:error, held} ->
        fail!(
          "#{where}: the server is in none of its states, with #{held}; the protocol says it's #{either(states)}"
        )
    end
  end

  ## What the server did

  # What the trace has of the server by now, in order: `{:sent, {to, message}}`, and
  # `{:handles, callback, args}` where a callback starts.
  defp log(ctx) do
    server = ctx.server
    delivered = :trace.delivered(ctx.session, server)

    receive do
      {:trace_delivered, ^server, ^delivered} -> :ok
    end

    server |> traces([]) |> Enum.reverse()
  end

  defp traces(server, acc) do
    receive do
      {:trace, ^server, kind, message, to} when kind in [:send, :send_to_non_existing_process] ->
        traces(server, [{:sent, {to, message}} | acc])

      {:trace, ^server, :call, {:erlang, :send_after, [_time, to, message | _]}} ->
        traces(server, [{:sent, {to, message}} | acc])

      {:trace, ^server, :call, {_server, callback, args}} ->
        traces(server, [{:handles, callback, args} | acc])

      {:trace, ^server, _, _} ->
        traces(server, acc)
    after
      0 -> acc
    end
  end

  # Divides a log into what the server sent while it handled the message, the callback that came
  # next, and what it sent from there. A message that no callback takes has all of it.
  defp own({arrived, log}) do
    message =
      case arrived do
        {:"$gen_call", _, message} -> message
        {:"$gen_cast", message} -> message
        message -> message
      end

    {_before, rest} = Enum.split_while(log, &(not match?({:handles, _, [^message | _]}, &1)))
    rest = if rest == [], do: log, else: tl(rest)
    {own, rest} = Enum.split_while(rest, &(not match?({:handles, _, _}, &1)))
    sent = fn log -> for {:sent, sent} <- log, do: sent end

    case rest do
      [] -> {sent.(own), nil, []}
      [{:handles, callback, args} | rest] -> {sent.(own), {callback, args}, sent.(rest)}
    end
  end

  def check_replies!(ctx, step, seen, where) do
    answers =
      for {_, {tag, value}} <- seen, is_map_key(ctx.callers, tag), do: {tag, value}

    allowed =
      for {:answer, _, message, replies} <- step.actions, reply <- replies, do: {message, reply}

    for {tag, %{message: message, own?: own?}} <- ctx.callers do
      expected =
        cond do
          own? -> List.wrap(step.reply) -- [:later]
          true -> for {^message, reply} <- allowed, do: reply
        end

      whose = if own?, do: "the reply", else: "the answer to a caller waiting on #{message}"

      case {for({^tag, value} <- answers, do: value), expected} do
        {[], []} ->
          :ok

        {[], _} ->
          unless own? and :later in List.wrap(step.reply),
            do: fail!("#{where}: #{whose} never came")

        {[value | _], []} ->
          fail!(
            "#{where}: the server replied #{inspect(value)} to #{message}, but the protocol says later"
          )

        {[value | _], _} ->
          unless Enum.any?(expected, &Pattern.matches?(Protocol.pattern(ctx.p, &1), value)),
            do:
              fail!(
                "#{where}: #{whose} was #{inspect(value)}, but the protocol says #{either(expected)}" <>
                  if(own?, do: hint(step), else: "")
              )
      end
    end

    %{ctx | callers: Map.drop(ctx.callers, Enum.map(answers, &elem(&1, 0)))}
  end

  # Matches what was sent with what the protocol says, one to one.
  def check_sends!(ctx, step, seen, where) do
    sent =
      for {to, message} <- seen,
          name = receiver(ctx, to),
          # Libraries mark a place in their own inbox with a reference.
          not (to == ctx.server and is_reference(message)),
          sent = sent(name, message),
          do: sent

    expected =
      Enum.flat_map(step.actions, fn
        {:send, _, names, to} -> [{to, names}]
        {:decision, _, decision, to} -> [{to, ctx.p.decisions[decision].outcomes}]
        _ -> []
      end)

    extra =
      Enum.reduce(expected, sent, fn {to, names}, sent ->
        case Enum.find(sent, fn {name, kind, message} ->
               name == to and Enum.any?(names -- [:nothing], &is?(ctx, &1, kind, message))
             end) do
          nil ->
            unless :nothing in names,
              do: fail!("#{where}: the server didn't send #{Enum.join(names, " or ")} to #{to}")

            sent

          found ->
            List.delete(sent, found)
        end
      end)

    with [{name, _, message} | _] <- extra,
         do:
           fail!(
             "#{where}: the server sent #{inspect(message)} to #{name}, which the protocol doesn't have there"
           )
  end

  defp is?(ctx, name, kind, message) do
    declared = ctx.p.messages[name]
    declared.kind == kind and Pattern.matches?(declared.pattern, message)
  end

  def receiver(ctx, to) when is_pid(to),
    do: if(to == ctx.server, do: ctx.plan.process, else: ctx.names[to])

  def receiver(ctx, to) when is_atom(to) and to != nil,
    do:
      with(pid when is_pid(pid) <- Process.whereis(to), do: receiver(ctx, pid), else: (_ -> nil))

  def receiver(ctx, {name, node}) when node == node(), do: receiver(ctx, name)
  def receiver(_ctx, _to), do: nil

  # Calls are checked as they are answered, and the rest is OTP's own.
  defp sent(_name, {:"$gen_call", _, _}), do: nil
  defp sent(name, {:"$gen_cast", message}), do: {name, :cast, message}
  defp sent(_name, {:system, _, _}), do: nil
  defp sent(name, message), do: {name, :info, message}

  def check_tasks!(ctx, step, where) do
    for {:start, _, task} <- step.actions, reduce: ctx do
      ctx ->
        {pid, ctx} = task!(%{ctx | tasks: Map.delete(ctx.tasks, task)}, task, where)
        put_in(ctx.tasks[task], pid)
    end
  end

  defp deadline(ctx), do: System.monotonic_time(:millisecond) + ctx.plan.timeout
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
