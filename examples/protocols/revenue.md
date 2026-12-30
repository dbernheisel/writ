# Revenue

What the day's orders are worth. It hears about them on the topic `orders`.

## Processes

| Process | Kind   | States                | Starts in |
| ------- | ------ | --------------------- | --------- |
| shop    | client | new, placed, over     | new       |
| owner   | client | asking, waiting, done | asking    |
| revenue | server | running               | running   |

## Messages

| Message   | Kind | From  | To      | Pattern                         | Replies |
| --------- | ---- | ----- | ------- | ------------------------------- | ------- |
| placed    | info | shop  | revenue | `{:placed, string, integer}`    |         |
| shipped   | info | shop  | revenue | `{:shipped, string}`            |         |
| cancelled | info | shop  | revenue | `{:cancelled, string, integer}` |         |
| total     | call | owner | revenue |                                 | cents   |

## Patterns

| Name  | Pattern   |
| ----- | --------- |
| cents | `integer` |

## Topics

| Topic      | In                     | To      |
| ---------- | ---------------------- | ------- |
| `"orders"` | `Writ.Examples.PubSub` | revenue |

## Transitions

| Process | In      | On            | Reply | Send                | Next    |
| ------- | ------- | ------------- | ----- | ------------------- | ------- |
| shop    | new     |               |       | placed → revenue    | placed  |
| shop    | placed  |               |       | shipped → revenue   | over    |
| shop    | placed  |               |       | cancelled → revenue | over    |
| owner   | asking  |               |       | total → revenue     | waiting |
| owner   | waiting | total → cents |       |                     | done    |
| revenue | running | placed        |       |                     |         |
| revenue | running | shipped       |       |                     |         |
| revenue | running | cancelled     |       |                     |         |
| revenue | running | total         | cents |                     |         |
