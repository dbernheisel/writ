if Code.ensure_loaded?(Lynx.Case) do
  defmodule Writ.Law.Check do
    @moduledoc false

    # Compares what a server did in one step with its protocol, inside a law.
    #
    # Lynx translates this code to Lean. So it is plain recursion over literals: Enum, for, and
    # the modules that Writ uses elsewhere would bring in much more than they do.
    #
    # `steps` are the server's transitions, as {state, kind, pattern, name, runs}. A run is what one
    # transition allows, as {replies, next, path, answers, sends}:
    #
    #   * replies   patterns of the reply, and :later when it may come later
    #   * next      the state, or :stopped
    #   * path      the replies to the server's own calls, as [{call, reply}]
    #   * answers   replies to waiting callers, as [{kind of call, patterns}]
    #   * sends     what each other process gets, as [{process, [alternatives]}]

    use Lynx.Collector

    @doc "The transitions for a message, as `{name, runs}`, or `:none` when it isn't the protocol's."
    def step([], _state, _kind, _message), do: :none

    def step([{state, kind, pattern, name, runs} | steps], state, kind, message) do
      if matches?(pattern, message),
        do: {name, runs},
        else: step(steps, state, kind, message)
    end

    def step([_ | steps], state, kind, message), do: step(steps, state, kind, message)

    @doc "The runs that lead to a state, along a path, with a reply that they allow."
    def allowed([], _next, _path, _reply), do: []

    def allowed([{replies, next, path, _, _} = run | runs], next, path, reply) do
      if reply?(reply, replies),
        do: [run | allowed(runs, next, path, reply)],
        else: allowed(runs, next, path, reply)
    end

    def allowed([_ | runs], next, path, reply), do: allowed(runs, next, path, reply)

    # Whether a reply that comes later was allowed is known once the answers are.
    defp reply?(:none, _replies), do: true
    defp reply?({:reply, reply}, replies), do: any?(replies, reply)

    @doc "What a process gets in each run, and whether it gets anything in one."
    def sends([], _process), do: {[], false}

    def sends([{_, _, _, _, sends} | runs], process) do
      {rest, any?} = sends(runs, process)
      own = find(sends, process)
      {[own | rest], any? or own != []}
    end

    @doc "Whether the messages that a process got are those of one of the runs."
    def got?([], _seen), do: false
    def got?([expected | runs], seen), do: fits?(expected, seen) or got?(runs, seen)

    # Each send of a run is a list of alternatives, of which :nothing is one. Lean's kernel can't
    # evaluate functions that call each other, so each of these only calls itself.
    defp fits?([], seen), do: seen == []

    defp fits?([alternatives | expected], seen) do
      case without(seen, alternatives) do
        {:ok, seen} -> fits?(expected, seen)
        :error -> nothing?(alternatives) and fits?(expected, seen)
      end
    end

    defp without([], _alternatives), do: :error

    defp without([message | seen], alternatives) do
      if sent?(alternatives, message) do
        {:ok, seen}
      else
        case without(seen, alternatives) do
          {:ok, seen} -> {:ok, [message | seen]}
          :error -> :error
        end
      end
    end

    defp nothing?([]), do: false
    defp nothing?([:nothing | _]), do: true
    defp nothing?([_ | alternatives]), do: nothing?(alternatives)

    defp sent?([], _message), do: false

    defp sent?([{kind, pattern} | rest], {kind, message}),
      do: matches?(pattern, message) or sent?(rest, {kind, message})

    defp sent?([_ | rest], message), do: sent?(rest, message)

    ## Answers to calls, which only the server's history shows

    # The history is {what this step answered, the callers still waiting}.
    @impl true
    def init(_), do: {[], []}

    @impl true
    # The server under a law stopped. Whoever was waiting sees that, and nobody else does.
    def collect({:reply, from, :writ_exit}, {answers, waiting}) do
      case take(waiting, from) do
        {:ok, _message, waiting} -> {answers, waiting}
        :error -> {answers, waiting}
      end
    end

    def collect({:reply, from, reply}, {answers, waiting}) do
      case take(waiting, from) do
        {:ok, message, waiting} -> {[{message, reply} | answers], waiting}
        :error -> {[:stray | answers], waiting}
      end
    end

    def collect({:noreply_call, {:writ_boot, _}, _from}, {_, waiting}), do: {[], waiting}

    def collect({:noreply_call, message, from}, {_, waiting}),
      do: {[], [{from, {:own, message}} | settled(waiting)]}

    def collect({:call, _, _, _}, {_, waiting}), do: {[], settled(waiting)}
    def collect({:cast, _, _}, {_, waiting}), do: {[], settled(waiting)}
    def collect({:info, _, _}, {_, waiting}), do: {[], settled(waiting)}
    def collect({:timer, _}, {_, waiting}), do: {[], settled(waiting)}
    def collect(_event, history), do: history

    defp settled([]), do: []

    defp settled([{from, {_, message}} | waiting]),
      do: [{from, {:before, message}} | settled(waiting)]

    defp take([], _from), do: :error
    defp take([{from, message} | waiting], from), do: {:ok, message, waiting}

    defp take([first | waiting], from) do
      with {:ok, message, waiting} <- take(waiting, from), do: {:ok, message, [first | waiting]}
    end

    @doc "Whether the answers in a history are those of one of the runs left by the step."
    def answered?({:up, _state, runs, _data}, {answers, waiting}) when is_list(runs),
      do: answered?(runs, answers, waiting)

    def answered?({:stopped, runs}, {answers, waiting}) when is_list(runs),
      do: answered?(runs, answers, waiting)

    def answered?(_server, _history), do: true

    defp answered?([], _answers, _waiting), do: false

    defp answered?([{replies, _, _, allowed, _} | runs], answers, waiting) do
      (given?(answers, replies, allowed) and left?(waiting, replies, allowed)) or
        answered?(runs, answers, waiting)
    end

    defp given?([], _replies, _allowed), do: true
    defp given?([:stray | _], _replies, _allowed), do: false

    defp given?([{{:own, _}, reply} | answers], replies, allowed),
      do: any?(replies, reply) and given?(answers, replies, allowed)

    defp given?([{{:before, message}, reply} | answers], replies, allowed),
      do: any?(answers_to(allowed, message), reply) and given?(answers, replies, allowed)

    # Everyone that a run answers has to have had an answer.
    defp left?([], _replies, _allowed), do: true

    defp left?([{_, {:own, _}} | waiting], replies, allowed),
      do: later?(replies) and left?(waiting, replies, allowed)

    defp left?([{_, {:before, message}} | waiting], replies, allowed),
      do: answers_to(allowed, message) == [] and left?(waiting, replies, allowed)

    defp later?([]), do: false
    defp later?([:later | _]), do: true
    defp later?([_ | replies]), do: later?(replies)

    defp answers_to([], _message), do: []

    defp answers_to([{pattern, replies} | allowed], message),
      do: if(matches?(pattern, message), do: replies, else: answers_to(allowed, message))

    ## The state that the server's data stands for

    @doc "The first state whose cells the data fits, or `:none`."
    def state([], _data), do: :none

    def state([{state, cells} | rows], data),
      do: if(cells?(cells, data), do: state, else: state(rows, data))

    defp cells?([], _data), do: true

    defp cells?([{path, cell} | cells], data),
      do: cell?(cell, at(data, path)) and cells?(cells, data)

    defp cell?(:set, {:ok, value}), do: value != nil
    defp cell?(cell, {:ok, value}), do: matches?(cell, value)
    defp cell?(_cell, :missing), do: false

    defp at(data, []), do: {:ok, data}

    defp at(data, [key | path]) do
      case data do
        %{^key => value} -> at(value, path)
        _ -> :missing
      end
    end

    ## Patterns

    @doc """
    A pattern of `Writ.Protocol.Pattern` as a list, with a tuple's items or a map's fields after it. Matching then
    is one function that takes an item off the list at each step, which Lean's kernel can evaluate.
    """
    def flat({:tuple, items}), do: [{:tuple, length(items)} | Enum.flat_map(items, &flat/1)]

    def flat({:map, fields}) do
      {keys, items} = Enum.unzip(fields)
      [{:map, keys} | Enum.flat_map(items, &flat/1)]
    end

    def flat(pattern), do: [pattern]

    def any?([], _value), do: false
    def any?([:later | patterns], value), do: any?(patterns, value)
    def any?([pattern | patterns], value), do: matches?(pattern, value) or any?(patterns, value)

    @doc "Whether a value fits a flat pattern."
    def matches?(pattern, value), do: all?(pattern, [value])

    defp all?([], _values), do: true

    defp all?([{:tuple, size} | patterns], [value | values]) do
      is_tuple(value) and tuple_size(value) == size and
        all?(patterns, Tuple.to_list(value) ++ values)
    end

    defp all?([{:map, keys} | patterns], [value | values]) do
      case is_map(value) and fields(keys, value) do
        false -> false
        fields -> all?(patterns, fields ++ values)
      end
    end

    defp all?([pattern | patterns], [value | values]),
      do: one?(pattern, value) and all?(patterns, values)

    defp one?(:any, _value), do: true
    defp one?({:is, expected}, value), do: value === expected
    defp one?(:map, value), do: is_map(value)
    defp one?(:ref, value), do: is_reference(value) or is_pid(value)
    defp one?({:tag, name}, value) when is_atom(value), do: value === name

    defp one?({:tag, name}, value) when is_tuple(value) and tuple_size(value) > 0,
      do: elem(value, 0) === name

    defp one?({:tag, _}, _value), do: false
    defp one?({:type, :pid}, value), do: is_pid(value)
    defp one?({:type, :reference}, value), do: is_reference(value)
    defp one?({:type, :boolean}, value), do: is_boolean(value)
    defp one?({:type, :integer}, value), do: is_integer(value)
    defp one?({:type, :float}, value), do: is_float(value)
    defp one?({:type, :number}, value), do: is_number(value)
    defp one?({:type, :string}, value), do: is_binary(value)
    defp one?({:type, :atom}, value), do: is_atom(value)
    defp one?({:type, :list}, value), do: is_list(value)
    defp one?({:type, :map}, value), do: is_map(value)

    # The values of the keys, or false without one of them.
    defp fields([], _map), do: []

    defp fields([key | keys], map) do
      case map do
        %{^key => value} ->
          case fields(keys, map) do
            false -> false
            values -> [value | values]
          end

        _ ->
          false
      end
    end

    def find([], _key), do: []
    def find([{key, value} | _], key), do: value
    def find([_ | list], key), do: find(list, key)
  end
end
