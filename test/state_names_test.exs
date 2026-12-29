defmodule Writ.StateNamesTest do
  use ExUnit.Case, async: true

  alias Writ.Protocol

  defp lamp(state) do
    Protocol.parse("lamp.md", """
    # Lamp

    ## Processes

    | Process | Kind | States | Starts in |
    | --- | --- | --- | --- |
    | person | client | idle, done | idle |
    | lamp | server | #{state} | #{state} |

    ## Messages

    | Message | Kind | From | To | Replies |
    | --- | --- | --- | --- | --- |
    | press | cast | person | lamp | |

    ## Transitions

    | Process | In | On | Reply | Send | Next |
    | --- | --- | --- | --- | --- | --- |
    | person | idle | | | press → lamp | done |
    | lamp | #{state} | press | | | |

    ## Finished

    | Process | In |
    | --- | --- |
    | person | done |
    """)
  end

  test "a state can be called running" do
    assert {:ok, _} = lamp("running")
  end

  test "a state can't be called stopped" do
    assert {:error, [%{line: 8, message: message}]} = lamp("stopped")
    assert message =~ "stopped means that a process has ended"
  end
end
