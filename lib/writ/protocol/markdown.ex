defmodule Writ.Protocol.Markdown do
  @moduledoc false

  # Reads a protocol written as Markdown tables. Every cell has a fixed
  # meaning; anything that does not fit is reported with its line number
  # instead of being guessed at.

  alias Writ.Protocol
  alias Writ.Protocol.{Finding, Pattern, States, Steps}

  @ident "[a-z][a-z0-9_]*"
  @arrow ~r/\s*(?:→|->)\s*/
  @aliases %{"behavior" => "transitions", "finished_when" => "finished"}
  @states_of "states_of_"
  @sections ~w(processes tasks messages topics decisions patterns transitions finished)

  def parse(source, markdown) do
    lines =
      markdown
      |> String.split(~r/\R/)
      |> Enum.with_index(1)
      |> visible_lines()

    case Enum.drop_while(lines, fn {text, _} -> String.trim(text) == "" end) do
      [{"# " <> name, _} | rest] ->
        sections = sections(rest)

        {protocol, errors} =
          {%Protocol{name: String.trim(name), source: source}, []}
          |> section(sections, "processes", &processes/3)
          |> section(sections, "tasks", &tasks/3)
          |> section(sections, "messages", &messages/3)
          |> section(sections, "topics", &topics/3)
          |> section(sections, "decisions", &decisions/3)
          |> section(sections, "patterns", &patterns/3)
          |> states_sections(sections)
          |> section(sections, "transitions", &transitions/3)
          |> section(sections, "finished", &finished/3)

        errors =
          errors ++
            unknown_sections(sections, source) ++
            required(sections, source) ++ stray(rest, source)

        errors = if errors == [], do: validate(protocol), else: errors

        case errors do
          [] -> {:ok, protocol}
          errors -> {:error, Enum.sort_by(errors, &(&1.line || 0))}
        end

      _ ->
        {:error,
         [
           Finding.error(
             :invalid_source,
             "expected a protocol heading such as # Checkout",
             source,
             1
           )
         ]}
    end
  end

  ## Sections

  defp sections(lines) do
    {sections, current} =
      Enum.reduce(lines, {[], nil}, fn {text, number} = line, {done, current} ->
        case String.trim(text) do
          "## " <> name ->
            key = name |> String.trim() |> String.downcase() |> String.replace(~r/\s+/, "_")
            {close(done, current), {Map.get(@aliases, key, key), number, []}}

          _ when current == nil ->
            {done, nil}

          _ ->
            {key, start, rows} = current
            {done, {key, start, [line | rows]}}
        end
      end)

    sections |> close(current) |> Enum.reverse()
  end

  defp close(done, nil), do: done
  defp close(done, {key, start, rows}), do: [{key, start, Enum.reverse(rows)} | done]

  defp section({protocol, errors}, sections, key, fun) do
    case Enum.filter(sections, &(elem(&1, 0) == key)) do
      [] ->
        {protocol, errors}

      [{_, start, rows}] ->
        {protocol, new} = fun.(protocol, rows, start)
        {protocol, errors ++ new}

      [_, {_, start, _} | _] ->
        finding =
          Finding.error(
            :invalid_source,
            "the #{key} section appears twice",
            protocol.source,
            start
          )

        {protocol, errors ++ [finding]}
    end
  end

  defp unknown_sections(sections, source) do
    for {key, start, _} <- sections,
        key not in @sections,
        not String.starts_with?(key, @states_of) do
      Finding.error(
        :invalid_source,
        "unknown section #{inspect(key)}; expected Processes, Tasks, Messages, Topics, Decisions, Patterns, States of a process, Transitions, or Finished",
        source,
        start
      )
    end
  end

  defp stray(lines, source) do
    headings =
      for {"# " <> _ = heading, number} <- lines do
        text = "a file has one protocol, so #{inspect(heading)} needs a file of its own"
        Finding.error(:invalid_source, text, source, number)
      end

    with {text, number} <- Writ.Markdown.loose(lines) do
      [Finding.error(:invalid_table, Writ.Markdown.not_a_row(text), source, number) | headings]
    else
      nil -> headings
    end
  end

  defp required(sections, source) do
    keys = Enum.map(sections, &elem(&1, 0))

    for key <- ~w(processes messages transitions), key not in keys do
      Finding.error(:invalid_source, "missing the #{String.capitalize(key)} section", source)
    end
  end

  ## Tables

  defp table(rows, columns, source, start) do
    pipes = Enum.filter(rows, fn {text, _} -> String.starts_with?(String.trim(text), "|") end)

    case pipes do
      [{head, line}, {divider, _} | data] ->
        header =
          head |> cells() |> Enum.map(&(&1 |> String.downcase() |> String.replace(~r/\s+/, "_")))

        dividers = cells(divider)

        cond do
          header != columns ->
            {:error,
             Finding.error(:invalid_table, "expected columns #{titles(columns)}", source, line)}

          length(dividers) != length(columns) or
              not Enum.all?(dividers, &Regex.match?(~r/\A:?-{3,}:?\z/, &1)) ->
            {:error,
             Finding.error(
               :invalid_table,
               "expected a separator row under the header",
               source,
               line
             )}

          true ->
            {:ok, Enum.map(data, fn {text, number} -> {cells(text), number} end)}
        end

      _ ->
        {:error,
         Finding.error(
           :invalid_table,
           "expected a table with columns #{titles(columns)}",
           source,
           start
         )}
    end
  end

  defp header(rows) do
    case Enum.find(rows, fn {text, _} -> String.starts_with?(String.trim(text), "|") end) do
      nil ->
        []

      {text, _} ->
        text |> cells() |> Enum.map(&(&1 |> String.downcase() |> String.replace(~r/\s+/, "_")))
    end
  end

  defp titles(columns),
    do:
      columns
      |> Enum.map(&(&1 |> String.replace("_", " ") |> String.capitalize()))
      |> Enum.join(", ")

  defp rows(protocol, rows, start, columns, fun) do
    case table(rows, columns, protocol.source, start) do
      {:error, finding} ->
        {protocol, [finding]}

      {:ok, data} ->
        Enum.reduce(data, {protocol, []}, fn {cells, line}, {protocol, errors} ->
          result =
            if length(cells) == length(columns),
              do: fun.(protocol, cells, line),
              else: {:error, "wrong number of cells"}

          case result do
            {:ok, protocol} ->
              {protocol, errors}

            {:error, message} ->
              {protocol, errors ++ [Finding.error(:invalid_row, message, protocol.source, line)]}
          end
        end)
    end
  end

  defp processes(protocol, rows, start) do
    rows(protocol, rows, start, ~w(process kind states starts_in), fn protocol,
                                                                      [
                                                                        name,
                                                                        kind,
                                                                        states,
                                                                        initial
                                                                      ],
                                                                      line ->
      with {:ok, name} <- ident(name, "process"),
           :ok <- fresh(protocol.processes, name, "process"),
           {:ok, kind} <- choice(kind, ~w(server client), "kind"),
           {:ok, states} <- list(states, "state"),
           {:ok, initial} <- ident(initial, "state") do
        cond do
          :stopped in states ->
            {:error,
             "stopped means that a process has ended, so give the state another name; " <>
               "a transition that ends the process has stop as its Next"}

          initial not in states ->
            {:error, "#{name} starts in #{initial}, which is not one of its states"}

          true ->
            process = %{name: name, kind: kind, states: states, initial: initial, line: line}

            {:ok,
             %{
               protocol
               | processes: Map.put(protocol.processes, name, process),
                 order: protocol.order ++ [name]
             }}
        end
      end
    end)
  end

  defp tasks(protocol, rows, start) do
    rows(protocol, rows, start, ~w(task owner results can_crash), fn protocol,
                                                                     [name, owner, results, crash],
                                                                     line ->
      with {:ok, name} <- ident(name, "task"),
           :ok <- fresh(protocol.tasks, name, "task"),
           :ok <- fresh(protocol.processes, name, "process"),
           {:ok, owner} <- ident(owner, "process"),
           {:ok, results} <- list(results, "result"),
           {:ok, crash} <- choice(crash, ~w(yes no), "can crash") do
        task = %{name: name, owner: owner, results: results, crash?: crash == :yes, line: line}
        {:ok, %{protocol | tasks: Map.put(protocol.tasks, name, task)}}
      end
    end)
  end

  defp messages(protocol, rows, start) do
    pattern? = "pattern" in header(rows)

    columns =
      if pattern?,
        do: ~w(message kind from to pattern replies),
        else: ~w(message kind from to replies)

    rows(protocol, rows, start, columns, fn protocol, cells, line ->
      {pattern, [name, kind, from, to, replies]} =
        if pattern?, do: List.pop_at(cells, 4), else: {"", cells}

      with {:ok, name} <- ident(name, "message"),
           :ok <-
             if(name == :nothing,
               do: {:error, "a message can't be named nothing, which has a meaning in Send"},
               else: :ok
             ),
           :ok <- fresh(protocol.messages, name, "message"),
           :ok <- fresh(protocol.tasks, name, "task"),
           {:ok, kind} <- choice(kind, ~w(call cast info), "kind"),
           {:ok, from} <- list(from, "sender"),
           {:ok, to} <- ident(to, "receiver"),
           {:ok, replies} <- replies(kind, replies),
           {:ok, pattern} <-
             if(pattern == "", do: {:ok, Pattern.named(name)}, else: Pattern.parse(pattern)) do
        message = %{
          name: name,
          kind: kind,
          from: from,
          to: to,
          replies: replies,
          line: line,
          decision: nil,
          pattern: pattern
        }

        {:ok, %{protocol | messages: Map.put(protocol.messages, name, message)}}
      end
    end)
  end

  defp replies(:call, text) do
    with {:ok, replies} <- list(text, "reply") do
      case Enum.filter(replies, &(&1 in [:later, :exit])) do
        [] ->
          {:ok, replies}

        [name | _] ->
          {:error, "a reply can't be named #{name}, which has a meaning in Transitions"}
      end
    end
  end

  defp replies(_kind, ""), do: {:ok, []}
  defp replies(_kind, _text), do: {:error, "only call messages have replies"}

  # `In` is the PubSub, the Registry, or the scope of :pg that has the topic.
  defp topics(protocol, rows, start) do
    rows(protocol, rows, start, ~w(topic in to), fn protocol, [key, name, to], line ->
      with {:ok, key} <- Pattern.parse_topic(key),
           {:ok, name} <- topic_place(name),
           {:ok, to} <- list(to, "receiver") do
        if Enum.any?(protocol.topics, &(&1.key == key and &1.in == name)) do
          {:error, "this topic is already declared; list all its receivers in one row"}
        else
          topic = %{key: key, in: name, to: to, line: line}
          {:ok, %{protocol | topics: protocol.topics ++ [topic]}}
        end
      end
    end)
  end

  defp topic_place(text) do
    case Pattern.parse(text) do
      {:ok, {:is, name}} when is_atom(name) and name != nil ->
        {:ok, name}

      _ ->
        {:error,
         "In must be the name of a PubSub or Registry, such as MyApp.PubSub, or a scope of :pg, such as :pg"}
    end
  end

  defp decisions(protocol, rows, start) do
    columns = ~w(decision policy kind from to)

    rows(protocol, rows, start, columns, fn protocol, [name, policy, kind, from, to], line ->
      with {:ok, name} <- ident(name, "decision"),
           :ok <- fresh(protocol.decisions, name, "decision"),
           :ok <- fresh(protocol.messages, name, "message"),
           {:ok, kind} <- choice(kind, ~w(cast info), "kind"),
           {:ok, from} <- list(from, "sender"),
           {:ok, to} <- ident(to, "receiver"),
           {:ok, policy} <- policy(policy),
           {:ok, outcomes} <- outcomes(policy, name) do
        decision = %{
          name: name,
          policy: policy,
          kind: kind,
          from: from,
          to: to,
          outcomes: outcomes,
          line: line
        }

        Enum.reduce_while(outcomes, {:ok, protocol}, fn outcome, {:ok, protocol} ->
          if Map.has_key?(protocol.messages, outcome) do
            {:halt,
             {:error, "outcome #{outcome} of #{name} clashes with a message of the same name"}}
          else
            message = %{
              name: outcome,
              kind: kind,
              from: from,
              to: to,
              replies: [],
              line: line,
              decision: name,
              pattern: Pattern.named(outcome)
            }

            {:cont, {:ok, %{protocol | messages: Map.put(protocol.messages, outcome, message)}}}
          end
        end)
        |> case do
          {:ok, protocol} ->
            {:ok, %{protocol | decisions: Map.put(protocol.decisions, name, decision)}}

          error ->
            error
        end
      end
    end)
  end

  defp policy(text) do
    if text =~ ~r/\A[A-Z][A-Za-z0-9_]*(\.[A-Z][A-Za-z0-9_]*)*\z/,
      do: {:ok, Module.concat([text])},
      else: {:error, "expected a policy module name such as SalesTaxPolicy"}
  end

  # Every value the decision declares, and every other status it can return,
  # becomes a message the receiver must handle. Statuses are shared by all
  # decisions, so their messages carry the decision's name.
  defp outcomes(policy, name) do
    with {:module, _} <- Code.ensure_compiled(policy),
         true <- function_exported?(policy, :__writ_statuses__, 0) do
      case Keyword.fetch(policy.__writ_decisions__(), name) do
        {:ok, {:scalar, {:enum, members}}} -> {:ok, members ++ statuses(policy, name)}
        {:ok, {:scalar, :boolean}} -> {:ok, [true, false] ++ statuses(policy, name)}
        {:ok, _} -> {:error, "#{inspect(policy)}.#{name} is not an enum or boolean decision"}
        :error -> {:error, "#{inspect(policy)} has no decision #{name}"}
      end
    else
      _ -> {:error, "#{inspect(policy)} is not a compiled Writ policy"}
    end
  end

  defp statuses(policy, name),
    do: Enum.map(policy.__writ_statuses__()[name], &status_message(name, &1))

  defp status_message(decision, status), do: :"#{decision} → #{status}"

  # | Name | Pattern |, for a reply or a task's result.
  defp patterns(protocol, rows, start) do
    known =
      Enum.flat_map(protocol.messages, fn {_, m} -> m.replies end) ++
        Enum.flat_map(protocol.tasks, fn {_, t} -> t.results end)

    rows(protocol, rows, start, ~w(name pattern), fn protocol, [name, pattern], _line ->
      with {:ok, name} <- ident(name, "reply or result"),
           :ok <-
             if(name in known,
               do: :ok,
               else: {:error, "#{name} is not a reply or a task's result"}
             ),
           :ok <- fresh(protocol.patterns, name, "pattern"),
           {:ok, pattern} <- Pattern.parse(pattern) do
        {:ok, %{protocol | patterns: Map.put(protocol.patterns, name, pattern)}}
      end
    end)
  end

  defp states_sections(acc, sections) do
    for {@states_of <> name = key, _, _} <- Enum.uniq_by(sections, &elem(&1, 0)), reduce: acc do
      acc -> section(acc, sections, key, &states(&1, &2, &3, name))
    end
  end

  # | State | field | another.field |, whose cells say what the field holds in
  # that state: nil, set for anything else, a value, or _ when it doesn't matter.
  defp states(protocol, rows, start, name) do
    columns = header(rows)

    with ["state", _ | _] <- columns,
         %{kind: :server} = process <-
           Enum.find_value(protocol.processes, fn {key, p} -> Atom.to_string(key) == name && p end) do
      {%{table: found}, errors} =
        rows(Map.put(protocol, :table, []), rows, start, columns, fn acc, [state | cells], line ->
          with {:ok, state} <- ident(state, "state"),
               :ok <-
                 if(state in [:impossible | process.states],
                   do: :ok,
                   else:
                     {:error,
                      "#{name} has no state #{state}; use impossible for what can't happen"}
                 ),
               {:ok, cells} <- held(cells) do
            {:ok, %{acc | table: acc.table ++ [{state, cells, line}]}}
          end
        end)

      table = States.new(process.name, columns |> tl() |> Enum.map(&field/1), found, start)

      problems =
        if errors == [],
          do:
            for(
              {line, text} <- States.problems(table),
              do: Finding.error(:invalid_states, text, protocol.source, line)
            ),
          else: []

      {%{protocol | states: Map.put(protocol.states, process.name, table)}, errors ++ problems}
    else
      [_ | _] ->
        text = "expected the column State and one for each field that the state depends on"
        {protocol, [Finding.error(:invalid_table, text, protocol.source, start)]}

      _ ->
        {protocol,
         [
           Finding.error(
             :invalid_source,
             "#{name} is not a server in Processes",
             protocol.source,
             start
           )
         ]}
    end
  end

  # The whole of the server's data is self.
  defp field("self"), do: []
  defp field(name), do: name |> String.split(".") |> Enum.map(&String.to_atom/1)

  defp held(cells) do
    cells =
      Enum.map(cells, fn
        text when text in ["_", "*"] -> {:ok, :any}
        "set" -> {:ok, :set}
        text -> with({:ok, name} <- ident(text, "value"), do: {:ok, holds(name)})
      end)

    if Enum.all?(cells, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(cells, &elem(&1, 1))},
      else:
        {:error, "expected nil, set, a type such as pid, a value such as open, or _ in each cell"}
  end

  defp holds(name), do: if(name in Writ.Types.types(), do: {:type, name}, else: {:is, name})

  ## Transitions

  # | Process | In | On | Reply | Send | Next |
  defp transitions(protocol, rows, start) do
    columns = ~w(process in on reply send next)

    {protocol, errors} =
      rows(protocol, rows, start, columns, fn protocol,
                                              [process, states, on, reply, send, next],
                                              line ->
        with {:ok, process} <- ident(process, "process"),
             {:ok, states} <- states_cell(states, protocol, process),
             {:ok, trigger} <- on_cell(on, protocol),
             {:ok, replies} <- reply_cell(reply, process),
             {:ok, effects} <- send_cell(send, protocol),
             {:ok, next} <- next_cell(next) do
          actions =
            replies ++
              Enum.map(effects, &with_subject(&1, process)) ++ next_action(next, process)

          rule = %{
            id: length(protocol.rules),
            process: process,
            states: states,
            trigger: trigger,
            actions: actions,
            line: line
          }

          {:ok, %{protocol | rules: protocol.rules ++ [rule]}}
        end
      end)

    {protocol, errors}
  end

  defp states_cell("*", protocol, process) do
    case protocol.processes[process] do
      nil -> {:error, "unknown process #{process}"}
      %{states: states} -> {:ok, states}
    end
  end

  defp states_cell(text, _protocol, _process), do: list(text, "state")

  # Semicolon-separated: a bare reply answers the call being received, and
  # `later` keeps its caller waiting. CALL → REPLY answers every caller still
  # waiting on that call, whichever transition it arrived in.
  defp reply_cell(text, _process) when text in ["", "-", "—"], do: {:ok, []}

  defp reply_cell(text, process) do
    text
    |> String.split(~r/\s*;\s*/, trim: true)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case reply_item(String.split(part, @arrow), process) do
        {:ok, action} -> {:cont, {:ok, acc ++ [action]}}
        error -> {:halt, error}
      end
    end)
  end

  defp reply_item([replies], process) do
    with {:ok, replies} <- list(replies, "reply"), do: {:ok, {:reply, process, replies}}
  end

  defp reply_item([call, replies], process) do
    with {:ok, call} <- ident(call, "message"),
         {:ok, replies} <- list(replies, "reply"),
         do: {:ok, {:answer, process, call, replies}}
  end

  defp reply_item(_parts, _process),
    do: {:error, "expected REPLY, later, or CALL → REPLY in Reply"}

  # Empty: the process acts on its own. A message: it receives the message.
  # message → reply: the reply to a call it made. task → result or task →
  # crash: a task it started has ended. A bare task name accepts any result.
  # decision → outcome: it receives that outcome of a policy decision.
  defp on_cell(text, _protocol) when text in ["", "-", "—"], do: {:ok, :spontaneous}

  defp on_cell(text, protocol) do
    case String.split(text, @arrow) do
      [name] ->
        with {:ok, name} <- ident(name, "message or task") do
          if Map.has_key?(protocol.tasks, name),
            do: {:ok, {:finish, name, :any}},
            else: {:ok, {:receive, name}}
        end

      [name, outcome] ->
        with {:ok, name} <- ident(name, "message or task"),
             {:ok, outcomes} <- list(outcome, "result") do
          cond do
            Map.has_key?(protocol.decisions, name) ->
              decision_trigger(protocol.decisions[name], outcomes)

            Map.has_key?(protocol.tasks, name) and outcomes == [:crash] ->
              {:ok, {:crash, name}}

            Map.has_key?(protocol.tasks, name) ->
              {:ok, {:finish, name, outcomes}}

            true ->
              {:ok, {:reply, name, outcomes}}
          end
        end

      _ ->
        {:error,
         "expected MESSAGE, MESSAGE → REPLY, TASK → RESULT, TASK → crash, or DECISION → OUTCOME in On"}
    end
  end

  defp decision_trigger(decision, [outcome]) do
    message =
      Enum.find([outcome, status_message(decision.name, outcome)], &(&1 in decision.outcomes))

    if message,
      do: {:ok, {:receive, message}},
      else: {:error, "#{decision.name} never returns #{outcome}"}
  end

  defp decision_trigger(decision, _outcomes),
    do: {:error, "write one row for each outcome of #{decision.name}"}

  # Comma-separated effects: MESSAGE → PROCESS sends (or calls, for a call
  # message), A or B → PROCESS sends one of them, DECISION → PROCESS sends the
  # decision's outcome, and a bare TASK starts the task.
  defp send_cell(text, protocol) do
    text
    |> String.split(~r/\s*[,;]\s*/, trim: true)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case send_item(part, protocol) do
        {:ok, effect} -> {:cont, {:ok, acc ++ [effect]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, effects} ->
        {calls, others} = Enum.split_with(effects, &match?({:call, _, _}, &1))

        if length(calls) > 1,
          do: {:error, "call one process per transition"},
          else: {:ok, others ++ calls}

      error ->
        error
    end
  end

  defp send_item(text, protocol) do
    case String.split(text, @arrow) do
      [task] ->
        with {:ok, task} <- ident(task, "task") do
          if Map.has_key?(protocol.tasks, task),
            do: {:ok, {:start, task}},
            else: {:error, "#{task} is not a task; write MESSAGE → PROCESS to send a message"}
        end

      [what, to] ->
        with {:ok, names} <- list(what, "message"),
             {:ok, to} <- ident(to, "process") do
          kinds = Enum.map(names, &kind(protocol, &1))
          # Whether it sends then depends on data that the protocol doesn't have.
          kinds =
            if length(names) > 1,
              do:
                Enum.reject(Enum.zip(names, kinds), &(&1 == {:nothing, :unknown}))
                |> Enum.map(&elem(&1, 1)),
              else: kinds

          cond do
            names == [hd(names)] and Map.has_key?(protocol.decisions, hd(names)) ->
              {:ok, {:decision, hd(names), to}}

            :unknown in kinds ->
              {:error,
               "unknown message #{Enum.find(names, &(kind(protocol, &1) == :unknown and &1 != :nothing)) || :nothing}"}

            :call in kinds and length(names) > 1 ->
              {:error, "a call cannot be one of several choices"}

            kinds == [:call] ->
              {:ok, {:call, to, hd(names)}}

            true ->
              {:ok, {:send, names, to}}
          end
        end

      _ ->
        {:error, "expected MESSAGE → PROCESS or TASK in Send"}
    end
  end

  defp kind(protocol, name) do
    case protocol.messages[name] do
      nil -> :unknown
      %{kind: kind} -> kind
    end
  end

  defp with_subject({:start, task}, p), do: {:start, p, task}
  defp with_subject({:send, names, to}, p), do: {:send, p, names, to}
  defp with_subject({:call, to, name}, p), do: {:call, p, to, name}
  defp with_subject({:decision, name, to}, p), do: {:decision, p, name, to}

  defp next_cell(text) when text in ["", "-", "—"], do: {:ok, :stay}
  defp next_cell(text), do: list(text, "state")

  defp next_action(:stay, _p), do: []
  defp next_action([:stop], p), do: [{:stop, p}]
  defp next_action([state], p), do: [{:become, p, state}]
  # Which one depends on data that the protocol doesn't have.
  defp next_action(states, p),
    do: [{:choose, p, Enum.map(states, &if(&1 == :stop, do: {:stop, p}, else: {:become, p, &1}))}]

  # | Process | In |
  defp finished(protocol, rows, start) do
    rows(protocol, rows, start, ~w(process in), fn protocol, [process, states], line ->
      with {:ok, process} <- ident(process, "process"),
           {:ok, states} <- list(states, "state") do
        goal = %{process: process, states: states, line: line}
        {:ok, %{protocol | finished: protocol.finished ++ [goal]}}
      end
    end)
  end

  ## Cross-reference checks

  defp validate(%Protocol{} = p) do
    tasks =
      for {_, task} <- p.tasks, not Map.has_key?(p.processes, task.owner) do
        Finding.error(
          :unknown_process,
          "task #{task.name} is owned by unknown process #{task.owner}",
          p.source,
          task.line
        )
      end

    messages =
      for {_, message} <- p.messages,
          process <- Enum.uniq([message.to | message.from]),
          not Map.has_key?(p.processes, process) do
        Finding.error(
          :unknown_process,
          "#{message.name} names unknown process #{process}",
          p.source,
          message.line
        )
      end

    topics =
      for topic <- p.topics, process <- topic.to do
        cond do
          not Map.has_key?(p.processes, process) ->
            "topic #{Pattern.describe(topic.key)} names unknown process #{process}"

          not Enum.any?(p.messages, fn {_, message} -> message.to == process end) ->
            "topic #{Pattern.describe(topic.key)} goes to #{process}, but no message does"

          true ->
            nil
        end
        |> then(&(&1 && Finding.error(:invalid_topic, &1, p.source, topic.line)))
      end
      |> Enum.reject(&is_nil/1)

    goals =
      for goal <- p.finished, error <- states_error(p, goal.process, goal.states) do
        Finding.error(:unknown_state, error, p.source, goal.line)
      end

    tasks ++
      messages ++
      topics ++
      goals ++ Enum.flat_map(p.rules, &validate_rule(p, &1)) ++ ambiguous(p) ++ alike(p)
  end

  defp validate_rule(p, rule) do
    process = p.processes[rule.process]
    received = with {:receive, m} <- rule.trigger, do: m, else: (_ -> nil)
    call? = match?(%{kind: :call}, received && p.messages[received])
    replies = for {:reply, _, r} <- rule.actions, do: r
    answered = for {:answer, _, m, _} <- rule.actions, do: m

    reply_errors =
      cond do
        call? and replies == [] and received not in answered ->
          [
            "#{received} is a call, so fill in the Reply, with later to answer it in another transition"
          ]

        length(replies) > 1 or (replies != [] and received in answered) or
            answered != Enum.uniq(answered) ->
          ["a transition can answer each call once"]

        not call? and replies != [] ->
          ["only a transition that receives a call can reply"]

        true ->
          []
      end

    stop_errors =
      if :stopped in Steps.nexts(rule, nil) and
           Enum.any?(rule.actions, &match?({:call, _, _, _}, &1)),
         do: ["a process cannot call and stop in the same transition"],
         else: []

    errors =
      states_error(p, rule.process, rule.states) ++
        trigger_errors(p, rule, process) ++
        reply_errors ++ actions_errors(p, rule.actions, call?, received) ++ stop_errors

    for error <- errors, do: Finding.error(:invalid_rule, error, p.source, rule.line)
  end

  defp trigger_errors(_p, _rule, nil), do: []

  defp trigger_errors(p, rule, process) do
    case rule.trigger do
      :spontaneous ->
        if process.kind == :server,
          do: ["#{rule.process} is a server, so fill in what it acts On"],
          else: []

      {:receive, message} ->
        case p.messages[message] do
          nil -> ["unknown message or task #{message}"]
          %{to: to} when to != rule.process -> ["#{message} goes to #{to}, not #{rule.process}"]
          _ -> []
        end

      {:reply, message, replies} ->
        case p.messages[message] do
          nil ->
            ["unknown message or task #{message}"]

          %{kind: kind} when kind != :call ->
            ["#{message} is a #{kind}, so nothing replies to it"]

          m ->
            cond do
              rule.process not in m.from ->
                ["#{rule.process} never calls with #{message}"]

              (unknown = replies -- [:exit | m.replies]) != [] ->
                ["#{message} cannot reply #{Enum.join(unknown, " or ")}"]

              true ->
                []
            end
        end

      {:crash, task} ->
        task_trigger(p, rule, task, :crash)

      {:finish, task, results} ->
        task_trigger(p, rule, task, results)
    end
  end

  defp actions_errors(p, actions, call?, received) do
    Enum.flat_map(actions, fn
      {:send, from, names, to} ->
        Enum.flat_map(names -- [:nothing], fn name ->
          case p.messages[name] do
            %{to: ^to} = m ->
              if from in m.from, do: [], else: ["#{from} is not a sender of #{name}"]

            m ->
              ["#{name} goes to #{m.to}, not #{to}"]
          end
        end)

      {:decision, from, name, to} ->
        case p.decisions[name] do
          %{to: ^to} = d ->
            if from in d.from, do: [], else: ["#{from} is not a sender of #{name}"]

          d ->
            ["#{name} goes to #{d.to}, not #{to}"]
        end

      {:call, from, to, name} ->
        case p.messages[name] do
          _ when from == to ->
            ["#{from} cannot call itself; GenServer.call to self always exits"]

          %{to: ^to} = m ->
            if from in m.from, do: [], else: ["#{from} is not a sender of #{name}"]

          m ->
            ["#{name} goes to #{m.to}, not #{to}"]
        end

      {:reply, _, replies} ->
        declared = if call?, do: [:later | p.messages[received].replies], else: replies

        case replies -- declared do
          [] -> []
          unknown -> ["#{received} cannot reply #{Enum.join(unknown, " or ")}"]
        end

      {:answer, from, name, replies} ->
        case p.messages[name] do
          %{kind: :call, to: ^from} = m ->
            case replies -- m.replies do
              [] -> []
              unknown -> ["#{name} cannot reply #{Enum.join(unknown, " or ")}"]
            end

          _ ->
            ["#{name} is not a call that #{from} receives, so it can't answer it"]
        end

      {:start, from, task} ->
        case p.tasks[task] do
          %{owner: ^from} -> []
          t -> ["#{task} is owned by #{t.owner}"]
        end

      {:choose, _, choices} ->
        actions_errors(p, choices, call?, received)

      {:become, process, state} ->
        states_error(p, process, [state])

      _ ->
        []
    end)
  end

  defp task_trigger(p, rule, task, results) do
    case p.tasks[task] do
      %{owner: owner} when owner != rule.process ->
        ["#{task} reports to #{owner}, not #{rule.process}"]

      %{crash?: false} when results == :crash ->
        ["#{task} cannot crash; set Can crash to yes"]

      t when is_list(results) ->
        case results -- t.results do
          [] -> []
          unknown -> ["#{task} cannot finish with #{Enum.join(unknown, " or ")}"]
        end

      _ ->
        []
    end
  end

  defp states_error(p, process, states) do
    case p.processes[process] do
      nil ->
        ["unknown process #{process}"]

      %{states: known} ->
        case states -- known do
          [] -> []
          unknown -> ["#{process} has no state #{Enum.join(unknown, " or ")}"]
        end
    end
  end

  # A clause has to be able to tell two messages apart, and a caller two
  # replies. Names without a pattern always differ.
  defp alike(p) do
    messages =
      for {_, group} <- Enum.group_by(Map.values(p.messages), &{&1.to, &1.kind}),
          {a, b} <- pairs(Enum.sort_by(group, & &1.line)),
          a.pattern != Pattern.named(a.name) or b.pattern != Pattern.named(b.name),
          Pattern.overlap?(a.pattern, b.pattern),
          do: {b.line, "#{a.name} and #{b.name} have patterns that match the same message"}

    replies =
      for {_, m} <- p.messages,
          {a, b} <- pairs(m.replies),
          is_map_key(p.patterns, a) or is_map_key(p.patterns, b),
          Pattern.overlap?(Protocol.pattern(p, a), Protocol.pattern(p, b)),
          do: {m.line, "the replies #{a} and #{b} have patterns that match the same value"}

    for {line, text} <- Enum.uniq(messages ++ replies),
        do: Finding.error(:ambiguous_pattern, text, p.source, line)
  end

  defp pairs([]), do: []
  defp pairs([first | rest]), do: Enum.map(rest, &{first, &1}) ++ pairs(rest)

  # A server may have several rows for one trigger in one state when each is an
  # outcome of its own, with another reply, next state, or call. Two rows for
  # the same outcome are a mistake: one of them says something else about it.
  defp ambiguous(p) do
    for rule <- p.rules,
        match?(%{kind: :server}, p.processes[rule.process]),
        state <- rule.states,
        key <- trigger_keys(rule.trigger),
        outcome <- outcomes_of(rule, state) do
      {{rule.process, state, key, outcome}, rule}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn
      {_, [_]} ->
        []

      {{process, state, key, _outcome}, [first | rest]} ->
        for rule <- rest do
          Finding.error(
            :ambiguous_rule,
            "#{process} already has a transition #{describe_key(key)} in #{state} with the same outcome, on line #{first.line}",
            p.source,
            rule.line
          )
        end
    end)
    |> Enum.uniq_by(& &1.line)
  end

  defp outcomes_of(rule, state) do
    replies =
      Enum.find_value(
        rule.actions,
        [nil],
        &with({:reply, _, replies} <- &1, do: replies, else: (_ -> nil))
      )

    call =
      Enum.find_value(
        rule.actions,
        &with({:call, _, to, name} <- &1, do: {to, name}, else: (_ -> nil))
      )

    for reply <- replies, next <- Steps.nexts(rule, state), do: {reply, next, call}
  end

  defp trigger_keys({:receive, m}), do: [{:receive, m}]
  defp trigger_keys({:crash, t}), do: [{:crash, t}]
  defp trigger_keys({:finish, t, :any}), do: [{:finish, t, :any}]
  defp trigger_keys({:finish, t, results}), do: Enum.map(results, &{:finish, t, &1})
  defp trigger_keys({:reply, m, replies}), do: Enum.map(replies, &{:reply, m, &1})
  defp trigger_keys(_), do: []

  defp describe_key({:receive, m}), do: "on #{m}"
  defp describe_key({:crash, t}), do: "on #{t} → crash"
  defp describe_key({:finish, t, :any}), do: "on #{t}"
  defp describe_key({:finish, t, r}), do: "on #{t} → #{r}"
  defp describe_key({:reply, m, r}), do: "on #{m} → #{r}"

  ## Lexical helpers

  defp ident(text, what) do
    if text =~ ~r/\A#{@ident}\z/,
      do: {:ok, String.to_atom(text)},
      else:
        {:error,
         "#{inspect(text)} is not a valid #{what} name (use lowercase letters, digits, and _)"}
  end

  defp fresh(map, name, what),
    do:
      if(Map.has_key?(map, name),
        do: {:error, "#{name} is already declared as a #{what}"},
        else: :ok
      )

  defp choice(text, options, what) do
    value = String.downcase(text)

    if value in options,
      do: {:ok, String.to_atom(value)},
      else: {:error, "#{what} must be one of #{Enum.join(options, ", ")}"}
  end

  defp list(text, what) do
    items = String.split(text, ~r/\s*,\s*|\s+or\s+/, trim: true)

    result =
      Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
        case ident(item, what) do
          {:ok, atom} -> {:cont, {:ok, acc ++ [atom]}}
          error -> {:halt, error}
        end
      end)

    case result do
      {:ok, []} ->
        {:error, "expected at least one #{what}"}

      {:ok, atoms} ->
        if Enum.uniq(atoms) == atoms, do: {:ok, atoms}, else: {:error, "#{what} listed twice"}

      error ->
        error
    end
  end

  defp cells(line) do
    case String.split(String.trim(line), "|") do
      ["" | rest] ->
        case Enum.split(rest, -1) do
          {cells, [""]} -> Enum.map(cells, &String.trim/1)
          _ -> []
        end

      _ ->
        []
    end
  end

  # Drops fenced code blocks, so Mermaid diagrams and examples can sit in the
  # same file, keeping line numbers intact.
  defp visible_lines(lines) do
    lines
    |> Enum.flat_map_reduce(nil, fn {text, number} = line, fence ->
      marker = Regex.run(~r/\A\s*(`{3,}|~{3,})(.*)\z/, text, capture: :all_but_first)

      case {fence, marker} do
        {nil, [opening, _]} ->
          {[], opening}

        {nil, nil} ->
          {[line], nil}

        {opening, [closing, suffix]} ->
          if String.starts_with?(closing, opening) and String.trim(suffix) == "",
            do: {[{"", number}], nil},
            else: {[], opening}

        {opening, nil} ->
          {[], opening}
      end
    end)
    |> elem(0)
  end
end
