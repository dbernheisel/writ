defmodule Writ.Callers do
  @moduledoc false

  # Checks the code around policies and servers:
  #
  #   * a `case` on a policy's answer, or on a server's reply, has to handle
  #     each one that there can be
  #   * a message to a server has to be one that its protocol has
  #
  # A policy lists the outcomes of its answer functions in its @writ_outcomes
  # attribute, where {:writ_any, type} stands for every value of a type too
  # large to list. A protocol has the replies to each message.
  #
  # Writ.Types reads the code. Each function that leads to one of these calls
  # is copied with the functions in between opened up, so that a message is
  # followed to where it's sent and an answer to the case on it. The copy is
  # asked which server each call goes to and with what, and then, with the
  # answers in place of the calls, what each case takes.
  #
  # Which server a pid stands for is known when the code names the module or
  # got the pid from its start_link, when the call is in the module of a
  # server, as client functions are, and when a server takes such a message and
  # no other does. That includes the servers without a protocol, whose messages
  # can't be compared with anything.
  #
  # What goes to a topic of Phoenix.PubSub, Registry, or :pg goes to each server
  # whose protocol has that topic. A broadcast names its topic. A lookup gives a
  # list with a mark that stands for the pids of a topic, which the checker then
  # follows to where something is sent to one.

  alias Writ.{Beams, Cache, Calls, Protocol, Types, Source}
  alias Writ.Protocol.Pattern
  alias Writ.Types.Copy

  # Kind of message, and which arguments are the receiver and the message.
  @sends (for m <- [GenServer, :gen_server],
              {name, arity, kind, to, message} <- [
                {:call, 2, :call, 0, 1},
                {:call, 3, :call, 0, 1},
                {:cast, 2, :cast, 0, 1},
                {:abcast, 2, :cast, 0, 1},
                {:abcast, 3, :cast, 1, 2},
                {:multi_call, 2, :call, 0, 1},
                {:multi_call, 3, :call, 1, 2},
                {:multi_call, 4, :call, 1, 2}
              ],
              into: %{} do
            {{m, name, arity}, {kind, to, message}}
          end)
         |> Map.merge(%{
           {:erlang, :send, 2} => {:info, 0, 1},
           {:erlang, :send, 3} => {:info, 0, 1},
           {Process, :send, 3} => {:info, 0, 1},
           {Process, :send_after, 3} => {:info, 0, 1},
           {Process, :send_after, 4} => {:info, 0, 1},
           {:erlang, :send_after, 3} => {:info, 1, 2},
           {:erlang, :send_after, 4} => {:info, 1, 2}
         })

  # Where a broadcast has its PubSub, topic, and message. One with a dispatcher of its own can
  # send something else.
  @broadcasts %{
    {Phoenix.PubSub, :broadcast, 3} => {0, 1, 2},
    {Phoenix.PubSub, :broadcast!, 3} => {0, 1, 2},
    {Phoenix.PubSub, :local_broadcast, 3} => {0, 1, 2},
    {Phoenix.PubSub, :broadcast_from, 4} => {0, 2, 3},
    {Phoenix.PubSub, :broadcast_from!, 4} => {0, 2, 3},
    {Phoenix.PubSub, :local_broadcast_from, 4} => {0, 2, 3},
    {Phoenix.PubSub, :direct_broadcast, 4} => {1, 2, 3},
    {Phoenix.PubSub, :direct_broadcast!, 4} => {1, 2, 3}
  }

  # The same of a Phoenix endpoint, which has an event and a payload instead of the message.
  @events [
    broadcast: {0, 1, 2},
    broadcast!: {0, 1, 2},
    local_broadcast: {0, 1, 2},
    broadcast_from: {1, 2, 3},
    broadcast_from!: {1, 2, 3},
    local_broadcast_from: {1, 2, 3}
  ]
  @from [:broadcast_from, :broadcast_from!, :local_broadcast_from]

  # Where the functions that join a topic, and those that find its members, have its name. The
  # place is an atom when it's always the same.
  @joins %{
    {Phoenix.PubSub, :subscribe, 2} => {0, 1},
    {Phoenix.PubSub, :subscribe, 3} => {0, 1},
    {Registry, :register, 3} => {0, 1},
    {:pg, :join, 2} => {:pg, 0},
    {:pg, :join, 3} => {0, 1}
  }
  @lookups %{
    {Registry, :lookup, 2} => {0, 1},
    {:pg, :get_members, 1} => {:pg, 0},
    {:pg, :get_members, 2} => {0, 1},
    {:pg, :get_local_members, 1} => {:pg, 0},
    {:pg, :get_local_members, 2} => {0, 1}
  }
  @talks Map.keys(@broadcasts) ++ Map.keys(@joins) ++ Map.keys(@lookups)

  # What these return is the server's own reply.
  @calls for m <- [GenServer, :gen_server], arity <- [2, 3], do: {m, :call, arity}

  @callbacks [
    init: 1,
    handle_call: 3,
    handle_cast: 2,
    handle_info: 2,
    handle_continue: 2,
    terminate: 2
  ]

  # Where a server or a LiveView joins the topics that it listens to itself.
  @joining @callbacks ++
             [mount: 3, handle_params: 3, handle_event: 3, handle_async: 3, join: 3, update: 2]

  # The functions of a behaviour that get the options which a module is used with as their second
  # argument, after init/1 returned them.
  @configured %{
    Ash.Resource.Change => [
      change: 3,
      atomic: 3,
      batch_change: 3,
      before_batch: 3,
      after_batch: 3
    ],
    Ash.Resource.Validation => [validate: 3, atomic: 3],
    Ash.Resource.Preparation => [prepare: 3],
    Ash.Resource.Actions.Implementation => [run: 3],
    Ash.Resource.ManualCreate => [create: 3],
    Ash.Resource.ManualUpdate => [update: 3],
    Ash.Resource.ManualDestroy => [destroy: 3]
  }

  # How many branches of a function are read on their own at most.
  @branches 40

  # A value that no code has, to tell what is known from what isn't.
  @never :"writ never"

  @doc """
  Takes the modules from Writ.Beams, which it never runs, and returns the findings.

  With `catch_all: :warn`, a clause that takes anything is a warning when only it handles some
  outcome. With `calls: :all`, a call that can't be compared with a protocol is an error.
  """
  def check(modules, opts \\ []) do
    {findings, _} = check(modules, Cache.nothing(), calls(modules, %{}), nil, opts)
    findings
  end

  @doc "What Writ.Calls reads of the modules, for check/5."
  def calls(modules, before), do: Calls.of(modules, before, Map.keys(@sends) ++ @talks)

  @doc """
  The same, but only reads the modules for which something has changed since `before`, which is
  what it returned the last time next to the findings. `reader` identifies what does the reading.
  """
  def check(modules, before, calls, reader, opts) do
    # The servers of dependencies take messages too, but their own code isn't checked here.
    {dependencies, opts} = Keyword.pop(opts, :dependencies, [])
    servers = servers(modules ++ dependencies)
    policies = policies(modules)
    # Which PubSub each Phoenix endpoint uses.
    {endpoints, opts} = Keyword.pop(opts, :endpoints, %{})
    {broadcasts, joins} = endpoints(endpoints)

    # A server without a protocol only matters for telling which server a message is for.
    protocols? = Enum.any?(servers, & &1.protocol)

    if not protocols? and policies == %{} and opts[:calls] != :all do
      {[], Cache.nothing()}
    else
      ctx = %{
        modules: modules,
        servers: servers,
        policies: policies,
        topics: topics(servers),
        broadcasts: Map.merge(@broadcasts, broadcasts),
        joins: Map.merge(@joins, joins),
        opts: opts,
        # Without a protocol, nothing says what a message should be.
        talks:
          MapSet.new(
            Map.keys(policies) ++
              if(protocols? or opts[:calls] == :all, do: Map.keys(@sends), else: []) ++
              if(topics(servers) == [] and opts[:calls] != :all,
                do: [],
                else: @talks ++ Map.keys(broadcasts) ++ Map.keys(joins)
              ) ++
              for(server <- servers, start <- starts(server.module), do: start)
          )
      }

      ctx = Map.put(ctx, :leads, Calls.leading(calls, ctx.talks))
      with_all = Cache.hash({reader, servers, policies, endpoints, Enum.sort(opts)})
      uses = Calls.uses_in(calls)
      functions = functions(modules, calls, uses, ctx.leads)

      {found, entries} =
        Cache.map(
          functions,
          before,
          Cache.world(modules ++ dependencies, ctx.leads, calls),
          &{with_all, &1.uses},
          &read(&1, calls, ctx)
        )

      sends = Enum.flat_map(found, & &1.sends)

      by_module =
        functions
        |> Enum.zip(found)
        |> Enum.group_by(fn {item, _} -> elem(item.name, 0) end, &elem(&1, 1))

      findings =
        (Enum.flat_map(found, & &1.findings) ++
           sends(sends, calls, uses, ctx) ++
           Enum.flat_map(servers, &joined(&1, by_module[&1.module] || [], calls, ctx)) ++
           unread(modules, calls, ctx))
        |> Enum.map(&Calls.located(&1, calls))
        |> Enum.uniq()
        |> Enum.sort_by(&{&1.file, &1.line, &1.message})

      {findings, entries}
    end
  end

  ## What there is to check against

  defp starts(module),
    do: for(name <- [:start_link, :start], arity <- 0..4, do: {module, name, arity})

  # Every server of the project. One without a protocol has the messages that its clauses name.
  defp servers(modules) do
    for %{name: name, server?: server?} = module <- modules,
        server? or module.protocol != nil,
        server = server(module),
        do: Map.put(server, :module, name)
  end

  defp endpoints(endpoints) do
    broadcasts =
      for {module, pubsub} <- endpoints, {name, {topic, event, payload}} <- @events, into: %{} do
        {{module, name, payload + 1}, {pubsub, topic, {event, payload}}}
      end

    joins =
      for {module, pubsub} <- endpoints, arity <- 1..2, into: %{} do
        {{module, :subscribe, arity}, {pubsub, 0}}
      end

    {broadcasts, joins}
  end

  # The topics of all protocols, with the servers that get what goes there. The most specific
  # comes first, because a string can fit several.
  defp topics(servers) do
    declared =
      for %{protocol: %{} = protocol} = server <- servers,
          topic <- protocol.topics,
          do: {topic.in, topic.key, if(server.process in topic.to, do: server.module)}

    declared
    |> Enum.map(fn {place, key, _} -> {place, key} end)
    |> Enum.uniq()
    |> Enum.sort_by(fn {_, key} ->
      with {:prefix, text} <- key, do: {1, -byte_size(text)}, else: (_ -> {0, 0})
    end)
    |> Enum.map(fn {place, key} ->
      servers =
        for {^place, other, module} when module != nil <- declared,
            covers?(other, key),
            uniq: true,
            do: module

      %{in: place, key: key, servers: servers}
    end)
  end

  defp covers?(key, key), do: true

  defp covers?({:prefix, text}, {:is, name}),
    do: is_binary(name) and String.starts_with?(name, text)

  defp covers?({:prefix, text}, {:prefix, longer}), do: String.starts_with?(longer, text)
  defp covers?(_, _), do: false

  defp server(%{protocol: {source, process, opts, _file, _line}} = module) do
    with {:ok, markdown} <- Source.read(source),
         {:ok, protocol} <- Protocol.parse(Source.name(source), markdown),
         true <- is_map_key(protocol.processes, process) do
      %{
        protocol: protocol,
        process: process,
        strict?: Keyword.get(opts, :strict, true),
        # A map has no order of its own, not even from one compilation to the next.
        messages:
          for({_, message} <- protocol.messages, message.to == process, do: message)
          |> Enum.sort_by(&{&1.line, &1.name})
          |> shaped(module),
        inside: inside(module)
      }
    else
      # Writ.Protocol.Servers reports it.
      _ -> nil
    end
  end

  defp server(module) do
    messages =
      with {:ok, definitions, _file} <- Beams.definitions(module) do
        for {name, _, _, clauses} <- definitions,
            kind = %{{:handle_call, 3} => :call, {:handle_cast, 2} => :cast}[name],
            {_, [message | _], _, _} <- clauses,
            pattern = Pattern.of(message),
            pattern != :any,
            do: %{kind: kind, pattern: pattern}
      else
        _ -> []
      end

    %{protocol: nil, messages: messages, inside: MapSet.new()}
  end

  # A name without a Pattern is an atom or a tuple that starts with it. Which one is what the
  # server's clauses take, as Conformance reads them, so that no sender can use the other.
  defp shaped(messages, module) do
    if Enum.any?(messages, &match?({:tag, _}, &1.pattern)) do
      shapes = Copy.shapes(Beams.at(module.name, module.path) || %{})

      for %{pattern: pattern} = message <- messages do
        with {:tag, name} <- pattern,
             [_ | _] = sizes <- shapes[name] do
          Map.put(message, :takes, for(size <- Enum.sort(sizes), do: Pattern.sized(name, size)))
        else
          _ -> message
        end
      end
    else
      messages
    end
  end

  # The functions that a server runs itself, which Conformance reads.
  defp inside(module) do
    case Beams.definitions(module) do
      {:ok, definitions, _file} -> reach(@callbacks, Beams.index(definitions), MapSet.new())
      :error -> MapSet.new()
    end
  end

  defp reach([], _definitions, seen), do: seen

  defp reach([function | rest], definitions, seen) do
    if function in seen or not is_map_key(definitions, function) do
      reach(rest, definitions, seen)
    else
      {_, _, clauses} = definitions[function]

      {_, called} =
        Macro.prewalk(for({_, _, _, body} <- clauses, do: body), [], fn
          {name, _, args} = ast, called when is_atom(name) and is_list(args) ->
            {ast, [{name, length(args)} | called]}

          ast, called ->
            {ast, called}
        end)

      reach(called ++ rest, definitions, MapSet.put(seen, function))
    end
  end

  @doc false
  # The outcomes of each answer function, also of policies in dependencies.
  def policies(modules) do
    own = Map.new(modules, &{&1.name, &1.outcomes})

    others =
      modules
      |> Enum.flat_map(& &1.calls)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.reject(&is_map_key(own, &1))
      |> Map.new(&{&1, dependency(&1)})

    for {module, functions} <- Map.merge(others, own),
        {{name, arity}, outcomes} <- functions,
        into: %{},
        do: {{module, name, arity}, outcomes}
  end

  defp dependency(name) do
    with path when is_list(path) and path != [] <- :code.which(name),
         {:ok, {_, chunks}} <- :beam_lib.chunks(path, [:attributes]) do
      Beams.attribute(chunks, :writ_outcomes) || %{}
    else
      _ -> %{}
    end
  end

  ## Reading a function

  # The functions that lead to a call of interest, in the order of their modules.
  defp functions(modules, calls, uses, leads) do
    for %{name: module, behaviours: behaviours} <- modules,
        configured = for(name <- behaviours, function <- @configured[name] || [], do: function),
        %{functions: %{} = functions} <- [calls[module]],
        {{name, arity}, %{own?: true, line: line}} <- Enum.sort_by(functions, &elem(&1, 1).line),
        {module, name, arity} in leads,
        do: %{
          name: {module, name, arity},
          line: line,
          uses:
            if({name, arity} in configured,
              do: Enum.sort(Map.keys(uses[module] || %{})),
              else: []
            )
        }
  end

  # Reads functions, several at a time. Each process keeps the code that it reads, for as long as
  # it stays with functions of the same module.
  defp read(items, calls, ctx) do
    files = for {module, %{file: file}} <- calls, into: %{}, do: {module, file}
    # Only what is needed of them goes to each process.
    ctx = %{ctx | modules: Enum.map(ctx.modules, &Map.take(&1, [:name, :path]))}
    workers = min(length(items), System.schedulers_online())
    queue = List.to_tuple(items)
    next = :atomics.new(1, [])

    Types.with_checker(fn checker ->
      ctx = Map.merge(ctx, %{files: files, checker: checker})

      for(_ <- 1..workers//1, do: Task.async(fn -> work(queue, next, ctx) end))
      |> Task.await_many(:infinity)
      |> Enum.concat()
    end)
  end

  defp work(queue, next, ctx) do
    Copy.know(ctx.modules)
    Copy.moves()
    work(queue, next, ctx, nil, [])
  end

  defp work(queue, next, ctx, last, done) do
    case :atomics.add_get(next, 1, 1) do
      index when index <= tuple_size(queue) ->
        %{name: {module, _, _} = function} = item = elem(queue, index - 1)
        if module != last, do: Copy.forget()
        copy = Copy.new(module, nil, talks: ctx.talks, leads: ctx.leads, call: &found/2)
        ctx = Map.put(ctx, :file, ctx.files[module])

        read =
          Cache.noted(item, fn _ -> function |> with_uses(item.uses, copy, ctx) |> placed() end)

        work(queue, next, ctx, module, [read | done])

      _ ->
        done
    end
  end

  # Lines are kept as places in a function, which hold when the function moves.
  defp placed(%{sends: sends, joins: joins, findings: findings} = found) do
    sends =
      for %{call: call} = send <- sends do
        stack = for {function, line} <- call.stack, do: {function, Copy.place(line)}
        %{send | call: %{call | line: Copy.place(call.line), stack: stack}}
      end

    place = &%{&1 | line: Copy.place(&1.line)}
    %{found | sends: sends, joins: Enum.map(joins, place), findings: Enum.map(findings, place)}
  end

  # Only a problem when there would be something to check.
  defp unread(modules, calls, ctx) do
    for %{name: name} = module <- modules,
        calls[name].functions == nil,
        Enum.any?(module.calls, &(&1 in ctx.talks and is_map_key(ctx.policies, &1))) do
      text =
        "couldn't check how #{inspect(name)} handles policy outcomes, " <>
          "because it was compiled without debug information"

      %{code: :unread, severity: :warning, file: module.path, line: 0, message: text}
    end
  end

  defp unread(function, ctx) do
    text = "couldn't check #{name(function)}, because Elixir's type checker can't read it"
    severity = if ctx.opts[:calls] == :all, do: :error, else: :warning
    %{code: :unread, severity: severity, file: ctx.file, line: 0, message: text}
  end

  # Keeps a call of interest and what goes into it, for the value to be put in later.
  defp found({_, meta, args}, call) do
    {:__block__, [writ_call: Map.put(call, :line, meta[:line])],
     [{:{}, [], args}, Types.unknown()]}
  end

  # One that gets options is read for each of those that it's used with.
  defp with_uses(function, [], copy, ctx), do: function(function, nil, copy, ctx)

  defp with_uses(function, uses, copy, ctx) do
    found = for options <- uses, do: function(function, options, copy, ctx)

    %{
      sends: Enum.flat_map(found, & &1.sends),
      findings: found |> Enum.flat_map(& &1.findings) |> Enum.uniq(),
      joins: found |> Enum.flat_map(& &1.joins) |> Enum.uniq()
    }
  end

  defp function({_, name, arity} = function, options, copy, ctx) do
    texts = for {_, {:value, text}} <- options || [], is_binary(text), do: text

    copy = %{
      copy
      | literals: Enum.uniq(literals(function, ctx) ++ texts),
        prefixes: for(%{key: {:prefix, text}} <- ctx.topics, do: text),
        each?: ctx.topics != []
    }

    args = List.duplicate(Types.unknown(), arity)
    given = options && given_options(options, copy, ctx)
    args = if given, do: List.replace_at(args, 1, given), else: args
    {copy, ast} = Copy.enter(copy, name, args)

    {ast, _} = settle(given(ast, copy, ctx), ctx, expand(copy, ctx))
    server = Enum.find(ctx.servers, &(&1.module == copy.module))
    inside? = server != nil and {name, arity} in server.inside

    # Conformance reads what a server sends, except to a topic, which others listen to as well.
    sends =
      if inside? and ctx.topics == [],
        do: [],
        else: ast |> sent(function, copy, ctx) |> List.flatten()

    sends = if inside?, do: Enum.filter(sends, & &1.topic), else: sends
    used = if given, do: %{options: options, text: used(given, copy)}
    sends = Enum.map(sends, &Map.put(&1, :used, used))

    # Conformance compares what a server does with the replies it gets.
    replies = if inside?, do: %{}, else: replies(sends, copy, ctx)
    answers = Map.merge(answers(ast, copy, ctx), replies)

    %{
      sends: sends,
      findings: cases(ast, answers, ctx),
      joins: if(server, do: joins(ast, function, copy, ctx), else: [])
    }
  catch
    :unread -> %{sends: [], joins: [], findings: [unread(function, ctx)]}
  end

  # What init/1 makes of them, or nil if that doesn't show.
  defp given_options(options, copy, ctx) do
    options =
      for {key, value} <- options do
        with {:value, value} <- value,
             do: {key, Copy.literal(value, copy)},
             else: (_ -> {key, Types.unknown()})
      end

    case Copy.definition({copy.module, :init, 1}) do
      # Such as in a manual action, which gets them as they are.
      nil -> options
      _ -> initial(options, copy, ctx)
    end
  end

  defp initial(options, copy, ctx) do
    {copy, ast} = Copy.enter(copy, :init, [options])

    with {:ok, ast, _, _} <- Types.settle(ast, ctx.checker, Copy.expand(copy)),
         {_, returns} = Copy.returns(ast, fn value, _ -> value end),
         [given] <- Enum.uniq(for %{ast: {:ok, given}} <- returns, do: given),
         true <- is_list(given) and Keyword.keyword?(given) do
      given
    else
      _ -> nil
    end
  end

  defp used(options, copy) do
    known =
      for {key, value} <- options, is_atom(value) or is_binary(value) or is_number(value) do
        "#{key}: #{inspect(Copy.original(value, copy))}"
      end

    if known != [], do: " with #{Enum.join(known, ", ")}"
  end

  defp settle(ast, ctx, expand \\ fn _ -> :done end) do
    case Types.settle(ast, ctx.checker, expand) do
      {:ok, ast, answers, _removed} -> {ast, answers}
      :error -> throw(:unread)
    end
  end

  # The numbers and strings that a protocol names or that a clause matches on.
  defp literals(function, ctx) do
    {_, _, clauses} = Copy.definition(function)

    {_, matched} =
      Macro.prewalk(for({_, _, _, body} <- clauses, do: body), [], fn
        {:->, _, [head, _]} = ast, found -> {ast, in_head(head) ++ found}
        ast, found -> {ast, found}
      end)

    # The event that an endpoint broadcasts, to show it when no protocol has it.
    {_, events} =
      Macro.prewalk(for({_, _, _, body} <- clauses, do: body), [], fn
        {{:., _, [module, name]}, _, args} = ast, found when is_atom(module) and is_list(args) ->
          with {_, _, {event, _}} <- ctx.broadcasts[{module, name, length(args)}],
               text when is_binary(text) <- Enum.at(args, event) do
            {ast, [text | found]}
          else
            _ -> {ast, found}
          end

        ast, found ->
          {ast, found}
      end)

    declared = for %{protocol: %{} = protocol} <- ctx.servers, do: Pattern.literals(protocol)
    Enum.uniq(matched ++ events ++ Enum.concat(declared))
  end

  defp in_head(head) do
    {_, found} =
      Macro.prewalk(head, [], fn
        # A guard's numbers are compared with, not matched.
        {:when, _, args}, found -> {Enum.drop(args, -1), found}
        {:<<>>, _, _}, found -> {nil, found}
        value, found when is_binary(value) or is_number(value) -> {value, [value | found]}
        ast, found -> {ast, found}
      end)

    found
  end

  # A pid from a server's start_link stands for that server, and those that a lookup finds for
  # the members of a topic.
  defp given(ast, copy, ctx) do
    Macro.prewalk(ast, fn
      {:__block__, [writ_call: %{function: function}], [{:{}, _, args}, _]}
      when is_map_key(@lookups, function) ->
        {:__block__, [], [{:{}, [], args}, members(function, args, copy, ctx)]}

      {:__block__, [writ_call: %{function: {module, name, _}}], [args, _]} = ast
      when name in [:start_link, :start] ->
        if Enum.any?(ctx.servers, &(&1.module == module)),
          do: {:__block__, [], [args, {:ok, pid(module)}]},
          else: ast

      ast ->
        ast
    end)
  end

  defp members(function, args, copy, ctx) do
    known =
      for {topic, index} <- Enum.with_index(ctx.topics),
          {pattern, guard} <- Pattern.matches({:tuple, [{:is, topic.in}, topic.key]}, copy) do
        # It's a pid as well, for code that asks about it, and like one from a real lookup, the
        # checker doesn't know that for certain.
        var = Types.var()
        mark = Types.cases(Types.unknown(), [{{:=, [], [topic_pid(index), var]}, var}])
        member = Types.cases(Types.unknown(), [{0, mark}, {Types.any(), Types.value(:pid)}])
        member = if elem(function, 0) == Registry, do: {member, Types.unknown()}, else: member
        {pattern, guard, Types.cases(Types.unknown(), [{0, [member]}, {Types.any(), []}])}
      end

    function
    |> then(&topic_of(@lookups[&1], args))
    |> Types.cases(known ++ [{Types.any(), Types.unknown()}])
  end

  defp topic_of({place, key}, args),
    do: {if(is_integer(place), do: Enum.at(args, place), else: place), Enum.at(args, key)}

  defp topic_pid(index), do: :"writ topic #{index}"

  defp expand(copy, ctx) do
    expand = Copy.expand(copy)
    fn ast -> with {:expanded, ast} <- expand.(ast), do: {:expanded, given(ast, copy, ctx)} end
  end

  defp pid(module), do: :"writ pid #{inspect(module)}"

  # Puts something in place of the value of each call.
  defp put(ast, fun) do
    Macro.prewalk(ast, fn
      {:__block__, [writ_call: call], [args, _]} = ast ->
        case fun.(call, args) do
          nil -> ast
          {args, value} -> {:__block__, [], [args, value]}
        end

      ast ->
        ast
    end)
  end

  ## Which message goes where

  # What is known of each send in a function: `to` holds the server that the receiver is, or is
  # another module or :unknown, and `messages` those of each server that it can be.
  #
  # Each is asked about in a run of its own, because the checker says nothing more of a function
  # after something in it that can't match.
  defp sent(ast, function, copy, ctx) do
    for call <- calls(ast),
        is_map_key(@sends, call.function) or is_map_key(ctx.broadcasts, call.function) do
      case ask_send(ast, call, copy, ctx) do
        {:ok, known} ->
          known
          |> Map.merge(%{id: call.id, from: function, file: ctx.file, topic: nil, used: nil})
          |> receivers(copy, ctx)
          |> Enum.flat_map(&split(&1, ast, copy, ctx))

        # Code that can't run.
        nil ->
          []
      end
    end
  end

  # What goes to a topic is sent to each server that listens there.
  defp receivers(%{to: {:topics, topics}} = send, copy, ctx) do
    {_, name, _} = send.call.function

    for topic <- topics,
        module <- topic.servers,
        # It leaves out the process that sends it.
        not (name in @from and module == copy.module),
        Enum.any?(ctx.servers, &(&1.module == module)),
        uniq: true,
        do: %{send | to: {:named, module}, topic: topic}
  end

  defp receivers(send, _copy, _ctx), do: [send]

  defp calls(ast) do
    {_, calls} =
      Macro.prewalk(ast, [], fn
        {:__block__, [writ_call: call], _} = ast, calls -> {ast, [call | calls]}
        ast, calls -> {ast, calls}
      end)

    calls |> Enum.uniq_by(& &1.id) |> Enum.reverse()
  end

  defp ask_send(ast, %{id: id} = call, copy, ctx) do
    asked =
      Macro.prewalk(ast, fn
        {:__block__, [writ_call: %{id: ^id}], [args, value]} ->
          Types.aside(questions(call, args, copy, ctx), value)

        ast ->
          ast
      end)

    {asked, answers} = settle(asked, ctx)

    if is_map_key(answers, :message),
      do: {:ok, known(call, answers, Types.types(asked, ctx.checker), copy, ctx)}
  end

  defp questions(%{function: function}, {:{}, _, args}, copy, %{broadcasts: broadcasts} = ctx)
       when is_map_key(broadcasts, function) do
    {place, key, message} = broadcasts[function]

    [
      Types.ask_all(topic_of({place, key}, args), topic_questions(ctx, copy)),
      Types.ask_all(broadcast(message, key, args), about(:info, copy, ctx))
    ]
  end

  defp questions(%{function: function}, {:{}, _, args}, copy, ctx) do
    {kind, to, message} = @sends[function]

    of_servers =
      for %{module: module} <- ctx.servers,
          do: {{:to, module}, [module, pid(module), {module, Types.any()}]}

    of_topics =
      for {topic, index} <- Enum.with_index(ctx.topics), reduce: [] do
        questions ->
          via =
            for name <- [[{:is, topic.in}, topic.key], [{:is, topic.in}, topic.key, :any]],
                pattern <-
                  patterns({:tuple, [{:is, :via}, {:is, Registry}, {:tuple, name}]}, copy),
                do: pattern

          [
            {{:member, index}, [topic_pid(index)]},
            {{:topic, index}, via} | questions
          ]
      end

    [
      Types.ask_all(Enum.at(args, to), [{:to, [@never]} | of_servers ++ of_topics]),
      Types.ask_all(Enum.at(args, message), about(kind, copy, ctx))
    ]
  end

  defp broadcast({event, payload}, key, args) do
    [topic, event, payload] = Enum.map([key, event, payload], &Enum.at(args, &1))
    fields = [topic: topic, event: event, payload: payload]
    {:%{}, [], [{:__struct__, Phoenix.Socket.Broadcast} | fields]}
  end

  defp broadcast(message, _key, args), do: Enum.at(args, message)

  defp topic_questions(ctx, copy) do
    for {topic, index} <- Enum.with_index(ctx.topics),
        do: {{:topic, index}, patterns({:tuple, [{:is, topic.in}, topic.key]}, copy)}
  end

  # Which message of which server it is.
  defp about(kind, copy, ctx) do
    messages =
      for server <- ctx.servers,
          {message, index} <- Enum.with_index(server.messages),
          message.kind == kind,
          do: {{:message, server.module, index}, taken(message, copy)}

    # Whether it's certainly one of a server's messages, whatever the types that aren't known.
    all =
      for %{protocol: %{}} = server <- ctx.servers,
          do:
            {{:proven, server.module},
             for(m <- server.messages, m.kind == kind, p <- taken(m, copy), do: p)}

    alike = for name <- names(ctx.servers), do: {{:named, name}, patterns({:tag, name}, copy)}

    [{:message, [@never]}] ++ messages ++ all ++ alike
  end

  defp names(servers) do
    for %{protocol: %{}} = server <- servers,
        message <- server.messages,
        name = Pattern.first(message.pattern),
        is_atom(name),
        uniq: true,
        do: name
  end

  defp taken(message, copy),
    do: message |> Map.get(:takes, [message.pattern]) |> Enum.flat_map(&patterns(&1, copy))

  defp patterns(pattern, copy) do
    for {pattern, guard} <- Pattern.matches(pattern, copy),
        do: if(guard, do: {:guarded, pattern, guard}, else: pattern)
  end

  defp known(call, answers, types, copy, ctx) do
    kind =
      if is_map_key(ctx.broadcasts, call.function),
        do: :info,
        else: elem(@sends[call.function], 0)

    # The function that has the call, which can be one that was opened.
    [{{module, _, _}, _} | _] = call.stack

    named = for %{module: name} <- ctx.servers, answers[{:to, name}] == :yes, do: name

    topics =
      for {topic, index} <- Enum.with_index(ctx.topics),
          answers[{:topic, index}] == :yes or
            (answers[:to] == :no and answers[{:member, index}] in [:yes, :maybe]),
          do: topic

    to =
      cond do
        topics != [] -> {:topics, topics}
        named != [] -> {:named, hd(named)}
        name = other_module(types[:to]) -> {:other, name}
        kind != :info and Enum.any?(ctx.servers, &(&1.module == module)) -> {:own, module}
        true -> :unknown
      end

    messages =
      for server <- ctx.servers, into: %{} do
        {server.module,
         for(
           {message, index} <- Enum.with_index(server.messages),
           message.kind == kind,
           answers[{:message, server.module, index}] != :no,
           do: message
         )}
      end

    %{
      kind: kind,
      call: call,
      to: to,
      read?: answers[:message] == :no,
      messages: messages,
      proven: for(%{module: name} <- ctx.servers, answers[{:proven, name}] == :yes, do: name),
      names: for(name <- names(ctx.servers), answers[{:named, name}] == :yes, do: name),
      type: shown(types[:message], copy)
    }
  end

  defp other_module(nil), do: nil
  defp other_module(type), do: if(type =~ ~r/\A[A-Z][\w.]*\z/, do: type)

  # Literals that were made atoms read as themselves again. Any string can be each of them, which
  # needn't be said.
  defp shown(nil, _copy), do: "_"

  defp shown(type, copy) do
    copy.literals
    |> Enum.reduce(type, fn literal, type ->
      String.replace(type, inspect(Copy.literal(literal, copy)), inspect(literal))
    end)
    |> String.replace(~r/(?:"(?:[^"\\\\]|\\\\.)*" or )+binary\(\)/, "binary()")
  end

  # A message that is made in one of several branches can be wrong in only one of them. So each
  # is read once more as if it were the only one.
  defp split(send, ast, copy, ctx) do
    wrong =
      if undecided?(send, ctx),
        do: Enum.find_value(branches(ast), &alone(&1, send, copy, ctx))

    [wrong || send]
  end

  # Whether a branch could still show that the protocol lacks the message.
  defp undecided?(send, ctx) do
    case receiver(send, ctx) do
      {:ok, %{protocol: %{}} = server} -> not certain?(send, server) and not wrong?(send, ctx)
      :unknown -> send.kind != :info and not wrong?(send, ctx)
      _no_protocol -> false
    end
  end

  # Whether the protocol lacks the message, not whether it couldn't be read.
  defp wrong?(send, ctx),
    do: match?(%{severity: s} when s != :note, finding(send, %{ctx | opts: []}))

  defp alone(ast, send, copy, ctx) do
    with {:ok, known} <- ask_send(ast, send.call, copy, ctx),
         # The branch is of one receiver of a topic, if it goes to several.
         known = if(send.topic, do: Map.delete(known, :to), else: known),
         one = Map.merge(send, known),
         true <- wrong?(one, ctx) do
      one
    else
      _ -> nil
    end
  end

  # The copies that keep one clause of a case whose value is used.
  defp branches(ast) do
    {_, used} =
      Macro.prewalk(ast, [], fn
        {:=, _, [_, value]} = ast, used -> {ast, choices(value) ++ used}
        {:{}, _, items} = ast, used -> {ast, Enum.flat_map(items, &choices/1) ++ used}
        ast, used -> {ast, used}
      end)

    for {version, clause} <- used |> Enum.uniq() |> Enum.take(@branches) do
      Macro.prewalk(ast, fn
        {:case, [_ | _] = meta, [subject, [do: clauses]]} = ast ->
          if meta[:version] == version,
            do: {:case, meta, [subject, [do: [Enum.at(clauses, clause)]]]},
            else: ast

        ast ->
          ast
      end)
    end
  end

  defp choices({:case, meta, [_, [do: [_, _ | _] = clauses]]}) do
    for {{:->, at, _}, index} <- Enum.with_index(clauses),
        at[:writ_id] not in [nil, :gap],
        do: {meta[:version], index}
  end

  defp choices(_value), do: []

  ## Comparing messages

  defp sends(found, calls, uses, ctx) do
    found = List.flatten(found)
    # What a function sends for its callers is up to them, if there are any.
    open = for send <- found, not told?(send, ctx), into: MapSet.new(), do: place(send)

    through =
      for %{call: %{stack: [_, _ | _]}} = send <- found, into: MapSet.new(), do: inner(send)

    findings =
      for send <- found,
          direct?(send) or inner(send) in open,
          not (place(send) in open and place(send) in through),
          finding = finding(send, ctx),
          do: finding

    {undeclared, others} = Enum.split_with(findings, &(&1.code == :undeclared))

    # What goes to a topic is one mistake, however many servers listen there.
    others ++
      (undeclared
       |> Enum.group_by(fn %{send: send, severity: severity} ->
         {severity, send.from, send.call.stack, send.call.line, send.topic || send.to, send.type}
       end)
       |> Enum.flat_map(fn {_, same} -> undeclared(same, calls, uses) end))
  end

  # A message that depends on options is wrong where those are. If it's wrong with options that
  # have nothing in common, it's the function that is.
  defp undeclared([%{send: send} | _] = same, calls, uses) do
    {module, _, _} = send.from
    used = for %{send: %{used: %{} = used}} <- same, uniq: true, do: used

    common =
      used |> Enum.map(&MapSet.new(&1.options)) |> Enum.reduce(MapSet.new(), &common/2)

    if length(used) > 1 and MapSet.size(common) == 0 do
      [undeclared(%{send | used: nil}, same, "")]
    else
      for {used, same} <- Enum.group_by(same, & &1.send.used),
          finding <- undeclared_with(used, same, uses[module][used && used.options] || [], calls),
          do: finding
    end
  end

  defp common(options, before),
    do: if(MapSet.size(before) == 0, do: options, else: MapSet.intersection(options, before))

  defp undeclared_with(used, [%{send: send} | _] = same, users, calls) do
    {module, name, arity} = send.from
    sites = for {user, sites} <- users, site <- sites, uniq: true, do: {user, site}

    if sites == [] do
      from = if users != [], do: " from #{Enum.map_join(users, " and ", &inspect(elem(&1, 0)))}"
      [undeclared(send, same, from)]
    else
      at = Calls.located(at(send, :error, ""), calls)
      place = "#{Path.relative_to_cwd(at.file)}:#{at.line}"

      for {user, {file, line}} <- sites do
        who =
          "#{inspect(user)} uses #{inspect(module)}#{used.text}, whose #{name}/#{arity} (#{place})"

        %{undeclared(send, same, "", who) | file: file, line: line}
      end
    end
  end

  defp undeclared(send, [%{severity: severity} | _] = same, from, who \\ nil) do
    who = who || "#{who(send)}#{from}"

    text =
      case Enum.uniq_by(same, & &1.server.module) do
        [%{server: server, known: known}] ->
          "#{who} #{sends(send)} #{inspect(server.module)} #{send.type}#{on(send)}, but " <>
            "#{server.protocol.source} has no such #{send.kind} to #{server.process}" <>
            hint(known)

        several ->
          servers =
            Enum.map_join(several, ", ", fn %{server: server} ->
              "#{inspect(server.module)} (#{server.protocol.source})"
            end)

          known = several |> Enum.flat_map(& &1.known) |> hint()

          "#{who} sends #{send.type}#{on(send)}, but #{length(several)} servers that listen " <>
            "there have no such #{send.kind}: #{servers}" <>
            String.replace_prefix(known, "; it has", "; among them they have")
      end

    at(send, severity, text)
  end

  defp told?(send, ctx) do
    case receiver(send, ctx) do
      :unknown ->
        false

      {:ok, %{protocol: %{}} = server} ->
        send.read? and (certain?(send, server) or wrong?(send, ctx))

      _ ->
        send.read?
    end
  end

  # Whether every message that this can be is one that the protocol has.
  defp certain?(send, server), do: server.module in send.proven

  defp direct?(%{call: %{stack: stack}}), do: match?([_], stack)

  # A call in the code, reached from a function.
  defp place(send), do: {send.from, where(send)}

  # What goes to a topic is compared for each of its servers.
  defp where(%{call: %{stack: stack} = call} = send),
    do: {call.function, call.line, elem(hd(stack), 0), send.topic && send.to}

  # The same call, reached from the function that this one calls.
  defp inner(%{call: %{stack: stack}} = send) do
    case Enum.at(stack, -2) do
      {function, _line} -> {function, where(send)}
      nil -> nil
    end
  end

  defp finding(send, ctx) do
    case receiver(send, ctx) do
      {:ok, %{protocol: nil} = server} ->
        no_protocol(send, inspect(server.module), ctx)

      {:other, name} ->
        no_protocol(send, name, ctx)

      {:ok, _server} when not send.read? ->
        untold(send, ctx, "couldn't read which message #{who(send)} #{sends(send)} here")

      {:ok, server} ->
        cond do
          send.messages[server.module] == [] ->
            undeclared(send, server)

          not certain?(send, server) ->
            known = hint(send.messages[server.module])

            text =
              "couldn't prove that what #{who(send)} #{sends(send)} #{inspect(server.module)} fits"

            untold(send, ctx, text <> String.replace_prefix(known, "; it has", ""))

          true ->
            nil
        end

      :unknown when is_map_key(ctx.broadcasts, send.call.function) ->
        text = "#{who(send)} broadcasts #{send.type} on a topic that no protocol has"
        at(send, if(ctx.opts[:calls] == :all, do: :error, else: :note), text)

      :unknown when send.kind == :info ->
        nil

      :unknown ->
        similar(send, ctx) ||
          untold(send, ctx, "couldn't tell which server #{who(send)} #{sends(send)} #{send.type}")
    end
  end

  defp no_protocol(%{kind: :info}, _name, _ctx), do: nil

  defp no_protocol(send, name, ctx),
    do: untold(send, ctx, "#{who(send)} #{sends(send)} #{name}, which has no protocol")

  # With `calls: :all`, each call has to be compared with something.
  defp untold(send, ctx, text) do
    if ctx.opts[:calls] == :all and send.kind != :info,
      do: at(send, :error, text),
      else: at(send, :note, text)
  end

  defp receiver(%{to: {:other, name}}, _ctx), do: {:other, name}

  defp receiver(%{to: {how, name}} = send, ctx) do
    server = Enum.find(ctx.servers, &(&1.module == name))

    # A server's module may also have functions for another server.
    if how == :own and send.read? and send.messages[name] == [],
      do: with(:unknown <- fitting(send, ctx), do: {:ok, server}),
      else: {:ok, server}
  end

  # A broadcast goes to who listens, whichever server would take it.
  defp receiver(%{call: %{function: function}}, %{broadcasts: broadcasts})
       when is_map_key(broadcasts, function),
       do: :unknown

  defp receiver(send, ctx), do: fitting(send, ctx)

  defp fitting(%{read?: false}, _ctx), do: :unknown

  defp fitting(send, ctx) do
    case Enum.split_with(taking(send, ctx), & &1.protocol) do
      {[server | _], []} -> {:ok, server}
      {[], [server]} -> {:ok, server}
      _ -> :unknown
    end
  end

  defp taking(send, ctx), do: Enum.filter(ctx.servers, &(send.messages[&1.module] != []))

  defp undeclared(send, server) do
    # An event has no name that another could be like.
    known =
      with [] when send.topic != nil <- alike(send, [server]),
           do: Enum.filter(server.messages, &(&1.kind == send.kind))

    severity = if server.strict?, do: :error, else: :warning
    %{code: :undeclared, severity: severity, send: send, server: server, known: known}
  end

  # The receiver isn't known, but the message has the name of a declared one.
  defp similar(send, ctx) do
    with [] <- taking(send, ctx),
         [_ | _] = alike <- alike(send, ctx.servers) do
      text =
        "#{who(send)} #{sends(send)} a server #{send.type}, " <>
          "which no protocol has as a #{send.kind}" <> hint(alike)

      at(send, :warning, text)
    else
      _ -> nil
    end
  end

  defp alike(send, servers) do
    for %{protocol: %{}} = server <- servers,
        message <- server.messages,
        Pattern.first(message.pattern) in send.names,
        do: message
  end

  defp hint([]), do: ""

  defp hint(messages) do
    known = for m <- messages, uniq: true, do: "the #{m.kind} #{Pattern.describe(m.pattern)}"
    "; it has #{Enum.join(known, " and ")}"
  end

  defp who(%{from: from, used: used}), do: "#{name(from)}#{used && used.text}"
  defp name({module, name, arity}), do: "#{inspect(module)}.#{name}/#{arity}"

  defp on(%{topic: nil}), do: ""
  defp on(%{topic: topic}), do: " on the topic #{topic(topic)}"
  defp topic(topic), do: "#{Pattern.describe(topic.key)} in #{inspect(topic.in)}"

  defp sends(%{kind: :info}), do: "sends"
  defp sends(%{kind: :call}), do: "calls"
  defp sends(%{kind: :cast}), do: "casts to"

  defp at(send, severity, text),
    do: %{
      code: :send,
      severity: severity,
      file: send.file,
      line: line(send.call) || 0,
      message: text
    }

  # The line of the function's own code that leads there.
  defp line(%{stack: stack} = call) do
    with [_, _ | _] <- stack, do: elem(Enum.at(stack, -2), 1), else: (_ -> call.line)
  end

  ## Who listens to a topic

  # What a function of a server joins: the topics of ctx.topics by index, or :unread, or the text
  # of one that no protocol has.
  defp joins(ast, {_, name, arity}, copy, ctx) do
    for call <- calls(ast), is_map_key(ctx.joins, call.function) do
      %{id: id, function: function} = call

      asked =
        Macro.prewalk(ast, fn
          {:__block__, [writ_call: %{id: ^id}], [{:{}, _, args}, value]} ->
            topic = topic_of(ctx.joins[function], args)
            Types.aside([Types.ask_all(topic, topic_questions(ctx, copy))], value)

          ast ->
            ast
        end)

      {_, answers} = settle(asked, ctx)

      topics =
        for {topic, index} <- Enum.with_index(ctx.topics),
            answers[{:topic, index}] == :yes,
            do: {topic.in, topic.key}

      %{
        topics: topics,
        name: if(topics == [], do: name(ast, id, copy, ctx), else: nil),
        line: line(call),
        # Another function can be for the clients.
        own?: {name, arity} in @joining
      }
    end
  end

  # The name of a topic, if the code shows it.
  defp name(ast, id, copy, ctx) do
    {_, found} =
      Macro.prewalk(ast, nil, fn
        {:__block__, [writ_call: %{id: ^id, function: function}], [{:{}, _, args}, _]} = ast, _ ->
          case topic_of(ctx.joins[function], args) do
            {place, key} when is_atom(place) and (is_binary(key) or is_atom(key)) ->
              {ast, "#{inspect(Copy.original(key, copy))} in #{inspect(place)}"}

            _ ->
              {ast, nil}
          end

        ast, found ->
          {ast, found}
      end)

    found
  end

  # Compares what a server joins with the topics that its protocol gives it.
  defp joined(%{protocol: nil}, _found, _calls, _ctx), do: []

  defp joined(%{module: module, protocol: protocol, process: process} = server, found, calls, ctx) do
    case Enum.find(ctx.modules, &(&1.name == module)) do
      # One of a dependency isn't read.
      nil ->
        []

      %{path: path} ->
        file = calls[module].file || path
        severity = if server.strict?, do: :error, else: :warning
        joins = Enum.flat_map(found, & &1.joins)
        mine = for topic <- protocol.topics, process in topic.to, do: topic

        undeclared =
          for %{own?: true} = join <- joins,
              text = undeclared_topic(join, mine),
              do: %{
                code: :topic,
                severity: severity,
                file: file,
                line: join.line || 0,
                message:
                  "#{inspect(module)} joins the topic #{text}, which #{protocol.source} doesn't " <>
                    "have for #{process}, so what arrives from it isn't checked"
              }

        # One that couldn't be read can be any of them.
        unread? = Enum.any?(joins, &(&1.topics == [] and &1.name == nil))
        joined = Enum.flat_map(joins, & &1.topics)

        missing =
          for topic <- mine,
              {topic.in, topic.key} not in joined,
              not registers?(module, path, topic) do
            %{
              code: :topic,
              severity: if(unread?, do: :note, else: severity),
              file: protocol.source,
              line: topic.line,
              message: "couldn't find where #{inspect(module)} joins the topic #{topic(topic)}"
            }
          end

        undeclared ++ missing
    end
  end

  defp undeclared_topic(%{topics: [], name: name}, _mine), do: name

  defp undeclared_topic(%{topics: topics}, mine) do
    known? =
      Enum.any?(mine, fn own ->
        Enum.any?(topics, fn {place, key} -> place == own.in and covers?(own.key, key) end)
      end)

    with false <- known?, [{place, key} | _] <- topics do
      topic(%{in: place, key: key})
    else
      _ -> nil
    end
  end

  # A server that has a name in a Registry is registered when it starts.
  defp registers?(module, path, topic) do
    definitions = Beams.at(module, path) || %{}
    bodies = for {_, {_, _, clauses}} <- definitions, {_, _, _, body} <- clauses, do: body

    {_, found?} =
      Macro.prewalk(bodies, false, fn
        {:{}, _, [:via, Registry, {place, _}]} = ast, found? ->
          {ast, found? or place == topic.in}

        # With a value to register.
        {:{}, _, [:via, Registry, {:{}, _, [place, _, _]}]} = ast, found? ->
          {ast, found? or place == topic.in}

        ast, found? ->
          {ast, found?}
      end)

    found?
  end

  ## What a case has to handle

  # What each call can return, by its id: the name to use for it and its outcomes, each as
  # {description, expression}.
  defp answers(ast, copy, ctx) do
    {_, answers} =
      Macro.prewalk(ast, %{}, fn
        {:__block__, [writ_call: %{function: function, id: id}], _} = ast, answers
        when is_map_key(ctx.policies, function) ->
          outcomes =
            for outcome <- ctx.policies[function], do: {describe(outcome), value(outcome, copy)}

          {ast, Map.put(answers, id, {name(function), outcomes})}

        ast, answers ->
          {ast, answers}
      end)

    answers
  end

  defp replies(sends, copy, ctx) do
    for %{call: %{function: function} = call, read?: true} = send <- List.flatten(sends),
        function in @calls,
        {:ok, %{protocol: %{} = protocol, module: module}} <- [receiver(send, ctx)],
        [message] <- [send.messages[module]],
        sizes = Copy.sizes(copy.module),
        into: %{} do
      outcomes =
        for reply <- message.replies, pattern = Protocol.pattern(protocol, reply) do
          {Pattern.describe(pattern), Pattern.value(pattern, copy, sizes)}
        end

      # The function that the case calls, which may only pass the reply on.
      called =
        with {function, _} <- Enum.at(call.stack, -2), do: function, else: (nil -> function)

      {call.id, {name(called), outcomes}}
    end
  end

  defp value({:ok, outcome}, copy), do: {:ok, value(outcome, copy)}
  defp value({:writ_any, :binary}, _copy), do: Types.value(:string)
  defp value({:writ_any, type}, _copy) when type in [:integer, :list], do: Types.value(type)
  defp value({:writ_any, _}, _copy), do: Types.other([@never])
  defp value(literal, copy), do: Copy.literal(literal, copy)

  defp cases(_ast, answers, _ctx) when answers == %{}, do: []

  # Each call gives one of its outcomes or a mark of its own. A case is on an answer when its
  # subject can be that mark and nothing unknown.
  defp cases(ast, answers, ctx) do
    ast =
      put(ast, fn call, args ->
        with {_name, outcomes} <- answers[call.id] do
          values = for {_, value} <- outcomes, do: value

          choices =
            Enum.with_index([mark(call.id) | values], fn value, index -> {index, value} end)

          {args, Types.cases(Types.unknown(), choices)}
        end
      end)

    {ast, _} = settle(ast, ctx)

    for {version, meta, clauses} <- own_cases(ast),
        {_, found} = settle(ask_case(ast, version, answers), ctx),
        found[:known] == :no,
        {id, {name, outcomes}} <- answers,
        found[{:is, id}] in [:yes, :maybe],
        finding <- handled(name, outcomes, id, {meta, clauses}, found, ctx),
        do: finding
  end

  # The cases that the function itself has, not those of functions that it calls.
  defp own_cases(ast) do
    {_, cases} =
      Macro.prewalk(ast, [], fn
        {:case, meta, [_, [do: clauses]]} = ast, cases ->
          clauses = Enum.reject(clauses, fn {:->, at, _} -> at[:writ_id] == :gap end)
          {ast, if(meta[:writ_case], do: [{meta[:version], meta, clauses} | cases], else: cases)}

        ast, cases ->
          {ast, cases}
      end)

    Enum.uniq_by(cases, &elem(&1, 0))
  end

  defp mark(id), do: :"writ answer #{id}"

  defp ask_case(ast, version, answers) do
    Macro.prewalk(ast, fn
      {:case, meta, [subject, [do: clauses]]} = ast ->
        if meta[:version] == version and not Keyword.has_key?(meta, :writ_asked) do
          clauses = Enum.reject(clauses, fn {:->, at, _} -> at[:writ_id] == :gap end)
          heads = for {:->, _, [[head], _]} <- clauses, do: head(head)
          named = Enum.take_while(heads, &(not anything?(&1)))
          marks = for {id, _} <- answers, do: {{:is, id}, [mark(id)]}

          each =
            for {id, {_, outcomes}} <- answers,
                {{_, value}, index} <- Enum.with_index(outcomes),
                {how, heads} <- [all: heads, named: named],
                do: Types.ask(value, heads, {id, index, how})

          Types.aside(
            [Types.ask_all(subject, [{:known, [@never]} | marks]) | each],
            {:case, [{:writ_asked, true} | meta], [subject, [do: clauses]]}
          )
        else
          ast
        end

      ast ->
        ast
    end)
  end

  defp head({:when, _, [pattern, guard]}), do: {:guarded, pattern, guard}
  defp head(pattern), do: pattern

  defp anything?({name, _, context}), do: is_atom(name) and is_atom(context)
  defp anything?(_), do: false

  defp handled(name, outcomes, id, {meta, clauses}, found, ctx) do
    handled =
      outcomes
      |> Enum.with_index()
      |> Enum.group_by(fn {_, index} -> found[{id, index, :all}] end, fn {{text, _}, _} ->
        text
      end)

    missing =
      for texts <- List.wrap(handled[:no] && [handled.no]) do
        text = "#{name} can return #{list(texts)}, but this case doesn't handle #{it(texts)}"
        case_finding(:error, meta, text, ctx)
      end

    unknown =
      for texts <- List.wrap(handled[:maybe] && [handled.maybe]) do
        text = "couldn't check that this case handles #{list(texts)} from #{name}"
        case_finding(:warning, meta, text, ctx)
      end

    missing ++ unknown ++ catch_all(name, outcomes, id, meta, clauses, found, ctx)
  end

  # Cases that a macro such as `if` or `match?` expands to have catch-all clauses that nobody
  # wrote.
  defp catch_all(name, outcomes, id, meta, clauses, found, ctx) do
    with :warn <- ctx.opts[:catch_all],
         false <- Keyword.has_key?(meta, :writ_made),
         {:->, clause, _} <- Enum.find(clauses, fn {:->, _, [[head], _]} -> anything?(head) end),
         false <- Keyword.has_key?(clause, :writ_made),
         [_ | _] = hidden <-
           for(
             {{text, _}, index} <- Enum.with_index(outcomes),
             found[{id, index, :named}] != :yes,
             do: text
           ) do
      text = "only a catch-all clause handles #{list(hidden)} from #{name}"
      [case_finding(:warning, if(clause[:line], do: clause, else: meta), text, ctx)]
    else
      _ -> []
    end
  end

  defp case_finding(severity, meta, message, ctx),
    do: %{
      code: :case,
      severity: severity,
      file: ctx.file,
      line: meta[:line] || 0,
      message: message
    }

  defp it([_]), do: "it"
  defp it(_), do: "them"

  defp list([one]), do: one
  defp list([one, two]), do: "#{one} or #{two}"
  defp list(many), do: Enum.join(Enum.drop(many, -1), ", ") <> ", or " <> List.last(many)

  defp describe({:ok, {:writ_any, _} = any}), do: "{:ok, #{describe(any)}}"
  defp describe({:writ_any, :binary}), do: "any string"
  defp describe({:writ_any, :integer}), do: "any integer"
  defp describe({:writ_any, :list}), do: "any list"
  defp describe({:writ_any, _}), do: "any value"
  defp describe(literal), do: inspect(literal)
end
