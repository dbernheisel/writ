if Code.ensure_loaded?(Lynx.Case) do
  defmodule Writ.Law.Server do
    @moduledoc false

    # What the process around the server under a law does. It starts the server once every
    # process is known, passes each message on, and compares what the server did with the
    # protocol. Then it tells each stand-in what the server should have sent it. Writ.LynxCase generates
    # the module that calls the server, since Lynx follows calls by name.
    #
    # The process is {:booting, pids, callers}, {:unstarted, pids},
    # {:up, state, runs, {pids, callers, data}}, or {:stopped, runs}. A server that stops would end the law, so this only acts as if it had.

    alias Writ.Law.Check

    @doc "Waits until each of the clients has said who it is."
    def boot({name, pid, others}, from, {:booting, pids, callers}, clients) do
      pids = Map.put(Map.merge(others, pids), name, pid)
      callers = [from | callers]

      if length(callers) == clients,
        do: {:ready, Map.put(pids, :writ_server, self()), callers},
        else: {:wait, {:booting, pids, callers}}
    end

    def introduce([], _pids), do: :ok

    def introduce([name | names], pids) do
      :ok = GenServer.call(Map.fetch!(pids, name), {:writ_boot, pids}, :infinity)
      introduce(names, pids)
    end

    def answer([], _reply), do: :ok

    def answer([from | callers], reply) do
      GenServer.reply(from, reply)
      answer(callers, reply)
    end

    @doc "The process once the server's init has returned."
    def started({:ok, data}, pids, spec), do: up(data, pids, spec)
    def started(_other, _pids, _spec), do: exit(:writ_not_started)

    defp up(data, pids, spec) do
      state = Check.state(spec.states, data)
      show({:writ_state, state})
      if state != spec.initial, do: exit({:writ_wrong_start, state})
      {:up, state, :any, {pids, [], data}}
    end

    @doc "What the process returns for what the server's callback did."
    def step(did, kind, message, from, {:up, before, _, {pids, callers, _}}, spec) do
      {reply, now, data} = did(did, spec)
      callers = if from == nil or reply != :none, do: callers, else: [from | callers]
      path = calls([])
      show({:writ_state, now})

      runs =
        case Check.step(spec.steps, before, kind, message) do
          :none ->
            if now != before or reply != :none, do: exit({:writ_unknown, before, now})
            :any

          {name, runs} ->
            case Check.allowed(runs, now, path, reply) do
              [] -> exit({:writ_wrong, name, before, now, reply})
              runs -> runs
            end
        end

      expect(spec.others, runs, pids)

      # Whoever still waits for a server that stopped sees it exit.
      if now == :stopped, do: answer(callers, :writ_exit)

      process =
        if now == :stopped, do: {:stopped, runs}, else: {:up, now, runs, {pids, callers, data}}

      case reply do
        {:reply, reply} -> {:reply, reply, process}
        :none -> {:noreply, process}
      end
    end

    # Lean's kernel can't evaluate a function that calls itself on something it just made, so
    # each return has a clause.
    defp did({:reply, reply, data}, spec), do: replied_with(reply, data, spec)

    defp did({:reply, reply, data, more}, spec) when more in [:hibernate, :infinity],
      do: replied_with(reply, data, spec)

    defp did({:noreply, data}, spec), do: {:none, Check.state(spec.states, data), data}

    defp did({:noreply, data, more}, spec) when more in [:hibernate, :infinity],
      do: {:none, Check.state(spec.states, data), data}

    defp did({:stop, _reason, reply, data}, _spec), do: {{:reply, reply}, :stopped, data}
    defp did({:stop, _reason, data}, _spec), do: {:none, :stopped, data}
    defp did(_other, _spec), do: exit(:writ_unsupported_return)

    defp replied_with(reply, data, spec),
      do: {{:reply, reply}, Check.state(spec.states, data), data}

    @doc "The return of a callback that replies and then goes on to another."
    def replied(reply, {:noreply, data}), do: {:reply, reply, data}
    def replied(reply, {:stop, reason, data}), do: {:stop, reason, reply, data}

    # A stand-in says how it answered the server's call before it does.
    defp calls(path) do
      receive do
        {:writ_answered, call, reply} -> calls(path ++ [{call, reply}])
      after
        0 -> path
      end
    end

    defp expect([], _runs, _pids), do: :ok
    defp expect(_others, :any, _pids), do: :ok

    defp expect([name | others], runs, pids) do
      {sends, any?} = Check.sends(runs, name)
      if any?, do: send(Map.fetch!(pids, name), {:writ_expect, sends})
      expect(others, runs, pids)
    end

    # A choice of one is only there to be seen in the steps that Lynx prints.
    defp show(what), do: Lynx.Client.choose([what])
  end
end
