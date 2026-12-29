# Checkout

A shopper checks out a cart. The cart asks a payment server to charge the
card, and the payment server runs the charge as a task, because card networks
are slow and can fail.

## Processes

| Process | Kind   | States                               | Starts in |
| ------- | ------ | ------------------------------------ | --------- |
| shopper | client | browsing, checking_out, waiting, done | browsing  |
| cart    | server | open, paying, closed                 | open      |
| payment | server | idle, charging                       | idle      |

## Tasks

| Task   | Owner   | Results           | Can crash |
| ------ | ------- | ----------------- | --------- |
| charge | payment | approved, refused | yes       |

## Messages

| Message  | Kind | From    | To      | Replies        |
| -------- | ---- | ------- | ------- | -------------- |
| checkout | call | shopper | cart    | accepted       |
| pay      | cast | cart    | payment |                |
| charged  | cast | payment | cart    |                |
| declined | cast | payment | cart    |                |
| receipt  | info | cart    | shopper |                |
| retry    | info | cart    | shopper |                |

## Transitions

| Process | In             | On                  | Reply    | Send             | Next         |
| ------- | -------------- | ------------------- | -------- | ---------------- | ------------ |
| shopper | browsing       |                     |          | checkout → cart  | checking_out |
| shopper | checking_out   | checkout → accepted |          |                  | waiting      |
| shopper | waiting        | receipt             |          |                  | done         |
| shopper | waiting        | retry               |          |                  | browsing     |
| cart    | open           | checkout            | accepted | pay → payment    | paying       |
| cart    | paying         | charged             |          | receipt → shopper | closed      |
| cart    | paying         | declined            |          | retry → shopper  | open         |
| payment | idle           | pay                 |          | charge           | charging     |
| payment | charging       | charge → approved   |          | charged → cart   | idle         |
| payment | charging       | charge → refused    |          | declined → cart  | idle         |
| payment | charging       | charge → crash      |          | declined → cart  | idle         |

## Finished

| Process | In   |
| ------- | ---- |
| shopper | done |
