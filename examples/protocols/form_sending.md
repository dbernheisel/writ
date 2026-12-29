# Form sending

A page sends a form with files. Storing the files can outlast the page's
connection, so a process of its own does it and keeps the result for a while.
A page that comes back looks for that process and waits for the same result.
Only one waiting page goes on from the result; the others hear that it went
elsewhere. Both pages catch the exit when the process has gone. A page that
isn't the sender's finds nothing.

## Processes

| Process  | Kind   | States                                    | Starts in |
| -------- | ------ | ----------------------------------------- | --------- |
| page     | client | filling, starting, waiting, finished      | filling   |
| returned | client | loading, looking, waiting, finished       | loading   |
| sending  | server | unstarted, storing, done                  | unstarted |

## States of sending

| State   | result |
| ------- | ------ |
| storing | nil    |
| done    | set    |

## Tasks

| Task  | Owner   | Results | Can crash |
| ----- | ------- | ------- | --------- |
| store | sending | stored  | yes       |

## Messages

| Message | Kind | From           | To      | Replies                 |
| ------- | ---- | -------------- | ------- | ----------------------- |
| start   | call | page           | sending | started                 |
| find    | call | returned       | sending | nothing, underway, over |
| await   | call | page, returned | sending | result, elsewhere       |
| forget  | info | sending        | sending |                         |

## Transitions

| Process  | In        | On                          | Reply                       | Send             | Next     |
| -------- | --------- | --------------------------- | --------------------------- | ---------------- | -------- |
| page     | filling   |                             |                             | start → sending  | starting |
| page     | starting  | start → started             |                             | await → sending  | waiting  |
| page     | waiting   | await → result or elsewhere |                             |                  | finished |
| page     | waiting   | await → exit                |                             |                  | finished |
| returned | loading   |                             |                             | find → sending   | looking  |
| returned | looking   | find → nothing or over      |                             |                  | finished |
| returned | looking   | find → exit                 |                             |                  | finished |
| returned | looking   | find → underway             |                             | await → sending  | waiting  |
| returned | waiting   | await → result or elsewhere |                             |                  | finished |
| returned | waiting   | await → exit                |                             |                  | finished |
| sending  | unstarted | start                       | started                     | store            | storing  |
| sending  | unstarted | find                        | nothing                     |                  |          |
| sending  | storing   | find                        | underway or nothing         |                  |          |
| sending  | storing   | await                       | later                       |                  |          |
| sending  | storing   | store → stored              | await → result or elsewhere | forget → sending | done     |
| sending  | storing   | store → crash               | await → result or elsewhere | forget → sending | done     |
| sending  | done      | find                        | over or nothing             |                  |          |
| sending  | done      | await                       | result                      |                  |          |
| sending  | done      | forget                      |                             |                  | stop     |

## Finished

| Process  | In       |
| -------- | -------- |
| page     | finished |
| returned | finished |
