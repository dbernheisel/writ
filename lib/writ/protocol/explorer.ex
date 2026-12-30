defmodule Writ.Protocol.Explorer do
  @moduledoc false

  # Breadth-first search over every reachable system state. A state holds
  # each process's state, the messages waiting between each pair of
  # processes, the calls in flight, and the tasks still running. Delivery is
  # FIFO per sender and receiver, as on the BEAM, and any sender's oldest
  # message may arrive next. Breadth-first order makes every trace the
  # shortest run that reaches its problem.

  alias Writ.Protocol
  alias Writ.Protocol.{Finding, Report}

  def run(%Protocol{} = p, opts) do
    initial = %{
      p: Map.new(p.processes, fn {name, process} -> {name, process.initial} end),
      q: %{},
      w: %{},
      r: %{},
      t: []
    }

    ctx = %{
      p: p,
      limit: Keyword.fetch!(opts, :inbox_limit),
      max: Keyword.fetch!(opts, :max_states),
      rules: Map.new(p.rules, &{&1.id, &1})
    }

    acc = %{
      # Each state's number, in the order found, and the step that led to it.
      parents: %{initial => {0, nil}},
      # With calls: the steps between states, and where each caller waits.
      edges: if(Enum.any?(p.messages, fn {_, m} -> m.kind == :call end), do: []),
      waiting: %{},
      findings: %{},
      order: [],
      # Messages that a process doesn't get because it stops, or has.
      lost: %{},
      fired: MapSet.new(),
      reached: MapSet.new(Enum.map(initial.p, & &1)),
      sent: MapSet.new(),
      overflow: false
    }

    acc = loop(:queue.from_list([initial]), ctx, acc)
    acc = if acc.order == [], do: unanswered(acc, ctx), else: acc

    findings =
      acc.order
      |> Enum.reverse()
      |> Enum.map(&Map.fetch!(acc.findings, &1))

    findings =
      if findings == [], do: coverage(p, acc), else: findings

    lost = acc.lost |> Enum.sort() |> Enum.map(&elem(&1, 1))
    %Report{protocol: p, findings: findings ++ lost, states: map_size(acc.parents)}
  end

  defp loop(queue, ctx, acc) do
    case :queue.out(queue) do
      {:empty, _} ->
        acc

      {{:value, state}, queue} ->
        steps = successors(state, ctx)
        {id, _} = Map.fetch!(acc.parents, state)
        acc = waiting(acc, state, id)

        {queue, acc} =
          Enum.reduce(steps, {queue, acc}, fn
            {:ok, label, next, info}, {queue, acc} ->
              acc = acc |> note(next, info) |> lost(info.lost, state, label, ctx)

              case acc.parents do
                %{^next => {next_id, _}} ->
                  {queue, edge(acc, id, next_id)}

                parents ->
                  next_id = map_size(parents)
                  acc = %{acc | parents: Map.put(parents, next, {next_id, {state, label}})}
                  {:queue.in(next, queue), edge(acc, id, next_id)}
              end

            {:error, key, finding, label}, {queue, acc} ->
              {queue, record(acc, key, finding, trace(acc, state) ++ List.wrap(label))}
          end)

        acc =
          case deadlock(state, ctx) || (steps == [] && quiet(state, ctx)) do
            {key, finding} -> record(acc, key, finding, trace(acc, state))
            _ -> acc
          end

        cond do
          map_size(acc.parents) > ctx.max ->
            finding =
              Finding.error(
                :state_limit,
                "explored #{ctx.max} states without covering every run; raise :max_states or simplify the protocol",
                ctx.p.source
              )

            record(acc, :state_limit, finding, [])

          true ->
            loop(queue, ctx, acc)
        end
    end
  end

  defp edge(%{edges: nil} = acc, _from, _to), do: acc
  defp edge(acc, from, to), do: %{acc | edges: [{from, to} | acc.edges]}

  defp waiting(acc, state, id) do
    waiting =
      for {caller, _} <- state.w, not Map.has_key?(state.r, caller), reduce: acc.waiting do
        waiting -> Map.update(waiting, caller, [id], &[id | &1])
      end

    %{acc | waiting: waiting}
  end

  defp note(acc, next, info) do
    %{
      acc
      | fired: Enum.into(info.rules, acc.fired),
        sent: Enum.into(info.sent, acc.sent),
        reached: Enum.into(next.p, acc.reached)
    }
  end

  # The search is breadth-first, so the first run that loses a message is the shortest.
  defp lost(acc, lost, state, label, ctx) do
    for {name, from, to} <- lost, not is_map_key(acc.lost, {to, name}), reduce: acc do
      acc ->
        text =
          "#{to} can stop without ever getting #{name} from #{sender(from)}, " <>
            "and a message to a stopped process is lost"

        line = ctx.p.messages[name].line

        finding = %{
          Finding.note(:lost_message, text, ctx.p.source, line)
          | trace: trace(acc, state) ++ [label]
        }

        put_in(acc.lost[{to, name}], finding)
    end
  end

  defp record(acc, key, finding, trace) do
    if Map.has_key?(acc.findings, key) do
      acc
    else
      %{
        acc
        | findings: Map.put(acc.findings, key, %{finding | trace: trace}),
          order: [key | acc.order]
      }
    end
  end

  defp trace(acc, state), do: trace(acc, state, [])

  defp trace(acc, state, steps) do
    case Map.fetch!(acc.parents, state) do
      {_, nil} -> steps
      {_, {previous, label}} -> trace(acc, previous, [label | steps])
    end
  end

  ## Successors

  defp successors(state, ctx) do
    processes =
      Enum.flat_map(ctx.p.order, fn name ->
        current = state.p[name]

        cond do
          current == :stopped -> []
          Map.has_key?(state.w, name) -> resume(state, name, ctx)
          true -> spontaneous(state, name, current, ctx) ++ deliveries(state, name, current, ctx)
        end
      end)

    processes ++ tasks(state, ctx)
  end

  defp spontaneous(state, name, current, ctx) do
    for rule <- ctx.p.rules,
        rule.process == name,
        rule.trigger == :spontaneous,
        current in rule.states,
        outcome <- perform(rule, rule.actions, state, %{caller: nil}, ctx) do
      step(outcome, "#{name} (#{current})", rule)
    end
  end

  defp deliveries(state, name, current, ctx) do
    state.q
    |> Enum.filter(fn {{_from, to}, _} -> to == name end)
    |> Enum.sort()
    |> Enum.flat_map(fn {{from, _} = key, [message | rest]} ->
      state = %{state | q: put_queue(state.q, key, rest)}

      rules =
        Enum.filter(
          ctx.p.rules,
          &(&1.process == name and current in &1.states and handles?(&1.trigger, message))
        )

      heard = "#{name} (#{current}) receives #{describe(message)} from #{sender(from)}"

      case rules do
        [] ->
          [unhandled(name, current, message, from, ctx)]

        rules ->
          caller = with {:call, _, caller} <- message, do: caller

          for rule <- rules,
              outcome <- perform(rule, rule.actions, state, %{caller: caller}, ctx) do
            step(outcome, heard, rule)
          end
      end
    end)
  end

  # A caller blocked in GenServer.call waits only for its reply; other
  # messages stay in its inbox until the reply arrives.
  defp resume(state, name, ctx) do
    {callee, message, _rule_id} = state.w[name]

    case Map.fetch(state.r, name) do
      :error ->
        []

      {:ok, reply} ->
        current = state.p[name]
        state = %{state | w: Map.delete(state.w, name), r: Map.delete(state.r, name)}

        heard =
          if reply == :exit,
            do: "#{name} (#{current}) catches the exit from its call #{message} to #{callee}",
            else: "#{name} (#{current}) gets #{reply} back from #{callee}"

        rules =
          Enum.filter(ctx.p.rules, fn rule ->
            rule.process == name and current in rule.states and
              match?({:reply, ^message, _}, rule.trigger) and reply in elem(rule.trigger, 2)
          end)

        case rules do
          [] ->
            text =
              "#{name} can get #{reply} back from its call #{message} while #{current}, " <>
                "but no transition handles #{message} → #{reply}"

            finding =
              Finding.error(:unhandled_reply, text, ctx.p.source, ctx.p.messages[message].line)

            [{:error, {:unhandled_reply, name, current, message, reply}, finding, heard}]

          rules ->
            for rule <- rules,
                outcome <- perform(rule, rule.actions, state, %{caller: nil}, ctx) do
              step(outcome, heard, rule)
            end
        end
    end
  end

  defp tasks(state, ctx) do
    state.t
    |> Enum.uniq()
    |> Enum.flat_map(fn {task, owner} = running ->
      spec = ctx.p.tasks[task]
      state = %{state | t: List.delete(state.t, running)}

      outcomes =
        Enum.map(spec.results, &{{:result, task, &1}, "#{task} finishes with #{&1}"}) ++
          if spec.crash?, do: [{{:crash, task}, "#{task} crashes"}], else: []

      for {message, label} <- outcomes do
        case enqueue(state, {:task, task}, owner, message, ctx) do
          {:ok, next} -> {:ok, label, next, %{rules: [], sent: [], lost: []}}
          {:error, key, finding} -> {:error, key, finding, label}
        end
      end
    end)
  end

  defp step({:ok, next, log, fired}, heard, rule) do
    {lost, log} = Enum.split_with(log, &is_tuple/1)
    detail = if log == [], do: "", else: ": " <> Enum.join(log, ", ")
    sent = for "sends " <> rest <- log, do: rest
    sent = sent ++ for "calls " <> rest <- log, [_, m] = String.split(rest, " with "), do: m
    {:ok, "#{heard}#{detail} (line #{rule.line})", next, %{rules: fired, sent: sent, lost: lost}}
  end

  defp step({:error, key, finding, log}, heard, rule) do
    log = Enum.reject(log, &is_tuple/1)
    detail = if log == [], do: "", else: ": " <> Enum.join(log, ", ")
    {:error, key, finding, "#{heard}#{detail} (line #{rule.line})"}
  end

  defp unhandled(name, current, message, from, ctx) do
    {line, what} =
      case message do
        {:result, task, result} -> {ctx.p.tasks[task].line, "#{task} finishing with #{result}"}
        {:crash, task} -> {ctx.p.tasks[task].line, "#{task} crashing"}
        {_, msg} -> {ctx.p.messages[msg].line, "#{msg}"}
        {:call, msg, _} -> {ctx.p.messages[msg].line, "the call #{msg}"}
      end

    consequence =
      case message do
        {:call, _, _} ->
          "; GenServer.handle_call would crash with a FunctionClauseError"

        {:msg, m} ->
          if ctx.p.messages[m].kind == :cast, do: "; GenServer.handle_cast would crash", else: ""

        _ ->
          ""
      end

    finding =
      Finding.error(
        :unhandled_message,
        "#{name} can receive #{what} from #{sender(from)} while #{current}, but no rule handles it#{consequence}",
        ctx.p.source,
        line
      )

    {:error, {:unhandled, name, current, key(message)}, finding,
     "#{sender(from)} delivers #{describe(message)} to #{name} (#{current})"}
  end

  defp key({:result, task, result}), do: {:result, task, result}
  defp key({:crash, task}), do: {:crash, task}
  defp key({:msg, m}), do: m
  defp key({:call, m, _}), do: m

  defp handles?({:receive, m}, {:msg, m}), do: true
  defp handles?({:receive, m}, {:call, m, _}), do: true
  defp handles?({:finish, t, :any}, {:result, t, _}), do: true
  defp handles?({:finish, t, results}, {:result, t, r}) when is_list(results), do: r in results
  defp handles?({:crash, t}, {:crash, t}), do: true
  defp handles?(_, _), do: false

  defp describe({:msg, m}), do: "#{m}"
  defp describe({:call, m, _}), do: "the call #{m}"
  defp describe({:result, t, r}), do: "#{t}'s result #{r}"
  defp describe({:crash, t}), do: "#{t}'s crash"

  defp sender({:task, task}), do: "task #{task}"
  defp sender(name), do: "#{name}"

  ## Actions

  # Runs a rule's actions in order. Choices ("sends a or b") fan out into one
  # outcome per option, so the search covers each of them.
  defp perform(rule, actions, state, env, ctx) do
    Enum.reduce(actions, [{:ok, state, [], MapSet.new([rule.id])}], fn action, outcomes ->
      Enum.flat_map(outcomes, fn
        {:ok, state, log, fired} ->
          for result <- act(action, rule, state, env, ctx) do
            case result do
              {:ok, state, entry} -> {:ok, state, log ++ List.wrap(entry), fired}
              {:error, key, finding, entry} -> {:error, key, finding, log ++ List.wrap(entry)}
            end
          end

        error ->
          [error]
      end)
    end)
  end

  defp act({:send, from, messages, to}, _rule, state, _env, ctx) do
    for message <- messages do
      if message == :nothing,
        do: {:ok, state, "sends #{to} nothing"},
        else: deliver(state, from, to, {:msg, message}, "sends #{message} to #{to}", ctx)
    end
  end

  defp act({:decision, from, decision, to}, _rule, state, _env, ctx) do
    for outcome <- ctx.p.decisions[decision].outcomes do
      deliver(state, from, to, {:msg, outcome}, "sends #{outcome} (#{decision}) to #{to}", ctx)
    end
  end

  defp act({:call, from, to, message}, rule, state, _env, ctx) do
    entry = "calls #{to} with #{message}"

    stopped? = state.p[to] == :stopped

    if stopped? and catches?(ctx, from, message) do
      state = %{
        state
        | w: Map.put(state.w, from, {to, message, rule.id}),
          r: Map.put(state.r, from, :exit)
      }

      [{:ok, state, entry}]
    else
      call(state, from, to, message, rule, entry, stopped?, ctx)
    end
  end

  defp act({:reply, _from, replies}, _rule, state, env, _ctx) do
    for reply <- replies do
      if reply == :later,
        do: {:ok, state, "will answer later"},
        else: {:ok, %{state | r: Map.put(state.r, env.caller, reply)}, "replies #{reply}"}
    end
  end

  # Each waiting caller may get any of the replies, so every combination is
  # its own outcome.
  defp act({:answer, process, message, replies}, _rule, state, _env, _ctx) do
    Enum.reduce(held(state, process, message), [{:ok, state, []}], fn caller, outcomes ->
      for {:ok, state, log} <- outcomes, reply <- replies do
        {:ok, %{state | r: Map.put(state.r, caller, reply)},
         log ++ ["answers #{caller}'s call #{message} with #{reply}"]}
      end
    end)
  end

  defp act({:start, owner, task}, rule, state, _env, ctx) do
    running = Enum.count(state.t, &(&1 == {task, owner}))

    if running >= ctx.limit do
      finding =
        Finding.error(
          :unbounded_tasks,
          "#{owner} can start #{task} again before earlier runs finish, without limit (more than #{ctx.limit} at once)",
          ctx.p.source,
          rule.line
        )

      [{:error, {:unbounded_tasks, task}, finding, "starts #{task}"}]
    else
      [{:ok, %{state | t: Enum.sort([{task, owner} | state.t])}, "starts #{task}"}]
    end
  end

  defp act({:become, process, next}, _rule, state, _env, _ctx),
    do: [{:ok, %{state | p: Map.put(state.p, process, next)}, "becomes #{next}"}]

  defp act({:choose, _process, choices}, rule, state, env, ctx),
    do: Enum.flat_map(choices, &act(&1, rule, state, env, ctx))

  defp act({:stay, _process}, _rule, state, _env, _ctx), do: [{:ok, state, nil}]

  # Stopping exits every caller still waiting for an answer, whether its call
  # was received or not.
  defp act({:stop, process}, rule, state, _env, ctx) do
    waiting =
      for {caller, {^process, message, _}} <- Enum.sort(state.w),
          not Map.has_key?(state.r, caller),
          do: {caller, message}

    case Enum.reject(waiting, fn {caller, message} -> catches?(ctx, caller, message) end) do
      [{caller, message} | _] ->
        finding =
          Finding.error(
            :call_to_stopped,
            "#{process} can stop while #{caller} still waits for it to answer #{message}; GenServer.call exits the caller",
            ctx.p.source,
            rule.line
          )

        [{:error, {:call_to_stopped, caller, process}, finding, "stops"}]

      [] ->
        {dropped, queues} = Map.split_with(state.q, fn {{_, to}, _} -> to == process end)
        lost = for {{from, _}, messages} <- dropped, {:msg, m} <- messages, do: {m, from, process}
        tasks = Enum.reject(state.t, fn {_, owner} -> owner == process end)

        replies =
          Enum.reduce(waiting, state.r, fn {caller, _}, r -> Map.put(r, caller, :exit) end)

        [
          {:ok,
           %{state | p: Map.put(state.p, process, :stopped), q: queues, t: tasks, r: replies},
           ["stops" | lost]}
        ]
    end
  end

  defp call(state, from, to, message, rule, entry, stopped?, ctx) do
    if stopped? do
      finding =
        Finding.error(
          :call_to_stopped,
          "#{from} calls #{to} with #{message}, but #{to} has stopped; GenServer.call exits the caller",
          ctx.p.source,
          rule.line
        )

      [{:error, {:call_to_stopped, from, to}, finding, entry}]
    else
      case enqueue(state, from, to, {:call, message, from}, ctx) do
        {:ok, state} ->
          [{:ok, %{state | w: Map.put(state.w, from, {to, message, rule.id})}, entry}]

        {:error, key, finding} ->
          [{:error, key, finding, entry}]
      end
    end
  end

  # Callers whose call was received but not answered yet: they still wait, no
  # reply is on its way, and the call has left the inbox.
  defp held(state, process, message) do
    for {caller, {^process, ^message, _}} <- Enum.sort(state.w),
        not Map.has_key?(state.r, caller),
        {:call, message, caller} not in Map.get(state.q, {caller, process}, []),
        do: caller
  end

  defp catches?(ctx, caller, message) do
    Enum.any?(ctx.p.rules, fn rule ->
      rule.process == caller and match?({:reply, ^message, _}, rule.trigger) and
        :exit in elem(rule.trigger, 2)
    end)
  end

  defp deliver(state, from, to, message, entry, ctx) do
    case enqueue(state, from, to, message, ctx) do
      {:ok, state} when :erlang.map_get(to, state.p) == :stopped ->
        {:msg, name} = message
        {:ok, state, [entry, {name, from, to}]}

      {:ok, state} ->
        {:ok, state, entry}

      {:error, key, finding} ->
        {:error, key, finding, entry}
    end
  end

  # Messages to a stopped process are dropped, as on the BEAM.
  defp enqueue(state, from, to, message, ctx) do
    cond do
      state.p[to] == :stopped ->
        {:ok, state}

      length(Map.get(state.q, {from, to}, [])) >= ctx.limit ->
        finding =
          Finding.error(
            :unbounded_inbox,
            "#{to}'s inbox can fill with messages from #{sender(from)} faster than #{to} handles them (more than #{ctx.limit} waiting)",
            ctx.p.source
          )

        {:error, {:unbounded_inbox, from, to}, finding}

      true ->
        {:ok, %{state | q: Map.update(state.q, {from, to}, [message], &(&1 ++ [message]))}}
    end
  end

  defp put_queue(queues, key, []), do: Map.delete(queues, key)
  defp put_queue(queues, key, rest), do: Map.put(queues, key, rest)

  ## Calls that are never answered

  # Processes that wait on each other's calls can't continue, whatever the
  # rest of the system does.
  defp deadlock(%{w: w}, _ctx) when w == %{}, do: nil

  defp deadlock(state, ctx) do
    blocked = Map.drop(state.w, Map.keys(state.r))

    with cycle when cycle != nil <-
           Enum.find_value(Enum.sort(blocked), fn {caller, _} ->
             cycle(caller, caller, blocked, [])
           end) do
      {{:deadlock, Enum.sort(cycle)},
       blocked |> Map.take(cycle) |> waits("so none of them can continue", ctx)}
    end
  end

  defp cycle(caller, start, blocked, seen) do
    case blocked do
      %{^caller => {^start, _, _}} ->
        [caller | seen]

      %{^caller => {callee, _, _}} ->
        if callee not in seen, do: cycle(callee, start, blocked, [caller | seen])

      _ ->
        nil
    end
  end

  defp waits(w, consequence, ctx) do
    [{_, {_, _, rule_id}} | _] = waits = Enum.sort(w)

    chain =
      Enum.map_join(waits, ", and ", fn {caller, {callee, message, _}} ->
        "#{caller} waits for #{callee} to answer #{message}"
      end)

    Finding.error(
      :deadlock,
      "deadlock: #{chain}, #{consequence}",
      ctx.p.source,
      ctx.rules[rule_id].line
    )
  end

  # The rest of the system can keep running while a caller waits for an answer
  # that nothing can still give. That shows only once every run is known: no
  # sequence of steps leads from there to a state where the caller has it.
  defp unanswered(acc, ctx) do
    back = Enum.group_by(acc.edges || [], &elem(&1, 1), &elem(&1, 0))

    stuck =
      for {caller, ids} <- Enum.sort(acc.waiting),
          blocked = MapSet.new(ids),
          freed =
            for({from, to} <- acc.edges, from in blocked, to not in blocked, uniq: true, do: from),
          [_ | _] = left <- [blocked |> without(freed, back) |> Enum.to_list()],
          do: {Enum.min(left), caller}

    if stuck == [] do
      acc
    else
      states = Map.new(acc.parents, fn {state, {id, _}} -> {id, state} end)

      for {id, caller} <- Enum.sort(stuck), reduce: acc do
        acc ->
          state = states[id]
          {callee, message, rule_id} = state.w[caller]

          finding =
            Finding.error(
              :unanswered_call,
              "#{caller} can wait forever for #{callee} to answer #{message}, because nothing that can still happen answers it",
              ctx.p.source,
              ctx.rules[rule_id].line
            )

          record(acc, {:unanswered, caller}, finding, trace(acc, state))
      end
    end
  end

  defp without(blocked, [], _back), do: blocked

  defp without(blocked, freed, back) do
    blocked = MapSet.difference(blocked, MapSet.new(freed))
    before = for id <- freed, from <- Map.get(back, id, []), from in blocked, uniq: true, do: from
    without(blocked, before, back)
  end

  ## Quiescent states

  defp quiet(state, ctx) do
    cond do
      state.w != %{} ->
        finding = waits(state.w, "and no process can act", ctx)

        {{:deadlock, Map.keys(state.w) |> Enum.sort()}, finding}

      (unmet = Enum.reject(ctx.p.finished, &(state.p[&1.process] in &1.states))) != [] ->
        goal = hd(unmet)
        now = ctx.p.order |> Enum.map(&"#{&1} is #{state.p[&1]}") |> Enum.join(", ")

        finding =
          Finding.error(
            :stuck,
            "stuck: no process can act, but #{goal.process} is not #{Enum.join(goal.states, " or ")} (#{now})",
            ctx.p.source,
            goal.line
          )

        {{:stuck, state.p}, finding}

      true ->
        nil
    end
  end

  ## Coverage warnings, given only when the protocol has no errors

  defp coverage(p, acc) do
    rules =
      for rule <- p.rules, not MapSet.member?(acc.fired, rule.id) do
        Finding.warning(:unused_rule, "this rule never applies in any run", p.source, rule.line)
      end

    states =
      for name <- p.order,
          process = p.processes[name],
          state <- process.states,
          not MapSet.member?(acc.reached, {name, state}) do
        Finding.warning(
          :unreachable_state,
          "#{name} never becomes #{state}",
          p.source,
          process.line
        )
      end

    sent = MapSet.new(acc.sent, fn text -> text |> String.split(" ", parts: 2) |> hd() end)

    messages =
      for {name, message} <- Enum.sort_by(p.messages, &elem(&1, 1).line),
          message.decision == nil,
          not MapSet.member?(sent, Atom.to_string(name)) do
        Finding.warning(:unused_message, "#{name} is never sent", p.source, message.line)
      end

    rules ++ states ++ messages
  end
end
