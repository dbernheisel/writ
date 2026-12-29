defmodule Writ.Protocol.Steps do
  @moduledoc false

  # What a protocol says one server does: for each state and each thing that can
  # happen in it, the transitions that follow. Both the comparison with the code
  # and the generated tests start from these.

  alias Writ.Protocol

  @doc """
  The states a server can be in, without those that come before it exists: the ones
  that the `init` message arrives in.
  """
  def started(p, process, init), do: p.processes[process].states -- unstarted(p, process, init)

  defp unstarted(p, process, init) do
    for %{process: ^process, trigger: {:receive, message}, states: states} <- p.rules,
        init != nil and message == init,
        state <- states,
        do: state
  end

  @doc """
  The transitions for each `{state, trigger}`, in the protocol's order. Transitions on
  the reply to a call belong to the step that made the call. With `by_state?` false, all
  states count as one, `:any`.
  """
  def groups(%Protocol{} = p, process, init, by_state? \\ true) do
    unstarted = unstarted(p, process, init)

    for %{process: ^process} = rule <- p.rules,
        not match?({:reply, _, _}, rule.trigger),
        rule.trigger != :spontaneous,
        init == nil or rule.trigger != {:receive, init},
        trigger <- triggers(rule.trigger, p),
        started = rule.states -- unstarted,
        started != [],
        state <- if(by_state?, do: started, else: [:any]) do
      {{state, trigger}, rule}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {_, [rule | _]} -> rule.line end)
  end

  defp triggers({:finish, task, :any}, p),
    do: for(result <- p.tasks[task].results, do: {:finish, task, result})

  defp triggers({:finish, task, results}, _p), do: for(r <- results, do: {:finish, task, r})
  defp triggers(trigger, _p), do: [trigger]

  @doc """
  What a trigger leads to, once for each way that the calls made on the way can be
  answered. A server waits for its call in the same clause, so the transitions on the
  reply belong to that clause too.

  Each run has the `steps` it took, the `path` of `{call, reply}` that it depends on, and
  the `state` it ends in. It is `looped?` when the protocol repeats the call.
  """
  def runs(%Protocol{} = p, process, rules, state) do
    for rule <- rules,
        start <- if(state == :any, do: rule.states, else: [state]),
        run <- follow(rule, %{state: start, path: [], steps: [], looped?: false}, p, process),
        do: run
  end

  defp follow(rule, run, p, process) do
    if Enum.any?(run.steps, &(&1.id == rule.id)) do
      [%{run | looped?: true}]
    else
      call = Enum.find(rule.actions, &match?({:call, _, _, _}, &1))

      Enum.flat_map(nexts(rule, run.state), fn state ->
        run = %{run | state: state, steps: run.steps ++ [rule]}

        with {:call, _, _, message} <- call,
             do: answered(message, run, p, process),
             else: (nil -> [run])
      end)
    end
  end

  @doc "The states that a transition can lead to from `state`, with `:stopped` for stopping."
  def nexts(rule, state) do
    Enum.find_value(rule.actions, [state], fn
      {:choose, _, choices} -> Enum.map(choices, &next/1)
      action -> with next when next != nil <- next(action), do: [next]
    end)
  end

  defp next({:become, _, next}), do: next
  defp next({:stop, _}), do: :stopped
  defp next(_action), do: nil

  # A reply that no transition handles is reported by Writ.Protocol.check/2.
  defp answered(message, run, p, process) do
    for %{process: ^process} = rule <- p.rules,
        run.state in rule.states,
        {:reply, ^message, replies} <- [rule.trigger],
        reply <- replies,
        next <- follow(rule, %{run | path: run.path ++ [{message, reply}]}, p, process),
        do: next
  end

  @doc "The replies that the call `name` can get in a run that it started."
  # When the reply to a call made on the way settles the answer, `later` only
  # means after that.
  def replies(%{steps: [first | rest]}, name) do
    now =
      Enum.flat_map(first.actions, fn
        {:reply, _, replies} -> replies
        {:answer, _, ^name, replies} -> [:later | replies]
        _ -> []
      end)

    case for(
           %{actions: actions} <- rest,
           {:answer, _, ^name, replies} <- actions,
           r <- replies,
           do: r
         ) do
      [] -> now
      then -> (now -- [:later]) ++ then
    end
  end

  def describe({:receive, message}), do: "#{message}"
  def describe({:finish, task, result}), do: "#{task} finishing with #{result}"
  def describe({:crash, task}), do: "#{task} crashing"
end
