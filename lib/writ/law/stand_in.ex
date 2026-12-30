if Code.ensure_loaded?(Lynx.Case) do
  defmodule Writ.Law.StandIn do
    @moduledoc false

    # A process of the protocol other than the server under a law. It does whatever its own
    # transitions allow, and a law follows every choice.
    #
    # `rules` are its transitions, as {states, trigger, actions}. A trigger is one of
    #
    #   :spontaneous, {:receive, name, kind, pattern}, {:reply, call, [{reply, pattern} | :exit]},
    #   {:finish, task, results}, {:crash, task}
    #
    # and an action one of
    #
    #   {:send, process, [{name, kind} | :nothing]}, {:call, process, name}, {:reply, replies},
    #   {:answer, call, replies}, {:start, task, results}, {:next, [state | :stopped]}

    alias Writ.Law.Check

    def new(name, spec, value) do
      %{
        name: name,
        server: spec.server,
        init: spec.init,
        rules: spec.rules,
        finished: spec.finished,
        state: spec.initial,
        value: value,
        # How many more turns a client takes.
        turns: spec.turns,
        pids: %{},
        # What the server under the law sent since it last said what to expect.
        seen: [],
        # Callers without an answer, as [{call, from, whether it is the server}].
        waiting: [],
        # Messages that no transition takes in this state, for a client to come back to.
        kept: [],
        ended?: false
      }
    end

    ## A server, as the callbacks of a GenServer

    def call({:writ_boot, pids}, _from, s), do: {:reply, :ok, %{s | pids: pids}}
    def call({:writ_from, message}, from, s), do: called(message, from, false, s)
    def call(message, from, s), do: called(message, from, true, s)

    defp called(message, from, server?, s) do
      case taking(s.rules, s.state, :call, message) do
        [] ->
          exit({:writ_unexpected, s.name, s.state, message})

        rules ->
          {{:receive, call, _, _}, actions} = pick(rules)
          s = act(actions, %{s | waiting: s.waiting ++ [{call, from, server?}]}, call)
          {:noreply, s}
      end
    end

    def got(_kind, {:writ_expect, sends}, s), do: {:noreply, expect(sends, s)}

    def got(_kind, {:writ_task, task, results}, s),
      do: {:noreply, take(finishing(s.rules, s.state, task, pick(results)), s)}

    def got(_kind, {_, :writ_exit}, s), do: {:noreply, s}
    def got(_kind, {:writ_from, kind, message}, s), do: {:noreply, took(kind, message, s)}
    def got(kind, message, s), do: {:noreply, took(kind, message, saw(kind, message, s))}

    defp took(kind, message, s), do: take(taking(s.rules, s.state, kind, message), s)

    defp take([], s), do: s

    defp take(rules, s) do
      {_, actions} = pick(rules)
      act(actions, s, nil)
    end

    defp saw(kind, message, s), do: %{s | seen: s.seen ++ [{kind, message}]}

    defp expect(sends, s) do
      if not Check.got?(sends, s.seen), do: exit({:writ_not_expected, s.name, s.seen})
      %{s | seen: []}
    end

    ## A client, as the callbacks of a Lynx.Client

    def join(s, pids) do
      server = Map.fetch!(pids, s.server)
      pids = GenServer.call(server, {:writ_boot, {s.name, self(), pids}}, :infinity)
      %{s | pids: pids}
    end

    # After its last turn it has one more, only to hear whether it should have got what it did.
    def turn(%{turns: 0} = s), do: {:ok, inbox(s, 0)}

    def turn(s) do
      s = inbox(%{s | turns: s.turns - 1}, 0)

      case {kept(s.kept, [], s), starting(s.rules, s.state)} do
        {{message, kept}, []} ->
          {:ok, handle(message, %{s | kept: kept})}

        {{message, kept}, rules} ->
          case Lynx.Client.choose([:take, :start]) do
            :take -> {:ok, handle(message, %{s | kept: kept})}
            :start -> go(pick(rules), s)
          end

        {:none, [_ | _] = rules} ->
          go(pick(rules), s)

        {:none, []} ->
          # Before it ends, it waits to hear whether it should have got what it did.
          if takes?(s.rules, s.state) or s.seen != [],
            do: {:ok, inbox(s, :infinity)},
            else: {:stop, :normal, %{s | ended?: true}}
      end
    end

    defp go({_, [{:exit, name} | _]}, s) do
      reason =
        case s.value.(name, s.pids) do
          {:DOWN, _, _, _, reason} -> reason
          {:EXIT, _, reason} -> reason
        end

      {:stop, reason, s}
    end

    defp go({_, actions}, s), do: {:ok, act(actions, s, nil)}

    defp handle({kind, message}, s), do: took(kind, message, s)

    # Reads what has arrived. With :infinity it waits for a message that isn't only about others.
    defp inbox(s, wait) do
      receive do
        {:writ_expect, sends} ->
          inbox(expect(sends, s), if(takes?(s.rules, s.state), do: wait, else: 0))

        # The server stopped, but this had its answer already.
        {_, :writ_exit} ->
          inbox(s, wait)

        {:writ_from, kind, message} ->
          inbox(keep({kind, message}, s), 0)

        {:"$gen_cast", {:writ_from, kind, message}} ->
          inbox(keep({kind, message}, s), 0)

        {:"$gen_cast", message} ->
          inbox(keep({:cast, message}, saw(:cast, message, s)), 0)

        message ->
          inbox(keep({:info, message}, saw(:info, message, s)), 0)
      after
        wait -> s
      end
    end

    defp keep(message, s), do: %{s | kept: s.kept ++ [message]}

    # The first message that this state takes.
    defp kept([], _before, _s), do: :none

    defp kept([{kind, message} | rest], before, s) do
      if taking(s.rules, s.state, kind, message) == [],
        do: kept(rest, before ++ [{kind, message}], s),
        else: {{kind, message}, before ++ rest}
    end

    ## Transitions

    defp taking([], _state, _kind, _message), do: []

    defp taking(
           [{states, {:receive, _, kind, pattern} = trigger, actions} | rules],
           state,
           kind,
           message
         ) do
      rest = taking(rules, state, kind, message)

      if in?(states, state) and Check.matches?(pattern, message),
        do: [{trigger, actions} | rest],
        else: rest
    end

    defp taking([_ | rules], state, kind, message), do: taking(rules, state, kind, message)

    defp starting([], _state), do: []

    defp starting([{states, :spontaneous, actions} | rules], state) do
      rest = starting(rules, state)
      if in?(states, state), do: [{:spontaneous, actions} | rest], else: rest
    end

    defp starting([_ | rules], state), do: starting(rules, state)

    defp takes?([], _state), do: false

    defp takes?([{states, {:receive, _, _, _}, _} | rules], state),
      do: in?(states, state) or takes?(rules, state)

    defp takes?([_ | rules], state), do: takes?(rules, state)

    defp finishing([], _state, _task, _result), do: []

    defp finishing(
           [{states, {:finish, task, results} = trigger, actions} | rules],
           state,
           task,
           result
         ) do
      rest = finishing(rules, state, task, result)

      if in?(states, state) and in?(results, result),
        do: [{trigger, actions} | rest],
        else: rest
    end

    defp finishing(
           [{states, {:crash, task} = trigger, actions} | rules],
           state,
           task,
           :writ_crash
         ) do
      rest = finishing(rules, state, task, :writ_crash)
      if in?(states, state), do: [{trigger, actions} | rest], else: rest
    end

    defp finishing([_ | rules], state, task, result), do: finishing(rules, state, task, result)

    defp replying([], _state, _call, _reply), do: []

    defp replying(
           [{states, {:reply, call, replies} = trigger, actions} | rules],
           state,
           call,
           reply
         ) do
      rest = replying(rules, state, call, reply)

      if in?(states, state) and reply?(replies, reply),
        do: [{trigger, actions} | rest],
        else: rest
    end

    defp replying([_ | rules], state, call, reply), do: replying(rules, state, call, reply)

    defp reply?([], _reply), do: false
    defp reply?([:exit | _], :writ_exit), do: true
    defp reply?([{name, _} | _], {:writ_reply, name}), do: true

    defp reply?([{_, pattern} | replies], reply) when reply != :writ_exit,
      do: Check.matches?(pattern, reply) or reply?(replies, reply)

    defp reply?([_ | replies], reply), do: reply?(replies, reply)

    ## Actions

    # `call` is the call that is being handled, if any.
    defp act([], s, _call), do: s

    defp act([{:send, to, names} | actions], s, call) do
      case pick(names) do
        :nothing -> :ok
        {name, kind} -> deliver(to, kind, s.value.(name, s.pids), s)
      end

      act(actions, s, call)
    end

    defp act([{:reply, replies} | actions], s, call) do
      case pick(replies) do
        :later -> act(actions, s, call)
        reply -> act(actions, %{s | waiting: last(s.waiting, reply, s)}, call)
      end
    end

    defp act([{:answer, call, replies} | actions], s, own),
      do: act(actions, %{s | waiting: every(s.waiting, call, replies, s)}, own)

    defp act([{:start, task, results} | actions], s, call) do
      send(self(), {:writ_task, task, results})
      act(actions, s, call)
    end

    defp act([{:next, states} | actions], s, call),
      do: act(actions, %{s | state: pick(states)}, call)

    # A call comes last. The transition on its reply is part of the same step.
    defp act([{:call, to, name}], s, call) do
      reply = ask(to, name, s)

      case replying(s.rules, s.state, name, reply) do
        [] -> exit({:writ_unexpected_reply, s.name, name, reply})
        rules -> act(elem(pick(rules), 1), s, call)
      end
    end

    defp ask(to, name, s) do
      pid = Map.fetch!(s.pids, to)

      cond do
        name == s.init -> GenServer.call(pid, :writ_start, :infinity)
        to == s.server -> GenServer.call(pid, s.value.(name, s.pids), :infinity)
        true -> GenServer.call(pid, {:writ_from, s.value.(name, s.pids)}, :infinity)
      end
    end

    defp deliver(to, kind, message, s) do
      pid = Map.fetch!(s.pids, to)
      message = if to == s.server, do: message, else: {:writ_from, kind, message}
      if kind == :cast, do: GenServer.cast(pid, message), else: send(pid, message)
    end

    # Answers the caller that came last, which is the one being handled.
    defp last([caller], reply, s) do
      answer(caller, reply, s)
      []
    end

    defp last([caller | callers], reply, s), do: [caller | last(callers, reply, s)]

    defp every([], _call, _replies, _s), do: []

    defp every([{call, _, _} = caller | callers], call, replies, s) do
      answer(caller, pick(replies), s)
      every(callers, call, replies, s)
    end

    defp every([caller | callers], call, replies, s),
      do: [caller | every(callers, call, replies, s)]

    defp answer({call, from, server?}, reply, s) do
      if server?, do: send(Map.fetch!(s.pids, s.server), {:writ_answered, call, reply})
      GenServer.reply(from, s.value.(reply, s.pids))
    end

    defp pick([one]), do: one
    defp pick(several), do: Lynx.Client.choose(several)

    defp in?([], _value), do: false
    defp in?([value | _], value), do: true
    defp in?([_ | values], value), do: in?(values, value)

    ## The end of a run

    @doc "Whether no stand-in for a server got more than it should have."
    def quiet?([]), do: true
    def quiet?([%{state: %{seen: seen}} | servers]), do: seen == [] and quiet?(servers)

    @doc "Whether the clients that have nothing left to do are finished."
    # One that ran out of turns can be anywhere.
    def finished?([]), do: true

    def finished?([%{state: %{ended?: ended?, state: state, finished: finished}} | clients]),
      do: done?(ended?, finished, state) and finished?(clients)

    defp done?(false, _finished, _state), do: true
    defp done?(true, :any, _state), do: true
    defp done?(true, finished, state), do: in?(finished, state)
  end
end
