defmodule Writ.Protocol.Conformance do
  @moduledoc false

  # Compares one server's transitions with the GenServer that implements it.
  #
  # For each state and each thing that can happen in it, Writ.Types.Copy puts
  # the message and the state into a copy of the callback, with each reply that
  # the server's own calls can get. Writ.Types then removes the clauses that
  # can't run and says, for each value that the callback can still return,
  # which reply and which next state it is.
  #
  # So an error here is something that Elixir's type checker ruled out. What it
  # couldn't decide is a warning, or an error with strict: true, when it's
  # about whether the server takes a message, and a note, for Writ.ProtocolCase
  # to test, when it's about what the server then does.

  alias Writ.{Beams, Calls, Types}
  alias Writ.Process.Effects
  alias Writ.Protocol
  alias Writ.Protocol.{Finding, Pattern, Report, States, Steps}
  alias Writ.Types.Copy

  # Messages that arrive because of monitors, links, and the like, which a
  # protocol describes through its tasks or not at all.
  @system [:DOWN, :EXIT, :nodeup, :nodedown, :timeout]
  @down {:tuple, [{:is, :DOWN}, :ref, {:is, :process}, {:type, :pid}, :any]}
  @exit {:tuple, [{:is, :EXIT}, {:type, :pid}, :any]}

  @calls for m <- [GenServer, :gen_server], arity <- [2, 3], do: {m, :call, arity}

  # A message that no code names, which goes the way of any other.
  @other {:is, :"writ other"}

  def run(%Protocol{} = p, process, module, opts) do
    options!(p, process, opts)

    unless Code.ensure_loaded?(module),
      do: raise(ArgumentError, "module #{inspect(module)} is not available")

    definitions =
      Beams.loaded(module) ||
        raise ArgumentError, "#{inspect(module)} has no debug info to read"

    # What is read of the code is kept in the process that reads it.
    task =
      Task.async(fn ->
        calls = Calls.read([Map.put(Beams.stamp(module), :name, module)], %{}, @calls)
        compare(p, process, module, definitions, file(module), leads(calls), opts)
      end)

    Task.await(task, :infinity)
  end

  @doc "The functions that lead to a call to a server, from what Writ.Calls read."
  def leads(calls), do: Calls.leading(calls, @calls)

  # `file` is where findings about the code point. Runs in a process of its own, which keeps what
  # it reads.
  def compare(%Protocol{} = p, process, module, definitions, file, leads, opts) do
    opts = options!(p, process, opts)
    findings = findings(p, process, module, definitions, file, leads, opts)

    findings =
      if opts[:strict], do: Enum.map(findings, &strict/1), else: findings

    findings =
      findings
      |> Enum.uniq_by(&{&1.code, &1.source, &1.line, &1.message})
      |> Enum.sort_by(
        &Enum.find_index([:error, :warning, :note], fn severity -> severity == &1.severity end)
      )

    %Report{protocol: p, findings: findings, states: 0}
  end

  defp findings(p, process, module, definitions, file, leads, opts) do
    Types.with_checker(fn checker ->
      copy =
        Copy.new(module, definitions,
          literals: Pattern.literals(p),
          talks: MapSet.new(@calls),
          leads: leads
        )

      ctx = %{
        p: p,
        process: process,
        module: module,
        file: file,
        table: table(p, process, opts),
        init: opts[:init],
        checker: checker,
        copy: copy,
        struct: Copy.state_struct(module),
        sizes: Copy.sizes(module),
        effects: Effects.of_module(module),
        rules: Enum.filter(p.rules, &(&1.process == process))
      }

      unread_states(ctx) ++
        Enum.flat_map(groups(ctx), &group(&1, ctx)) ++
        undeclared(ctx) ++
        own_messages(ctx) ++
        own_calls(ctx) ++
        sends(ctx) ++ other_sends(ctx, opts[:sends]) ++ tasks(ctx) ++ signals(ctx)
    end)
  end

  # A branch that disagrees next to one that agrees may never run in that state.
  defp strict(%{code: code} = finding) when code in [:wrong_reply, :wrong_state], do: finding
  defp strict(%{severity: :warning} = finding), do: %{finding | severity: :error}
  defp strict(finding), do: finding

  def options!(p, process, opts) do
    opts = Keyword.validate!(opts, state: nil, init: nil, strict: false, sends: :found)

    unless match?(%{kind: :server}, p.processes[process]),
      do: raise(ArgumentError, "#{inspect(process)} is not a server in this protocol")

    unless opts[:init] == nil or match?(%{to: ^process}, p.messages[opts[:init]]),
      do: raise(ArgumentError, "init: #{inspect(opts[:init])} is not a message to #{process}")

    if opts[:state] && p.states[process],
      do: raise(ArgumentError, "the protocol has States of #{process}, so leave out state:")

    opts
  end

  # Which state the server's data stands for: the protocol's own table, or one
  # made from the field that holds the state's name.
  def table(p, process, opts) do
    started = Steps.started(p, process, opts[:init])

    cond do
      p.states[process] ->
        p.states[process]

      field = opts[:state] ->
        States.new(
          process,
          [if(field == :self, do: [], else: [field])],
          Enum.map(started, &{&1, [{:is, &1}], nil}),
          nil
        )

      match?([_], started) ->
        States.single(process, hd(started))

      true ->
        nil
    end
  end

  defp file(module) do
    case module.module_info(:compile)[:source] do
      nil -> inspect(module)
      source -> source |> List.to_string() |> Path.relative_to_cwd()
    end
  end

  defp unread_states(%{table: nil} = ctx) do
    [
      Finding.warning(
        :unread,
        "states weren't compared; add States of #{ctx.process} to the protocol, or pass state: with the field that holds its name",
        ctx.file
      )
    ]
  end

  defp unread_states(_ctx), do: []

  ## One trigger in one state

  # Without a table of states, a trigger's transitions in every state are taken
  # together.
  defp groups(ctx), do: Steps.groups(ctx.p, ctx.process, ctx.init, ctx.table != nil)

  defp group({{state, trigger}, rules}, ctx) do
    acts? = Enum.any?(rules, &(&1.actions != []))
    what = "#{Steps.describe(trigger)}#{in_state(state)}"
    combinations = combinations(state, ctx)
    taken = Enum.map(combinations, &{&1, take(&1, trigger, acts?, ctx)})
    takes = Enum.map(taken, fn {_, {how, _}} -> how end)

    cond do
      # Reported once, by tasks/1.
      match?({:crash, _}, trigger) and :no in takes and crash_exits?(ctx) ->
        []

      Enum.all?(takes, &(&1 in [:no, :gap, :catch_all, :passed_on, :unread])) ->
        taken |> Enum.map(&untaken(elem(&1, 1), what, "", hd(rules).line, ctx)) |> Enum.uniq()

      true ->
        for({combination, {how, _} = took} <- taken, how != :yes) do
          untaken(took, what, with_data(combination, taken, ctx), hd(rules).line, ctx)
        end ++
          (ctx.p
           |> Steps.runs(ctx.process, rules, state)
           |> Enum.group_by(& &1.path)
           |> Enum.sort()
           |> Enum.flat_map(fn {path, runs} ->
             combinations =
               for {combination, {how, _}} <- taken,
                   how in [:yes, :maybe, :dead_end],
                   do: combination

             run(path, runs, combinations, state, trigger, what, ctx)
           end)
           |> Enum.uniq())
    end
  end

  # What the server's data can be in a state, or nil when that isn't known.
  defp combinations(:any, _ctx), do: [nil]
  defp combinations(state, ctx), do: States.of(ctx.table, state)

  # Only worth saying when the state has several, and not all are the same.
  defp with_data(_combination, [_], _ctx), do: ""
  defp with_data(combination, _taken, ctx), do: " with #{States.describe(ctx.table, combination)}"

  defp untaken({:no, _}, what, data, line, ctx) do
    text = "#{inspect(ctx.module)} has no clause for #{what}#{data}"
    Finding.error(:missing_clause, text, ctx.p.source, line)
  end

  defp untaken({:gap, at}, what, data, _line, ctx) do
    text = "#{inspect(ctx.module)} has no branch for #{what}#{data}"
    Finding.error(:missing_clause, text, ctx.file, at)
  end

  defp untaken({:catch_all, at}, what, data, _line, ctx) do
    text = "only a catch-all clause handles #{what}#{data}, though the protocol acts on it"
    Finding.error(:catch_all, text, ctx.file, at)
  end

  defp untaken({:passed_on, at}, what, data, _line, ctx) do
    text =
      "couldn't read whether #{inspect(ctx.module)} handles #{what}#{data}: this clause takes any message " <>
        "and passes it on; match it here or in a function of this module"

    Finding.warning(:uncovered, text, ctx.file, at)
  end

  defp untaken({:maybe, at}, what, data, _line, ctx) do
    text =
      "#{inspect(ctx.module)} may have no clause for #{what}#{data}: this one can take it, but Elixir's " <>
        "type checker can't tell that it always does; add a clause for the rest"

    Finding.warning(:uncovered, text, ctx.file, at)
  end

  defp untaken({:dead_end, at}, what, data, _line, ctx) do
    text =
      "#{inspect(ctx.module)} calls code that has no branch for #{what}#{data}, and Elixir's type " <>
        "checker can't tell whether it runs; add one"

    Finding.warning(:uncovered, text, ctx.file, at)
  end

  defp untaken({:unread, at}, what, _data, _line, ctx) do
    text = "Elixir's type checker couldn't read how #{inspect(ctx.module)} handles #{what}"
    Finding.warning(:unread, text, ctx.file, at)
  end

  ## Putting a message and a state into the code

  # Whether a clause takes what happens, with the line to look at:
  #
  #   * :yes, or :maybe when that depends on what isn't known
  #   * :no without a clause, or :gap when a clause has no branch for it
  #   * :catch_all when what the protocol acts on goes the way of any message
  #   * :passed_on when that way leads to other code
  #   * :dead_end when code that may run has no branch for it
  defp take(combination, trigger, acts?, ctx) do
    with {:ok, %{} = probe} <- probe(combination, pattern(trigger, ctx), trigger, nil, ctx),
         {:ok, other} <- probe(combination, @other, trigger, nil, ctx) do
      anyway = ways(other)
      own = ways(probe) -- anyway
      # The cases that some message gets no further in than this one does.
      open = Enum.find_value(probe.clauses, &open(&1, probe, other, anyway, acts?))
      top = Map.get(probe.clauses, probe.top, [])
      line = line(top)

      cond do
        Enum.all?(top, &gap?/1) ->
          {:no, nil}

        probe.returns == [] and
            Enum.any?(Map.values(probe.clauses), fn c -> Enum.any?(c, &gap?/1) end) ->
          {:gap, line}

        own == [] and acts? and passed_on?(probe) ->
          {:passed_on, line}

        own == [] and acts? ->
          {:catch_all, line}

        # Without the states, every condition on one is open.
        open != nil and ctx.table != nil ->
          {:maybe, open}

        at = dead_end(probe, combination, trigger, ctx) ->
          {:dead_end, at}

        true ->
          {:yes, line}
      end
    else
      {:ok, nil} -> {:no, nil}
      :error -> {:unread, nil}
    end
  end

  # A case that takes other messages but not this one, such as in a function that another one is
  # given. What the state rules out is no concern of the message.
  defp dead_end(%{dead_ends: []}, _combination, _trigger, _ctx), do: nil

  # Only one part of the message is left open at a time: with any message at all, a large callback
  # has more functions than a copy opens.
  defp dead_end(probe, combination, trigger, ctx) do
    trigger
    |> pattern(ctx)
    |> Pattern.wider()
    |> Enum.find_value(fn wider ->
      with {:ok, %{clauses: all}} <- probe(combination, wider, trigger, nil, ctx) do
        Enum.find_value(probe.dead_ends, fn {version, line} ->
          if Enum.any?(Map.get(all, version, []), &(not gap?(&1))), do: line
        end)
      else
        _ -> nil
      end
    end)
  end

  defp line(clauses), do: Enum.find_value(clauses, &elem(&1, 2))
  defp gap?(clause), do: elem(clause, 0) == :gap
  defp ways(nil), do: []

  defp ways(probe),
    do: for({_, clauses} <- probe.clauses, {id, _, _} <- clauses, id != :gap, do: id)

  # A case on the message where it can also get past the clauses for it.
  defp open({version, clauses}, probe, other, anyway, acts?) do
    {rest, own} = Enum.split_with(clauses, fn {id, _, _} -> id == :gap or id in anyway end)
    on_message? = version == probe.top or (own != [] and is_map_key(other.clauses, version))

    past? = Enum.any?(rest, &gap?/1) or (acts? and own != [] and rest != [])

    if on_message? and past?, do: line(own ++ rest)
  end

  # The value is what some other function makes of it.
  defp passed_on?(probe) do
    Enum.any?(probe.returns, fn
      %{ast: {{:., _, [module, _]}, _, [_ | _]}} -> is_atom(module)
      _ -> false
    end)
  end

  # Runs the callback for a trigger with values of a pattern. `path` holds the replies that the
  # server's calls get, or is nil when they can be anything. Gives nil without such a callback.
  defp probe(combination, pattern, trigger, path, ctx) do
    key = {:writ_probe, combination, pattern, callback(trigger, ctx), task?(trigger), path}

    with nil <- Process.get(key) do
      probe = new_probe(combination, pattern, trigger, path, ctx)
      Process.put(key, probe)
      probe
    end
  end

  defp new_probe(combination, pattern, trigger, path, ctx) do
    name = :"handle_#{callback(trigger, ctx)}"
    # The reference that a task's message carries is the one that the server holds.
    copy = %{
      ctx.copy
      | call: fn call, _ -> answer(call, path || [], ctx) end,
        same?: task?(trigger)
    }

    message = Pattern.value(pattern, copy, ctx.sizes)

    held = if copy.same?, do: Copy.held(ctx.module, {name, 2}), else: []

    more =
      for({path, value} <- [{[:__struct__], ctx.struct}], value != nil, do: {path, value}) ++
        for path <- held, do: {path, Types.value(:reference)}

    state = States.value(ctx.table, combination || %{}, more, copy)

    args =
      if name == :handle_call,
        do: [message, {Types.value(:pid), Types.unknown()}, state],
        else: [message, state]

    if defined?(name, length(args), ctx) do
      {copy, {:case, meta, _} = ast} = Copy.enter(copy, name, args)

      with {:ok, ast, _, _} <- Types.settle(ast, ctx.checker, Copy.expand(copy)),
           {asked, returns} = Copy.returns(ast, &questions(&1, &2, copy, ctx)),
           {:ok, _, answers, _} <- Types.settle(asked, ctx.checker) do
        returns =
          for %{index: index} = value <- returns,
              answers[{index, :result}] in [:yes, :maybe] do
            value
            |> Map.put(:effects, Effects.of(value.ran, ctx.module))
            |> Map.put(:always, Effects.of(always(value.ran), ctx.module))
            |> Map.put(:answers, for({{^index, asked}, answer} <- answers, do: {asked, answer}))
          end

        {:ok,
         %{
           top: meta[:version],
           clauses: Copy.clauses(ast),
           within: Copy.within(ast),
           returns: returns,
           dead_ends: Copy.dead_ends(ast)
         }}
      end
    else
      {:ok, nil}
    end
  end

  # What runs whichever way the cases next to the returned value go.
  defp always(ran) do
    Macro.prewalk(ran, fn
      {:case, _, [subject, [do: [_, _ | _]]]} -> subject
      {:fn, _, _} -> nil
      ast -> ast
    end)
  end

  # `use GenServer` defines the callbacks that a module leaves out.
  defp defined?(name, arity, ctx) do
    case Copy.definition({ctx.module, name, arity}) do
      {:def, meta, _} -> meta[:context] != GenServer
      _ -> false
    end
  end

  # What a call that the server makes returns.
  defp answer({_, _, [_, message | _]} = call, path, ctx) do
    answers =
      for {call, reply} when reply != :exit <- path,
          {pattern, guard} <- Pattern.matches(ctx.p.messages[call].pattern, ctx.copy),
          do: {pattern, guard, Pattern.value(Protocol.pattern(ctx.p, reply), ctx.copy, ctx.sizes)}

    {:__block__, [writ_did: call],
     [Types.cases(message, answers ++ [{Types.any(), Types.unknown()}])]}
  end

  ## What a callback returns

  @reply [
    reply: [:reply, :given, :_],
    reply: [:reply, :given, :_, :_],
    stop: [:stop, :_, :given, :_]
  ]
  @no_reply [[:noreply, :_], [:noreply, :_, :_], [:stop, :_, :_]]
  @next [
    [:noreply, :given],
    [:noreply, :given, :_],
    [:reply, :_, :given],
    [:reply, :_, :given, :_]
  ]
  @stop [[:stop, :_, :_], [:stop, :_, :_, :_]]

  defp questions(value, index, copy, ctx) do
    replies =
      for {_, %{to: to, replies: replies}} <- ctx.p.messages,
          to == ctx.process,
          r <- replies,
          uniq: true,
          do: r

    questions =
      [
        result: shapes(@next ++ @stop, [{Types.any(), nil}]),
        reply: {:none, shapes(@no_reply, [{Types.any(), nil}])},
        next: {:stopped, shapes(@stop, [{Types.any(), nil}])},
        next: {:"keeps running", shapes(@next, [{Types.any(), nil}])}
      ] ++
        for(
          reply <- replies,
          given = Pattern.matches(Protocol.pattern(ctx.p, reply), copy),
          do: {:reply, {reply, shapes(Keyword.values(@reply), given)}}
        ) ++
        for state <- if(ctx.table, do: ctx.p.processes[ctx.process].states, else: []),
            given = States.matches(ctx.table, state, copy),
            given != [],
            do: {:next, {state, shapes(@next, given)}}

    questions =
      for question <- questions do
        case question do
          {:result, patterns} -> {{index, :result}, patterns}
          {kind, {name, patterns}} -> {{index, {kind, name}}, patterns}
        end
      end

    Types.ask_all(value, questions)
  end

  defp shapes(shapes, given) do
    for shape <- shapes, {pattern, guard} <- given do
      items =
        Enum.map(shape, fn
          :_ -> Types.any()
          :given -> pattern
          name -> name
        end)

      if guard, do: {:guarded, {:{}, [], items}, guard}, else: {:{}, [], items}
    end
  end

  # The one that a value certainly is, or the ones that it can be.
  defp known(value, kind) do
    answers = for {{^kind, name}, answer} <- value.answers, do: {name, answer}
    certain = for {name, :yes} <- answers, do: name
    if certain == [], do: {:some, for({name, :maybe} <- answers, do: name)}, else: {:one, certain}
  end

  ## One way that the calls can be answered

  defp run(path, runs, combinations, state, trigger, what, ctx) do
    what = what <> after_calls(path)
    exit? = Enum.any?(path, &(elem(&1, 1) == :exit))
    pattern = pattern(trigger, ctx)

    probes =
      for combination <- combinations,
          {:ok, %{} = probe} <- [probe(combination, pattern, trigger, path, ctx)] do
        {probe, returned(probe, combination, trigger, path, exit?, ctx)}
      end

    returns = Enum.flat_map(probes, &elem(&1, 1))
    at = for {probe, _} <- probes, line = line(probe.clauses[probe.top]), do: line
    line = List.first(at)

    cond do
      probes == [] ->
        text = "Elixir's type checker couldn't read what #{inspect(ctx.module)} does on #{what}"
        [Finding.note(:unread, text, ctx.file, nil)]

      Enum.any?(runs, & &1.looped?) ->
        text = "couldn't follow #{what}, because the protocol repeats the call"
        [Finding.note(:unread, text, ctx.file, line)]

      returns == [] and exit? and has?(ctx, :catch) ->
        text = "couldn't find which branch handles #{what}"
        [Finding.note(:unread, text, ctx.file, line)]

      Enum.any?(probes, &match?({_, []}, &1)) ->
        text = "#{inspect(ctx.module)} has no branch for #{what}"
        [Finding.error(:missing_branch, text, ctx.file, line)]

      true ->
        by_combination = Enum.map(probes, &elem(&1, 1))

        replies(by_combination, runs, trigger, what, ctx) ++
          answers(returns, runs, trigger, what, ctx) ++
          nexts(by_combination, runs, state, what, ctx) ++
          clause_sends(returns, runs, what, ctx)
    end
  end

  # The values returned on this path. When the protocol makes a call in some runs only, those
  # belong to the branches that visibly make it, if there are any.
  defp returned(probe, combination, trigger, path, exit?, ctx) do
    anyway =
      case probe(combination, @other, trigger, path, ctx) do
        {:ok, other} -> ways(other)
        :error -> []
      end

    returns = Enum.filter(probe.returns, &(&1.caught? == exit?))
    calls = path |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

    # What only a catch-all returns isn't meant for this message.
    returns
    |> prefer(&Enum.any?(&1.under, fn {id, _} -> id not in anyway end))
    |> prefer(&(calls -- made(&1.effects, ctx) == [] and made(&1.always, ctx) -- calls == []))
    |> Enum.map(&Map.put(&1, :line, value_line(&1)))
  end

  defp prefer(values, fun) do
    preferred = Enum.filter(values, fun)
    if preferred == [], do: values, else: preferred
  end

  # The calls of the protocol that the code makes.
  defp made(effects, ctx) do
    sent = sent(effects)

    for {name, %{kind: :call, from: from}} <- ctx.p.messages,
        ctx.process in from,
        sent?(sent, name, ctx),
        uniq: true,
        do: name
  end

  defp value_line(%{ast: ast, under: under}) do
    own = with {_, meta, _} when is_list(meta) <- ast, do: meta[:line], else: (_ -> nil)
    own || Enum.find_value(under, &elem(&1, 1))
  end

  defp after_calls([]), do: ""

  defp after_calls(path),
    do: ", after " <> Enum.map_join(path, " and ", fn {call, reply} -> "#{call} → #{reply}" end)

  defp task?({:receive, _}), do: false
  defp task?(kind) when is_atom(kind), do: false
  defp task?(_trigger), do: true

  defp callback({:receive, message}, ctx), do: ctx.p.messages[message].kind
  defp callback(kind, _ctx) when kind in [:call, :cast, :info], do: kind
  defp callback(_task, _ctx), do: :info

  # What arrives in the server's inbox.
  defp pattern(trigger, ctx), do: pattern_of(ctx.p, trigger)

  def pattern_of(p, {:receive, message}), do: p.messages[message].pattern
  def pattern_of(p, {:finish, _, result}), do: {:tuple, [:ref, Protocol.pattern(p, result)]}
  def pattern_of(_p, {:crash, _}), do: @down

  ## Replies

  defp replies(returns, runs, {:receive, name} = trigger, what, ctx) do
    if callback(trigger, ctx) == :call do
      declared = ctx.p.messages[name].replies
      allowed = Enum.flat_map(runs, &Steps.replies(&1, name))

      given =
        for values <- returns do
          for value <- values, do: {reply(known(value, :reply), value, declared, allowed), value}
        end

      compare(given, allowed, ctx, %{
        code: :wrong_reply,
        undeclared: &"replies #{&1} to #{name}, which the protocol doesn't list",
        does: fn
          :later -> "doesn't answer #{what} straight away"
          reply -> "replies #{reply} to #{what}"
        end,
        allowed: "the protocol says #{Enum.join(Enum.uniq(allowed), " or ")}",
        unread: "couldn't read a reply to #{name}",
        missing: fn
          :later -> "always answers #{what} straight away, though the protocol answers later"
          reply -> "never replies #{reply} to #{what}"
        end
      })
    else
      []
    end
  end

  defp replies(_returns, _runs, _trigger, _what, _ctx), do: []

  # It may have answered this caller with GenServer.reply/2.
  defp reply({:one, [:none]}, value, _declared, _allowed),
    do: if(replies?(value), do: :unknown, else: :later)

  defp reply({how, names}, value, declared, allowed) do
    case {how, Enum.filter(names, &(&1 in declared))} do
      {_, []} -> if :none in names, do: :unknown, else: {:undeclared, describe_reply(value.ast)}
      {:one, names} -> Enum.find(names, hd(names), &(&1 in allowed))
      _ -> :unknown
    end
  end

  defp describe_reply({:{}, _, [:reply, reply | _]}), do: describe_shape(reply)
  defp describe_reply({:{}, _, [:stop, _, reply, _]}), do: describe_shape(reply)
  defp describe_reply(_ast), do: "something"

  defp describe_shape(ast) do
    case Pattern.of(ast) do
      :any -> "something"
      shape -> Pattern.describe(shape)
    end
  end

  defp answers(returns, runs, trigger, what, ctx) do
    for %{steps: [first | _] = steps} <- runs,
        %{line: line, actions: actions} = rule <- steps,
        {:answer, _, message, _} <- actions,
        # This caller can get its reply from the clause itself.
        rule == first or trigger != {:receive, message},
        held?(message, ctx),
        not Enum.any?(returns, &replies?/1) do
      Finding.error(
        :missing_answer,
        "#{ctx.process} should answer the callers waiting on #{message} on #{what} (#{ctx.p.source}:#{line}), " <>
          "but there is no GenServer.reply/2 in the clause that handles it",
        ctx.file,
        handled_at(returns)
      )
    end
  end

  # The clause of the callback that a value comes from.
  defp handled_at([%{under: under} | _]), do: under |> List.last() |> elem(1)

  # Whether a call can be left waiting once the clause that took it is done.
  defp held?(message, ctx) do
    Enum.any?(groups(ctx), fn {{state, trigger}, rules} ->
      trigger == {:receive, message} and
        ctx.p
        |> Steps.runs(ctx.process, rules, state)
        |> Enum.any?(&(:later in Steps.replies(&1, message)))
    end)
  end

  defp replies?(value), do: Enum.any?(value.effects, &(&1.type == :reply))

  ## Next states

  defp nexts(returns, runs, state, what, ctx) do
    allowed =
      for run <- runs,
          do: if(state == :any and run.state != :stopped, do: :"keeps running", else: run.state)

    given =
      for values <- returns do
        for value <- values, do: {next(known(value, :next), state, allowed, value, ctx), value}
      end

    compare(given, allowed, ctx, %{
      code: :wrong_state,
      undeclared: &"moves to #{&1}, which isn't a state of #{ctx.process}",
      does: &"#{moves(&1, state)} on #{what}",
      allowed:
        "the protocol says it #{allowed |> Enum.uniq() |> Enum.map_join(" or ", &moves(&1, state))}",
      unread: "couldn't read a next state",
      missing: &"never #{moves(&1, state)} on #{what}"
    })
  end

  # Whether it stops is known apart from the state that it keeps running in.
  defp next({:one, [:stopped]}, _state, _allowed, _value, _ctx), do: :stopped
  defp next({:one, [:"keeps running"]}, :any, _allowed, _value, _ctx), do: :"keeps running"
  defp next(_known, :any, _allowed, _value, _ctx), do: :unknown

  defp next({:one, names}, _state, allowed, value, ctx) do
    case names -- [:"keeps running"] do
      [] -> possible(value, allowed, ctx)
      [name | _] -> name
    end
  end

  defp next({:some, _}, _state, _allowed, _value, _ctx), do: :unknown

  defp possible(value, allowed, ctx) do
    case for {{:next, name}, :maybe} <- value.answers, name != :"keeps running", do: name do
      [] -> {:undeclared, wrong_field(value.ast, ctx)}
      [name] -> name
      names -> if Enum.any?(names, &(&1 in allowed)), do: :unknown, else: :"keeps running"
    end
  end

  # The value that no state has, if it's there to see.
  defp wrong_field(ast, ctx) do
    fields = for {[_ | _] = path, domain} <- ctx.table.domains, do: {List.last(path), domain}

    {_, found} =
      Macro.prewalk(ast, "something", fn
        {key, value} = pair, "something" when is_atom(key) and is_atom(value) ->
          wrong? =
            Enum.any?(fields, fn {field, domain} ->
              field == key and {:is, value} not in domain
            end)

          {pair, if(wrong?, do: inspect(value), else: "something")}

        ast, found ->
          {ast, found}
      end)

    found
  end

  defp moves(:stopped, _state), do: "stops"
  defp moves(:"keeps running", _state), do: "keeps running"
  defp moves(state, state), do: "stays #{state}"
  defp moves(next, _state), do: "moves to #{next}"

  # An outcome the protocol has no name for is always an error. One that
  # belongs elsewhere is an error when nothing the code does here is allowed,
  # and a warning when a branch may only run in other states.
  defp compare(by_combination, allowed, ctx, words) do
    given = Enum.concat(by_combination)
    fits = for {value, _} <- given, value in allowed, do: value
    unread? = Enum.any?(given, &match?({:unknown, _}, &1))
    undeclared? = Enum.any?(given, &match?({{:undeclared, _}, _}, &1))
    wrong? = Enum.any?(given, fn {value, _} -> value != :unknown and value not in allowed end)

    missing =
      if undeclared? or unread? or (wrong? and fits == []),
        do: [],
        else: Enum.uniq(allowed) -- fits

    Enum.flat_map(by_combination, &disagreements(&1, allowed, ctx, words)) ++
      for value <- missing, {_, at} <- Enum.take(given, 1) do
        text = "#{inspect(ctx.module)} #{words.missing.(value)}"
        Finding.error(words.code, text, ctx.file, handled_at([at]))
      end
  end

  # What is returned for the same data.
  defp disagreements(given, allowed, ctx, words) do
    # Another value that is allowed, or could be, may be the one that is returned.
    alone? = Enum.all?(given, fn {value, _} -> value != :unknown and value not in allowed end)

    for {value, at} <- given, value not in allowed do
      case value do
        :unknown ->
          Finding.note(:unread, words.unread, ctx.file, at.line)

        {:undeclared, value} ->
          text = "#{inspect(ctx.module)} #{words.undeclared.(value)}"
          Finding.error(words.code, text, ctx.file, at.line)

        value ->
          text = "#{inspect(ctx.module)} #{words.does.(value)}, but #{words.allowed}"
          finding = Finding.error(words.code, text, ctx.file, at.line)
          if alone?, do: finding, else: %{finding | severity: :warning}
      end
    end
  end

  ## The module as a whole

  # The clauses that any message could reach, but none of the protocol's does.
  defp undeclared(ctx) do
    triggers =
      for({name, %{to: to}} <- ctx.p.messages, to == ctx.process, do: {:receive, name}) ++
        for {name, %{owner: owner} = task} <- ctx.p.tasks,
            owner == ctx.process,
            trigger <- [{:crash, name} | Enum.map(task.results, &{:finish, name, &1})],
            do: trigger

    for kind <- [:call, :cast, :info],
        {:ok, %{} = all} <- [probe(nil, :any, kind, nil, ctx)],
        {:ok, other} <- [probe(nil, @other, kind, nil, ctx)],
        found = unreached(all, other, kind, triggers, ctx),
        ids = for({_, id, _, _} <- found, do: id),
        # What goes on within a clause for such a message isn't another one.
        {version, _id, text, line} <- found,
        not Enum.any?(all.within[version], &(&1 in ids)) do
      Finding.error(
        :undeclared_message,
        "#{inspect(ctx.module)} handles #{text}, which the protocol doesn't have",
        ctx.file,
        line
      )
    end
  end

  defp unreached(all, other, kind, triggers, ctx) do
    reached =
      for trigger <- triggers,
          callback(trigger, ctx) == kind,
          {:ok, %{} = probe} <- [probe(nil, pattern(trigger, ctx), trigger, nil, ctx)],
          id <- ways(probe),
          do: id

    for {version, clauses} <- all.clauses,
        # Where neither a declared message gets nor an unheard-of one, nothing shows that the case
        # is on the message. Such as after a function that has no clause for it.
        version == all.top or (other != nil and is_map_key(other.clauses, version)) or
          Enum.any?(clauses, &(elem(&1, 0) in reached)),
        not on_other_value?(other, version, ctx),
        {id, head, line} <- clauses,
        id != :gap and id not in reached,
        text = undeclared_text(message(head, ctx), kind, version == all.top),
        do: {version, id, text, line}
  end

  # A case where an unheard-of message gets to a clause with a name isn't on the message.
  defp on_other_value?(nil, _version, _ctx), do: false

  defp on_other_value?(other, version, ctx) do
    Enum.any?(Map.get(other.clauses, version, []), fn {id, head, _} ->
      id != :gap and Pattern.known?(message(head, ctx))
    end)
  end

  # What a clause's head says about the message, which a function gets among its arguments.
  defp message([{:when, _, [pattern, _]}], ctx), do: message([pattern], ctx)
  defp message([{:{}, [], [first | _]}], ctx), do: original(Pattern.of(first), ctx)
  defp message([pattern], ctx), do: original(Pattern.of(pattern), ctx)
  defp message(_head, _ctx), do: :any

  defp original({:is, value}, ctx), do: {:is, Copy.original(value, ctx.copy)}
  defp original({:tuple, items}, ctx), do: {:tuple, Enum.map(items, &original(&1, ctx))}

  defp original({:map, fields}, ctx),
    do: {:map, for({key, item} <- fields, do: {key, original(item, ctx)})}

  defp original(shape, _ctx), do: shape

  defp undeclared_text(message, kind, top?) do
    cond do
      top? and kind == :info and result?(message) -> "a task's result"
      not Pattern.known?(message) -> nil
      kind == :info and Pattern.first(message) in @system -> nil
      true -> "the #{kind} #{Pattern.describe(message)}"
    end
  end

  # A task's result is {ref, result}.
  defp result?({:tuple, [first, _]}), do: not Pattern.known?(first)
  defp result?(_message), do: false

  defp declared(ctx, kind, pattern, direction) do
    Enum.find_value(ctx.p.messages, fn {key, message} ->
      if message.kind == kind and Pattern.overlap?(message.pattern, pattern) and
           ctx.process in List.wrap(direction.(message)),
         do: key
    end)
  end

  # What the code sends to itself has to be in the protocol.
  defp own_messages(ctx) do
    for %{type: :send, dest: :self, message: message} = effect <- ctx.effects,
        Pattern.known?(message),
        key <- [declared(ctx, effect.kind, message, & &1.to)],
        key == nil or ctx.process not in ctx.p.messages[key].from do
      Finding.error(
        :undeclared_message,
        "#{inspect(ctx.module)} sends itself the #{effect.kind} #{Pattern.describe(message)}, which the protocol doesn't have",
        ctx.file,
        effect.line
      )
    end
  end

  # A call that the protocol lacks could wait forever without Writ knowing. A
  # client function counts when it is in the same application; what a library
  # calls is its own business.
  defp own_calls(ctx) do
    for %{type: :send, kind: :call, dest: dest} = effect when dest != :self <- ctx.effects,
        text = undeclared_call(effect.message, ctx),
        same_app?(effect[:module], ctx) do
      Finding.warning(
        :undeclared_call,
        "#{inspect(ctx.module)} #{text}, so a deadlock through it can't be found",
        ctx.file,
        effect.line
      )
    end
  end

  # The tests of a project see all that its server sends, and nothing tests a dependency.
  defp other_sends(ctx, :declared) do
    for %{type: :send, kind: kind, dest: dest, message: message} = effect <- ctx.effects,
        kind != :call and dest != :self and Pattern.known?(message),
        same_app?(effect[:module], ctx),
        declared(ctx, kind, message, & &1.from) == nil,
        uniq: true do
      Finding.warning(
        :undeclared_message,
        "#{inspect(ctx.module)} sends the #{kind} #{Pattern.describe(message)}, which the protocol doesn't have",
        ctx.file,
        effect.line
      )
    end
  end

  defp other_sends(_ctx, _sends), do: []

  defp undeclared_call(message, ctx) do
    cond do
      not Pattern.known?(message) -> "makes a call whose message couldn't be read"
      declared(ctx, :call, message, & &1.from) != nil -> nil
      true -> "makes the call #{Pattern.describe(message)}, which the protocol doesn't have"
    end
  end

  defp same_app?(nil, _ctx), do: true
  defp same_app?(module, ctx), do: folder(module) == folder(ctx.module)

  defp folder(module) do
    with path when is_list(path) <- :code.which(module), do: Path.dirname(path)
  end

  # A message that the module sends somewhere, but not in the clause that should
  # send it. The clause may leave it to handle_continue, which isn't followed.
  defp clause_sends(returns, runs, what, ctx) do
    here = sent(Enum.flat_map(returns, & &1.effects))

    anywhere = sent(ctx.effects)

    for %{steps: steps} <- runs,
        rule <- steps,
        message <- Enum.flat_map(rule.actions, &sent_by/1),
        sent?(anywhere, message, ctx) and not sent?(here, message, ctx) do
      Finding.note(
        :unread,
        "couldn't find where #{inspect(ctx.module)} sends the #{ctx.p.messages[message].kind} #{message} on #{what}",
        ctx.file,
        handled_at(returns)
      )
    end
  end

  defp sent(effects) do
    for %{type: :send, message: message, kind: kind} <- effects,
        Pattern.known?(message),
        do: {kind, message}
  end

  defp sent?(sent, message, ctx) do
    %{kind: kind, pattern: pattern} = ctx.p.messages[message]

    Enum.any?(sent, fn {given, message} ->
      given == kind and Pattern.overlap?(pattern, message)
    end)
  end

  # The analysis can miss a send, such as one through PubSub.
  defp sends(ctx) do
    sent = sent(ctx.effects)

    for rule <- ctx.rules,
        message <- Enum.flat_map(rule.actions, &sent_by/1),
        kind = ctx.p.messages[message].kind,
        not sent?(sent, message, ctx) do
      Finding.warning(
        :unread,
        "couldn't find where #{inspect(ctx.module)} sends the #{kind} #{message}",
        ctx.p.source,
        rule.line
      )
    end
  end

  defp sent_by({:send, _, messages, _}), do: messages -- [:nothing]
  defp sent_by({:call, _, _, message}), do: [message]
  defp sent_by(_action), do: []

  defp tasks(ctx) do
    started = Enum.filter(ctx.effects, &(&1.type == :task))
    declared = for {_, task} <- ctx.p.tasks, task.owner == ctx.process, do: task
    crash = Enum.find(declared, & &1.crash?)

    cond do
      started != [] and declared == [] and not has?(ctx, :await) ->
        [
          Finding.error(
            :undeclared_task,
            "#{inspect(ctx.module)} starts a task, which the protocol doesn't have",
            ctx.file,
            hd(started).line
          )
        ]

      started == [] and declared != [] ->
        for task <- declared do
          Finding.warning(
            :unread,
            "couldn't find where #{inspect(ctx.module)} starts the task #{task.name}",
            ctx.p.source,
            task.line
          )
        end

      crash != nil and crash_exits?(ctx) ->
        [
          Finding.error(
            :crash_exits,
            "a crash of #{crash.name} would take #{inspect(ctx.module)} down with it, because the task is linked; " <>
              "trap exits or start it with Task.Supervisor.async_nolink",
            ctx.file,
            Enum.find(started, & &1.linked?).line
          )
        ]

      true ->
        []
    end
  end

  defp crash_exits?(ctx),
    do:
      Enum.any?(ctx.effects, &match?(%{type: :task, linked?: true}, &1)) and
        not has?(ctx, :trap_exit)

  # Messages the runtime sends because of what the code does. A module with no
  # handle_info of its own logs them; one with clauses crashes on the rest.
  defp signals(ctx) do
    effects = ctx.effects
    task = Enum.find(effects, &(&1.type == :task))
    linked = Enum.find(effects, &(match?(%{type: :task, linked?: true}, &1) or &1.type == :link))
    flushed? = flushes_down?(ctx)

    down =
      Enum.find(effects, &(&1.type == :monitor)) ||
        if(task != nil and not has?(ctx, :await) and not flushed?, do: task)

    expected =
      for(
        %{type: :expects, message: message} = effect when message != :any <- effects,
        do: {message, effect, "#{effect.via || effect.call} makes it arrive"}
      ) ++
        if(down, do: [{@down, down, "a monitored process or finished task sends it"}], else: []) ++
        if(linked && has?(ctx, :trap_exit),
          do: [{@exit, linked, "exits are trapped and a linked process sends it"}],
          else: []
        )

    for {message, effect, why} <- expected,
        {:ok, %{} = probe} <- [probe(nil, message, {:crash, nil}, nil, ctx)],
        Enum.all?(probe.clauses[probe.top], &gap?/1) do
      Finding.error(
        :unhandled_signal,
        "#{inspect(ctx.module)} has no handle_info clause for #{inspect(Pattern.first(message))}, but #{why}",
        ctx.file,
        effect.line
      )
    end
  end

  # The clause for a task's result drops the DOWN that would follow.
  defp flushes_down?(ctx) do
    {_, _, clauses} = Copy.definition({ctx.module, :handle_info, 2}) || {nil, nil, []}

    Enum.any?(clauses, fn {_, [message, _], _, body} ->
      result?(Pattern.of(message)) and
        Enum.any?(Effects.of(body, ctx.module), &(&1.type == :demonitor_flush))
    end)
  end

  defp has?(ctx, type), do: Enum.any?(ctx.effects, &(&1.type == type))

  defp in_state(:any), do: ""
  defp in_state(state), do: " while #{state}"
end
