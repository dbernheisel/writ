defmodule Writ.SendersTest do
  # Keeping debug information is a global option.
  use ExUnit.Case, async: false

  # Compiles small sets of modules to .beam files, as a project has them, and
  # reads those.
  alias Writ.Beams
  alias Writ.Callers

  @moduletag :tmp_dir

  setup_all do
    debug_info = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)
    on_exit(fn -> Code.put_compiler_option(:debug_info, debug_info) end)
  end

  @protocol """
  # Desk

  ## Processes

  | Process | Kind | States | Starts in |
  | --- | --- | --- | --- |
  | guest | client | here | here |
  | desk | server | open | open |

  ## Messages

  | Message | Kind | From | To | Pattern | Replies |
  | --- | --- | --- | --- | --- | --- |
  | book | call | guest | desk | `{:book, _, _}` | booked, full |
  | cancel | cast | guest | desk | `{:cancel, _}` | |
  | ring | info | guest | desk | | |

  ## Patterns

  | Name | Pattern |
  | --- | --- |
  | booked | `{:ok, _}` |
  | full | `{:error, :full}` |

  ## Transitions

  | Process | In | On | Reply | Send | Next |
  | --- | --- | --- | --- | --- | --- |
  | desk | open | book | booked or full | | |
  | desk | open | cancel | | | |
  | desk | open | ring | | | |
  """

  @desk """
  defmodule Desk do
    use GenServer
    use Writ.Protocol, file: "desk.md", process: :desk

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, opts)
    def book(desk, room, night), do: request(desk, {:book, room, night})
    def cancel(desk, id), do: GenServer.cast(desk, {:cancel, id})
    defp request(desk, message, timeout \\\\ 5000), do: GenServer.call(desk, message, timeout)

    def init(_), do: {:ok, %{}}
    def handle_call({:book, room, _}, _from, state), do: {:reply, {:ok, room}, state}
    def handle_cast({:cancel, _}, state), do: {:noreply, state}
    def handle_info(:ring, state), do: {:noreply, state}
  end
  """

  # Names are global, so each test has its own.
  defp check(dir, sources, opts \\ []) do
    id = "D#{System.unique_integer([:positive])}"
    File.write!(Path.join(dir, "desk.md"), opts[:protocol] || @protocol)

    dir |> Path.join("*.beam") |> Path.wildcard() |> Enum.each(&File.rm!/1)
    names = for source <- sources, [_, name] <- Regex.scan(~r/defmodule (\w+)/, source), do: name

    code =
      Enum.map_join(sources, "\n", fn source ->
        Regex.replace(~r/\b(#{Enum.join(names, "|")})\b/, source, "#{id}.\\1")
      end)

    code = String.replace(code, ~s("desk.md"), inspect(Path.join(dir, "desk.md")))
    path = Path.join(dir, "code.ex")
    File.write!(path, code)

    {modules, _} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(code, path) end)

    for {module, binary} <- modules do
      File.write!(Path.join(dir, "#{module}.beam"), binary)
      :code.purge(module)
      :code.delete(module)
    end

    modules = Beams.read(dir)
    found = Callers.check(modules, opts)
    text = fn message -> String.replace(message, id <> ".", "") end

    %{
      findings: for(%{code: :send} = f <- found, do: {f.severity, f.line, text.(f.message)}),
      cases: for(%{code: :case} = f <- found, do: {f.severity, text.(f.message)})
    }
  end

  defp edit(source, from, to) do
    edited = String.replace(source, from, to)
    refute edited == source
    edited
  end

  defp problems(result), do: Enum.reject(result.findings, &(elem(&1, 0) == :note))

  test "a name without a pattern is only what the server takes", %{tmp_dir: dir} do
    caller = """
    defmodule Lobby do
      def one, do: send(Desk, :ring)
      def two, do: send(Desk, {:ring, 1})
    end
    """

    assert [{:error, _, message}] = check(dir, [@desk, caller]).findings
    assert message =~ "Lobby.two/0 sends Desk {:ring, integer()}"
    assert message =~ "it has the info :ring"

    tuple = edit(@desk, "handle_info(:ring,", "handle_info({:ring, _},")
    assert [{:error, _, "Lobby.one/0 " <> _}] = check(dir, [tuple, caller]).findings

    clauses =
      "handle_info({:ring, _}, state), do: {:noreply, state}\n    def handle_info(:ring, state)"

    both = edit(@desk, "handle_info(:ring, state)", clauses)
    assert check(dir, [both, caller]).findings == []
  end

  test "an atom isn't a string that the protocol has", %{tmp_dir: dir} do
    protocol = edit(@protocol, "`{:cancel, _}`", "`{:cancel, \"early\"}`")
    desk = edit(@desk, "handle_cast({:cancel, _},", "handle_cast({:cancel, \"early\"},")

    caller = """
    defmodule Lobby do
      def one(desk, id) when is_binary(id), do: Desk.cancel(desk, id)
      def two(desk, id) when is_atom(id), do: Desk.cancel(desk, id)
      def three(desk, rest), do: Desk.cancel(desk, "ear" <> rest)
      def four(desk, rest), do: Desk.cancel(desk, "late" <> rest)
    end
    """

    found = check(dir, [desk, caller], protocol: protocol).findings

    # "ear" <> rest can be "early", and "late" <> rest can't.
    assert [{:error, _, "Lobby.two/2 " <> _}, {:error, _, "Lobby.four/2 " <> _}] =
             Enum.filter(found, &(elem(&1, 0) == :error))
  end

  test "accepts what the protocol has", %{tmp_dir: dir} do
    caller = """
    defmodule Lobby do
      def run(desk) do
        {:ok, own} = Desk.start_link([])
        GenServer.call(own, {:book, 1, 2})
        GenServer.cast(Desk, {:cancel, 3})
        GenServer.call({Desk, node()}, {:book, 1, 2})
        send(Desk, :ring)
        Process.send_after(own, :ring, 10)
        GenServer.call(desk, {:book, 4, 5})
      end
    end
    """

    assert check(dir, [@desk, caller]).findings == []
  end

  test "reports the shape of a message that the protocol lacks", %{tmp_dir: dir} do
    caller = """
    defmodule Lobby do
      def named, do: GenServer.call(Desk, {:book, 1})
      def kind, do: GenServer.cast(Desk, {:book, 1, 2})
      def started do
        {:ok, desk} = Desk.start_link([])
        send(desk, :rang)
      end
      def variable(late?) do
        message = if late?, do: {:cancel, 1}, else: :cancel_all
        GenServer.cast(Desk, message)
      end
      def unknown(pid), do: GenServer.call(pid, {:book, 1})
    end
    """

    assert [
             {:error, _, named},
             {:error, _, kind},
             {:error, _, started},
             {:error, _, variable},
             {:warning, _, unknown}
           ] = check(dir, [@desk, caller]).findings

    assert named =~ "Lobby.named/0 calls Desk {:book, integer()}, but "
    assert named =~ "has no such call to desk; it has the call {:book, _, _}"
    assert kind =~ "casts to Desk {:book, integer(), integer()}" and kind =~ "no such cast"
    assert started =~ "sends Desk :rang"
    assert variable =~ "casts to Desk :cancel_all"
    assert unknown =~ "calls a server {:book, integer()}, which no protocol has as a call"
  end

  test "reads the functions that a server's clients call", %{tmp_dir: dir} do
    # The message passes through request/2 and request/3.
    desk = edit(@desk, "request(desk, {:book, room, night})", "request(desk, {:book, room})")
    line = 1 + (desk |> String.split("\n") |> Enum.find_index(&(&1 =~ "def book(")))
    assert [{:error, ^line, message}] = check(dir, [desk]).findings
    assert message =~ "Desk.book/3 calls Desk {:book, term()}, but "
  end

  test "follows a message through functions of other modules", %{tmp_dir: dir} do
    wire = """
    defmodule Wire do
      def ask(pid, message), do: GenServer.call(pid, message)
      def tell(pid, message), do: pid |> resolve() |> GenServer.cast(message)
      defp resolve(pid), do: pid
    end
    """

    lobby = """
    defmodule Lobby do
      def good, do: Wire.ask(Desk, {:book, 1, 2})
      def bad, do: Wire.ask(Desk, :book)
      def told(pid), do: Wire.tell(pid, {:cancel, 1, 2})
    end
    """

    assert [{:error, _, bad}, {:warning, _, told}] = check(dir, [@desk, wire, lobby]).findings
    assert bad =~ "Lobby.bad/0 calls Desk :book"
    assert told =~ "Lobby.told/1 casts to a server {:cancel, integer(), integer()}"
  end

  test "knows the servers without a protocol", %{tmp_dir: dir} do
    others = """
    defmodule Other do
      use GenServer
      def init(_), do: {:ok, nil}
      def ask(pid), do: GenServer.call(pid, {:book, 1})
      def handle_call({:book, _}, _from, state), do: {:reply, :ok, state}
    end

    defmodule Lobby do
      def ask(pid), do: GenServer.call(pid, {:book, 1})
    end
    """

    # Desk has no {:book, _}, but Other does.
    assert [{:note, _, one}, {:note, _, two}] = check(dir, [@desk, others]).findings
    assert one =~ "Other.ask/1 calls Other, which has no protocol"
    assert two =~ "Lobby.ask/1 calls Other, which has no protocol"
  end

  test "requires a case to handle each reply", %{tmp_dir: dir} do
    caller = """
    defmodule Lobby do
      def through(desk) do
        case Desk.book(desk, 1, 2) do
          {:ok, room} -> room
        end
      end

      def direct do
        case GenServer.call(Desk, {:book, 1, 2}) do
          {:ok, room} -> room
          {:error, :closed} -> nil
        end
      end

      def all(desk) do
        case Desk.book(desk, 1, 2) do
          {:ok, room} -> room
          {:error, _} -> nil
        end
      end
    end
    """

    assert [{:error, through}, {:error, direct}] = Enum.sort(check(dir, [@desk, caller]).cases)

    assert direct ==
             "GenServer.call/2 can return {:error, :full}, but this case doesn't handle it"

    assert through == "Desk.book/3 can return {:error, :full}, but this case doesn't handle it"
  end

  test "reads binary patterns and pinned arguments on the way", %{tmp_dir: dir} do
    caller = """
    defmodule Lobby do
      def binary(desk, <<room::binary-size(4), _::binary>>), do: Desk.cancel(desk, {room})
      def pinned(desk, room), do: Desk.cancel(desk, kind!(:room, room))
      def wrong(desk, room), do: GenServer.cast(desk, {:cancle, kind!(:room, room)})

      defp kind!(kind, value) do
        case value do
          %{kind: ^kind} -> value
          _ -> raise ArgumentError, "not a room"
        end
      end
    end
    """

    # Nothing takes the misspelled one, so it isn't known to be for the desk.
    found = check(dir, [@desk, caller]).findings
    assert [{:note, 19, wrong}] = found
    assert wrong =~ "couldn't tell which server Lobby.wrong/2 casts to {:cancle, "
  end

  describe "a protocol that names types and strings" do
    @typed @protocol
           |> String.replace("`{:book, _, _}`", "`{:book, string, integer}`")
           |> String.replace("`{:cancel, _}`", "`{:cancel, \"early\"}`")

    test "proves each argument where it is given", %{tmp_dir: dir} do
      caller = """
      defmodule Lobby do
        def good(desk), do: Desk.book(desk, "blue", 3)
        def swapped(desk), do: Desk.book(desk, 3, "blue")
        def checked(desk, room, night) when is_binary(room) and is_integer(night),
          do: Desk.book(desk, room, night)
        def unknown(desk, room), do: Desk.book(desk, room, 3)
        def one_unknown(desk, room), do: Desk.book(desk, 3, room)
      end
      """

      found = check(dir, [@desk, caller], protocol: @typed).findings
      errors = for {:error, _, text} <- found, do: text
      assert [swapped, one_unknown] = errors
      assert swapped =~ "Lobby.swapped/1 calls Desk {:book, integer(), binary()}"
      assert one_unknown =~ "Lobby.one_unknown/2 calls Desk {:book, integer(), term()}"

      assert [unknown] =
               for({:note, _, "couldn't prove that what Lobby" <> _ = text} <- found, do: text)

      assert unknown =~
               "couldn't prove that what Lobby.unknown/2 calls Desk fits the call {:book, string, integer}"

      # What can't be proven is an error when every call has to be compared.
      strict = check(dir, [@desk, caller], protocol: @typed, calls: :all).findings
      assert Enum.any?(strict, &match?({:error, _, ^unknown}, &1))
    end

    test "tells one string from another", %{tmp_dir: dir} do
      caller = """
      defmodule Lobby do
        def good(desk), do: Desk.cancel(desk, "early")
        def typo(desk), do: Desk.cancel(desk, "erly")
        def branch(desk, late?), do: Desk.cancel(desk, if(late?, do: "late", else: "early"))
      end
      """

      assert [{:error, _, typo}, {:error, _, branch}] =
               for(
                 {s, _, _} = f <- check(dir, [@desk, caller], protocol: @typed).findings,
                 s != :note,
                 do: f
               )

      assert typo =~ "Lobby.typo/1 casts to Desk {:cancel, binary()}"
      assert branch =~ "Lobby.branch/2 casts to Desk {:cancel, "
    end
  end

  test "still requires a server to handle a policy's outcomes", %{tmp_dir: dir} do
    # The outcomes that `use Writ` lists for a policy.
    policy = """
    defmodule Fees do
      Module.register_attribute(__MODULE__, :writ_outcomes, persist: true)
      @writ_outcomes %{{:fetch_fee, 1} => [{:ok, :low}, :uncovered]}
      def fetch_fee(_room), do: :uncovered
    end
    """

    desk =
      edit(
        @desk,
        "def handle_call({:book, room, _}, _from, state), do: {:reply, {:ok, room}, state}",
        """
        def handle_call({:book, room, _}, _from, state) do
          case Fees.fetch_fee(room) do
            {:ok, _} -> {:reply, {:ok, room}, state}
          end
        end
        """
      )

    assert [{:error, message}] = check(dir, [policy, desk]).cases
    assert message == "Fees.fetch_fee/1 can return :uncovered, but this case doesn't handle it"
  end

  test "leaves the helpers of a server's callbacks to the server's own check", %{tmp_dir: dir} do
    # The desk itself tells some other process, through a helper.
    desk =
      edit(@desk, "def handle_info(:ring, state), do: {:noreply, state}", """
      def handle_info(:ring, state), do: answer(state)
      defp answer(state) do
        GenServer.cast(state.phone, :pick_up)
        {:noreply, state}
      end
      """)

    assert check(dir, [desk]).findings == []
  end

  test "calls: :all leaves no call unread", %{tmp_dir: dir} do
    caller = """
    defmodule Other do
      use GenServer
      def init(_), do: {:ok, nil}
    end

    defmodule Lobby do
      def other, do: GenServer.call(Other, :hello)
      def unknown(pid), do: GenServer.call(pid, :hey)
      def message(message), do: GenServer.call(Desk, message)
    end
    """

    assert [{:note, _, _}, {:note, _, _}, {:note, _, _}] = check(dir, [@desk, caller]).findings
    result = check(dir, [@desk, caller], calls: :all)
    assert [{:error, _, other}, {:error, _, unknown}, {:error, _, message}] = result.findings
    assert other =~ "Lobby.other/0 calls Other, which has no protocol"
    assert unknown =~ "couldn't tell which server Lobby.unknown/1 calls :hey"
    assert message =~ "couldn't read which message Lobby.message/1 calls here"
    assert problems(result) == result.findings
  end
end
