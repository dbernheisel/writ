defmodule Writ.Process.Effects do
  @moduledoc false

  # Lists what a server's code does that types can't show: the messages it
  # sends, and whatever makes a message arrive in its own inbox, such as tasks,
  # monitors, timers, and trapped exits. It follows helper functions, and the
  # functions of other modules that were compiled with debug info.

  alias Writ.Protocol.Pattern
  alias Writ.Types.Copy

  @callbacks [
    init: 1,
    handle_call: 3,
    handle_cast: 2,
    handle_info: 2,
    handle_continue: 2,
    terminate: 2
  ]
  @max_depth 8

  @events Map.new(
            [
              broadcast: 3,
              broadcast!: 3,
              local_broadcast: 3,
              broadcast_from: 4,
              broadcast_from!: 4,
              local_broadcast_from: 4
            ],
            &{&1, true}
          )

  # Where these have the message.
  @broadcasts %{
    {:broadcast, 3} => 2,
    {:broadcast, 4} => 2,
    {:broadcast!, 3} => 2,
    {:broadcast!, 4} => 2,
    {:local_broadcast, 3} => 2,
    {:local_broadcast, 4} => 2,
    {:broadcast_from, 4} => 3,
    {:broadcast_from, 5} => 3,
    {:broadcast_from!, 4} => 3,
    {:broadcast_from!, 5} => 3,
    {:local_broadcast_from, 4} => 3,
    {:local_broadcast_from, 5} => 3,
    {:direct_broadcast, 4} => 3,
    {:direct_broadcast, 5} => 3,
    {:direct_broadcast!, 4} => 3,
    {:direct_broadcast!, 5} => 3
  }

  @doc "The effects of all of a server's callbacks."
  def of_module(module) do
    for {name, arity} <- @callbacks,
        {:def, meta, clauses} <- [Copy.definition({module, name, arity})],
        meta[:context] != GenServer,
        {_, _, _, body} <- clauses,
        effect <- of(body, module),
        do: effect
  end

  @doc "The effects of code from a module, in order. It can be a copy made by `Writ.Types.Copy`."
  def of(ast, module) do
    ctx = %{
      module: module,
      seen: MapSet.new(),
      depth: 0,
      origin: nil
    }

    ast |> walk([], ctx) |> Enum.reverse()
  end

  # A copy keeps the call that it put an answer in place of.
  defp walk({:__block__, meta, args}, acc, ctx) when is_list(args) do
    walk(meta[:writ_did] || args, acc, ctx)
  end

  defp walk({{:., _, [mod, fun]}, meta, args} = _call, acc, ctx)
       when is_atom(mod) and is_list(args) do
    line = ctx.origin || meta[:line]

    case catalog(mod, fun, length(args), args) do
      {:spawn, effects} ->
        add(acc, effects, line, mod, fun, args)

      {:effects, effects} ->
        acc = add(acc, effects, line, mod, fun, args)
        Enum.reduce(args, acc, &walk(&1, &2, ctx))

      :none ->
        acc = Enum.reduce(args, acc, &walk(&1, &2, ctx))

        remote(mod, fun, length(args), line, acc, ctx)
    end
  end

  defp walk({:try, _, [blocks]}, acc, ctx) do
    acc = Enum.reduce(blocks, acc, fn {_, body}, acc -> walk(body, acc, ctx) end)
    if blocks[:catch], do: [%{type: :catch, line: ctx.origin, via: nil} | acc], else: acc
  end

  defp walk({name, meta, args}, acc, ctx) when is_atom(name) and is_list(args) do
    acc = Enum.reduce(args, acc, &walk(&1, &2, ctx))

    if Copy.defines?(ctx.module, name, length(args)),
      do: remote(ctx.module, name, length(args), ctx.origin || meta[:line], acc, ctx),
      else: acc
  end

  defp walk({left, _meta, right}, acc, ctx), do: walk(right, walk(left, acc, ctx), ctx)
  defp walk({left, right}, acc, ctx), do: walk(right, walk(left, acc, ctx), ctx)
  defp walk(list, acc, ctx) when is_list(list), do: Enum.reduce(list, acc, &walk(&1, &2, ctx))
  defp walk(_other, acc, _ctx), do: acc

  # A function in another module runs in the calling process, so whatever it
  # sends to self() arrives here. Elixir and OTP are covered by the catalog.
  defp remote(mod, fun, arity, line, acc, ctx) do
    key = {mod, fun, arity}

    if MapSet.member?(ctx.seen, key) or ctx.depth >= @max_depth do
      acc
    else
      via = "#{inspect(mod)}.#{fun}/#{arity}"

      # The module's own functions are named in full in a copy.
      effects =
        for effect <- effects(key, ctx) do
          effect = Map.put(effect, :line, line)

          if mod == ctx.module,
            do: effect,
            else: effect |> Map.update(:via, via, &(&1 || via)) |> Map.put_new(:module, mod)
        end

      Enum.reverse(effects) ++ acc
    end
  end

  # What a function does doesn't depend on who calls it, so it's read once.
  defp effects({mod, _fun, _arity} = key, ctx) do
    with nil <- Process.get({:writ_effects, key}) do
      effects =
        case Copy.definition(key) do
          {kind, _, clauses} when kind in [:def, :defp] ->
            inner = %{
              ctx
              | module: mod,
                seen: MapSet.put(ctx.seen, key),
                depth: ctx.depth + 1,
                origin: 0
            }

            clauses |> Enum.reduce([], &walk(elem(&1, 3), &2, inner)) |> Enum.reverse()

          _ ->
            []
        end

      Process.put({:writ_effects, key}, effects)
      effects
    end
  end

  defp add(acc, effects, line, mod, fun, args) do
    via = "#{inspect(mod)}.#{fun}/#{length(args)}"

    Enum.reduce(effects, acc, fn effect, acc ->
      [effect |> Map.put(:line, line) |> Map.put_new(:via, nil) |> Map.put(:call, via) | acc]
    end)
  end

  ## The catalog of Elixir and OTP functions whose effects reach the inbox

  @spawners [
    {:erlang, :spawn},
    {:erlang, :spawn_link},
    {:erlang, :spawn_opt},
    {Process, :spawn},
    {Task, :start},
    {Task, :start_link},
    {Task, :async_stream},
    {Task.Supervisor, :start_child},
    {Task.Supervisor, :async_stream},
    {Task.Supervisor, :async_stream_nolink},
    {Agent, :start},
    {Agent, :start_link},
    {GenServer, :start},
    {GenServer, :start_link},
    {Supervisor, :start_link},
    {DynamicSupervisor, :start_child}
  ]

  defp catalog(Task, :async, a) when a in [1, 3], do: {:spawn, [%{type: :task, linked?: true}]}

  defp catalog(Task.Supervisor, :async, a) when a in 2..5,
    do: {:spawn, [%{type: :task, linked?: true}]}

  defp catalog(Task.Supervisor, :async_nolink, a) when a in 2..5,
    do: {:spawn, [%{type: :task, linked?: false}]}

  defp catalog(Task, fun, _a)
       when fun in [:await, :await_many, :yield, :yield_many, :ignore, :shutdown],
       do: {:effects, [%{type: :await}]}

  defp catalog(:erlang, :spawn_monitor, _a), do: {:spawn, [%{type: :monitor}]}
  defp catalog(:erlang, :monitor, a) when a in 2..3, do: {:effects, [%{type: :monitor}]}
  defp catalog(Process, :monitor, a) when a in 1..2, do: {:effects, [%{type: :monitor}]}
  defp catalog(Process, :link, 1), do: {:effects, [%{type: :link}]}
  defp catalog(:erlang, :link, 1), do: {:effects, [%{type: :link}]}

  defp catalog(:net_kernel, :monitor_nodes, _a),
    do:
      {:effects,
       [%{type: :expects, message: {:is, :nodeup}}, %{type: :expects, message: {:is, :nodedown}}]}

  defp catalog(Phoenix.PubSub, :subscribe, a) when a in 2..3,
    do: {:effects, [%{type: :expects, message: :any}]}

  defp catalog(mod, fun, _a) when {mod, fun} in [{:erlang, :spawn_link}, {Task, :start_link}],
    do: {:spawn, [%{type: :link}]}

  defp catalog(mod, fun, _a), do: if({mod, fun} in @spawners, do: {:spawn, []}, else: :none)

  defp catalog(mod, fun, arity, args) do
    case {mod, fun, arity, args} do
      {:erlang, :send, a, [dest, message | _]} when a in 2..3 ->
        {:effects, [%{type: :send, kind: :info, dest: dest(dest), message: Pattern.of(message)}]}

      {Process, :send, 3, [dest, message, _]} ->
        {:effects, [%{type: :send, kind: :info, dest: dest(dest), message: Pattern.of(message)}]}

      {m, :cast, 2, [dest, message]} when m in [GenServer, :gen_server] ->
        {:effects, [%{type: :send, kind: :cast, dest: dest(dest), message: Pattern.of(message)}]}

      {m, :call, a, [dest, message | _]} when m in [GenServer, :gen_server] and a in 2..3 ->
        {:effects, [%{type: :send, kind: :call, dest: dest(dest), message: Pattern.of(message)}]}

      {m, :reply, 2, [_from, _reply]} when m in [GenServer, :gen_server] ->
        {:effects, [%{type: :reply}]}

      {Process, :send_after, a, [dest, message | _]} when a in 3..4 ->
        {:effects,
         [
           %{
             type: :send,
             kind: :info,
             dest: dest(dest),
             message: Pattern.of(message),
             timer?: true
           }
         ]}

      {:erlang, :send_after, a, [_time, dest, message | _]} when a in 3..4 ->
        {:effects,
         [
           %{
             type: :send,
             kind: :info,
             dest: dest(dest),
             message: Pattern.of(message),
             timer?: true
           }
         ]}

      {Phoenix.PubSub, fun, a, args} when is_map_key(@broadcasts, {fun, a}) ->
        message = Enum.at(args, @broadcasts[{fun, a}])

        {:effects, [%{type: :send, kind: :info, dest: :unknown, message: Pattern.of(message)}]}

      # One of a Phoenix endpoint.
      {_, fun, a, [_ | _]} when is_map_key(@events, {fun, a}) ->
        [event, payload] = Enum.take(args, -2)

        if endpoint?(mod),
          do:
            {:effects,
             [%{type: :send, kind: :info, dest: :unknown, message: Pattern.event(event, payload)}]},
          else: catalog(mod, fun, arity)

      {:erlang, :start_timer, a, [_time, dest, _message | _]} when a in 3..4 ->
        {:effects,
         [
           %{
             type: :send,
             kind: :info,
             dest: dest(dest),
             message: {:tuple, [{:is, :timeout}, :any, :any]},
             timer?: true
           }
         ]}

      {:timer, fun, 2, [_time, message]} when fun in [:send_after, :send_interval] ->
        {:effects,
         [
           %{
             type: :send,
             kind: :info,
             dest: :self,
             message: Pattern.of(message),
             timer?: true
           }
         ]}

      {:timer, fun, 3, [_time, dest, message]} when fun in [:send_after, :send_interval] ->
        {:effects,
         [
           %{
             type: :send,
             kind: :info,
             dest: dest(dest),
             message: Pattern.of(message),
             timer?: true
           }
         ]}

      {Process, :flag, 2, [:trap_exit, true]} ->
        {:effects, [%{type: :trap_exit}]}

      {:erlang, :process_flag, 2, [:trap_exit, true]} ->
        {:effects, [%{type: :trap_exit}]}

      {m, :flag, 2, _} when m in [Process] ->
        :none

      {:erlang, :process_flag, 2, _} ->
        :none

      {m, :demonitor, 2, [_ref, opts]} when m in [Process, :erlang] ->
        if is_list(opts) and :flush in opts,
          do: {:effects, [%{type: :demonitor_flush}]},
          else: :none

      _ ->
        catalog(mod, fun, arity)
    end
  end

  defp endpoint?(module) do
    Code.ensure_loaded?(module) and
      Phoenix.Endpoint in List.flatten(
        Keyword.get_values(module.module_info(:attributes), :behaviour)
      )
  end

  defp dest({{:., _, [:erlang, :self]}, _, []}), do: :self
  defp dest(atom) when is_atom(atom) and atom != nil, do: {:module, atom}
  defp dest(_), do: :unknown
end
