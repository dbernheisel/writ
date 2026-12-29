defmodule Writ.Law.Trace do
  @moduledoc false

  # Puts the run that Lynx prints for a failed law into the protocol's terms.

  @doc """
  Explains Lynx's message. `law` has the `:process`, its protocol's `:path`, the `:names` of all
  processes in the order they started, and what is `:allowed` for each state and message.
  """
  def explain(message, law) do
    lines = message |> String.split("\n") |> Enum.map(&String.trim/1)

    found = Enum.find_value(lines, &found/1)

    case found && (Enum.find_value(lines, &noticed/1) || found) do
      nil ->
        "Lynx couldn't prove that #{law.process} follows #{law.path}.\n\n#{message}"

      end_of_run ->
        steps =
          for {step, index} <- lines |> steps(names(law.names)) |> Enum.with_index(1),
              do: "  #{index}. #{step}"

        Enum.join(
          ["#{law.process} doesn't follow #{law.path}\n" | steps] ++
            ["\n" <> why(end_of_run, lines, law), files(lines)],
          "\n"
        )
    end
  end

  # An exit can leave others blocked, which is only a consequence.
  defp found("Found a schedule where the program " <> how),
    do:
      how
      |> String.trim_trailing(":")
      |> String.replace(~r/\A(exits with .*?) but leaves <0.*\z/s, "\\1")

  defp found(_line), do: nil

  # A process that ends because of what it saw may only leave the others blocked.
  defp noticed(line) do
    with [_, how] <- Regex.run(~r/\A\d+\. <[\d.]+> (exits with \{writ_.*)\z/s, line), do: how
  end

  defp files(lines) do
    case Enum.find(lines, &String.starts_with?(&1, "The translated .lean files")) do
      nil -> ""
      line -> "\n" <> line
    end
  end

  # The root process is <0>, and it starts the others in order.
  defp names(names),
    do: for({name, index} <- Enum.with_index(names, 1), into: %{}, do: {"<0.#{index}>", name})

  ## Steps

  defp steps(lines, names) do
    lines
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/\A\d+\. (<0\.\d+>) (sends|chooses|exits with) (.*)\z/s, line) do
        [_, pid, did, what] when is_map_key(names, pid) -> [{names[pid], did, what}]
        _ -> []
      end
    end)
    # Starting the processes isn't part of the protocol.
    |> Enum.drop_while(&(not match?({_, "chooses", "{writ_state, " <> _}, &1)))
    |> Enum.map_reduce(%{}, &step(&1, &2, names))
    |> elem(0)
    |> Enum.reject(&(&1 == nil))
  end

  defp step({name, "chooses", "{writ_state, " <> state}, states, _names) do
    state = String.trim_trailing(state, "}")

    text =
      cond do
        states[name] in [nil, state] -> nil
        state == "none" -> "#{name} is in none of its states"
        state == "stopped" -> "#{name} stops"
        true -> "#{name} moves from #{states[name]} to #{state}"
      end

    {text, Map.put(states, name, state)}
  end

  defp step({name, "sends", what}, states, names) do
    case Regex.run(~r/\A(.*) to (<0\.\d+>)\z/s, what) do
      [_, message, to] when is_map_key(names, to) ->
        call = with [ref] <- Regex.run(~r/\A\{#Ref<[\d.]+>/, message), do: ref

        # A caller hears that a server stopped only if it had no answer before.
        if call && states[call],
          do: {nil, states},
          else: {sent(name, message, names[to], names), Map.put(states, call, true)}

      _ ->
        {nil, states}
    end
  end

  defp step(_other, states, _names), do: {nil, states}

  defp sent(from, message, to, names) do
    case message do
      "{writ_from, " <> _ -> "#{from} sends #{to} a message"
      "{writ_" <> _ -> nil
      "{#Ref<" <> _ -> answered(from, message, to, names)
      "{'$gen_call', " <> rest -> called(from, rest, to, names)
      "{'$gen_cast', {writ_" <> _ -> "#{from} sends #{to} a message"
      "{'$gen_cast', " <> cast -> "#{from} casts #{named(chop(cast), names)} to #{to}"
      _ -> "#{from} sends #{named(message, names)} to #{to}"
    end
  end

  defp called(from, rest, to, names) do
    case Regex.run(~r/\A\{<[\d.]+>, #Ref<[\d.]+>\}, (.*)\}\z/s, rest) do
      [_, "{writ_from, " <> message] -> "#{from} calls #{to} with #{named(chop(message), names)}"
      [_, "{writ_" <> _] -> nil
      [_, "writ_start"] -> "#{from} starts #{to}"
      [_, message] -> "#{from} calls #{to} with #{named(message, names)}"
      _ -> nil
    end
  end

  defp answered(from, message, to, names) do
    case Regex.run(~r/\A\{#Ref<[\d.]+>, (.*)\}\z/s, message) do
      # What the processes tell each other as they start.
      [_, "\#{" <> rest] when rest != "" ->
        if rest =~ "writ_server",
          do: nil,
          else: "#{from} answers #{to} with #{named("\#{" <> rest, names)}"

      [_, "writ_exit"] ->
        "#{to} sees that #{from} has stopped"

      [_, "{writ_reply, " <> name] ->
        "#{from} answers #{to} with #{chop(name)}"

      [_, reply] ->
        "#{from} answers #{to} with #{named(reply, names)}"

      _ ->
        nil
    end
  end

  defp chop(text), do: String.replace_suffix(text, "}", "")

  defp named(text, names),
    do: Regex.replace(~r/<0\.\d+>/, text, &"<#{Map.get(names, &1, String.trim(&1, "<>"))}>")

  ## The reason

  defp why("exits with {writ_wrong, " <> rest, _lines, law) do
    [name, before, now, reply] = split(chop(rest), 4)

    replied =
      case reply do
        "none" -> ""
        "{reply, " <> reply -> " and replied #{chop(reply)}"
      end

    "On #{name} while #{before}, #{law.process} #{moved(before, now)}#{replied}. " <>
      "The protocol says:\n" <> allowed(law, before, name)
  end

  defp why("exits with {writ_not_expected, " <> rest, _lines, law) do
    [name, seen] = split(chop(rest), 2)
    got = if seen == "[]", do: "nothing", else: named(seen, names(law.names))
    "#{name} got #{got} from #{law.process}, which isn't what the protocol says it sends there."
  end

  defp why("exits with {writ_unknown, " <> rest, _lines, law) do
    [before, now] = split(chop(rest), 2)
    "#{law.process} got a message that isn't in the protocol, and it #{moved(before, now)}."
  end

  defp why("exits with {writ_unexpected_reply, " <> rest, _lines, _law) do
    [name, call, reply] = split(chop(rest), 3)
    "#{name} got #{reply} in reply to #{call}, which the protocol has no transition for."
  end

  defp why("exits with {writ_unexpected, " <> rest, _lines, _law) do
    [name, state, message] = split(chop(rest), 3)
    "#{name} was called with #{message} while #{state}, which the protocol has no transition for."
  end

  defp why("exits with {writ_wrong_start, " <> state, _lines, law),
    do: "#{law.process} started in #{chop(state)}, which isn't where the protocol starts it."

  defp why("exits with writ_unsupported_return", _lines, law),
    do: "#{law.process} returned something a law can't follow, such as a timeout."

  defp why("exits with {lynx_invariant, false}", _lines, law),
    do:
      "#{law.process} answered a waiting caller in a way that the protocol doesn't have there, or didn't answer one that it should have."

  defp why("leaves " <> _, _lines, _law),
    do: "Then nothing more can happen, and a process still waits for something."

  defp why("does not return" <> _, lines, _law) do
    left_out = for "- cut off " <> name <- lines, do: name
    others = for "- " <> why <- lines, not String.starts_with?(why, "cut off "), do: why

    Enum.join(
      for(name <- left_out, do: "The run reached #{name}, which the law leaves out.") ++
        for(why <- others, do: "Lynx can't follow the run: #{why}."),
      "\n"
    )
  end

  defp why(how, _lines, _law), do: "Then the program #{how}."

  defp moved(state, state), do: "stayed #{state}"
  defp moved(_before, "stopped"), do: "stopped"
  defp moved(_before, "none"), do: "went to none of its states"
  defp moved(_before, now), do: "moved to #{now}"

  defp allowed(law, before, name) do
    name = String.trim(name, "'")
    Enum.map_join(Map.get(law.allowed, {before, name}, []), "\n", &"  * #{&1}")
  end

  # The parts of a tuple as Lynx prints it; the last has the rest.
  defp split(text, parts), do: String.split(text, ", ", parts: parts)
end
