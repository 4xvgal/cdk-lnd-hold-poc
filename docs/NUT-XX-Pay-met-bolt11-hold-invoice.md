# NUT-XX: Payment Method: BOLT11 Hold Invoice

`optional`

`depends on: NUT-04, NUT-20`

`uses: NUT-17`

---

This document describes minting ecash with the `bolt11_hold` payment method. The wallet chooses the payment hash of a BOLT11 invoice, and the mint holds the incoming HTLCs until the matching preimage is revealed to it. This makes a mint quote conditional on a secret that the mint does not know, as required by submarine swaps and other atomic exchanges. It is an extension of [NUT-04][04], which covers the protocol steps of minting ecash shared by any supported payment method.

This NUT defines minting only. A mint **MAY** additionally watch an on-chain output that the wallet funds, and settle the quote by itself once that output reveals the preimage; see [Lockup auto-settle](#lockup-auto-settle).

## Overview

1. The wallet creates a mint quote with a `payment_hash` it obtained from a counterparty. The mint responds with a hold invoice for that hash.
2. The counterparty pays the invoice. Once the full amount is accepted, the quote becomes `HELD` and the mint publishes a `settle_deadline`.
3. Anyone who knows the preimage submits it to the settle endpoint before `settle_deadline`. The mint settles the HTLCs and the quote becomes `SETTLED`.
4. The wallet mints as described in [NUT-04][04], signing with its [NUT-20][20] key.

Step 3 has a deadline and does not require the wallet's key. Step 4 has no deadline and requires the wallet's key. This lets a third party, such as a watchtower, settle on behalf of an offline wallet.

## Hold states

A `bolt11_hold` mint quote has a `hold_state`, which is an enum string field with possible values `"UNPAID"`, `"HELD"`, `"SETTLED"`, `"CANCELLED"`:

- `"UNPAID"` means that no HTLCs, or HTLCs that do not yet sum to `amount`, have been accepted.
- `"HELD"` means that HTLCs summing to `amount` have been accepted and are neither settled nor cancelled.
- `"SETTLED"` means that the mint has settled the HTLCs with the preimage.
- `"CANCELLED"` means that the mint has cancelled the held HTLCs. The invoice cannot be paid again.

The only allowed transitions are `"UNPAID"` to `"HELD"`, `"HELD"` to `"SETTLED"`, and `"HELD"` to `"CANCELLED"`. A quote whose `expiry` passes while `"UNPAID"` remains `"UNPAID"` and can no longer be paid.

## Mint Quote

For the `bolt11_hold` method, the wallet includes the following specific `PostMintQuoteBolt11HoldRequest` data:

```json
{
  "amount": <int>,
  "unit": <str_enum[UNIT]>,
  "pubkey": <str>,
  "payment_hash": <hex_str>,
  "description": <str>, // Optional
  "min_final_cltv_expiry_delta": <int>, // Optional
  "lockup": {"script": <hex_str>} // Optional
}
```

- `pubkey` is a [NUT-20][20] public key. The mint **MUST** reject a request without it with error code `20009`.
- `payment_hash` is the hex-encoded 32-byte SHA-256 hash of a preimage.
- `min_final_cltv_expiry_delta` is the minimum final CLTV delta, in blocks, requested for the invoice. The mint **MUST** reject a value outside the range in its settings with error code `20016`. The mint uses the minimum of that range when the field is omitted.
- `lockup` is the redeem script of the on-chain output the wallet funds. It is optional and is described in [Lockup auto-settle](#lockup-auto-settle).

The mint **MUST** reject a `payment_hash` that appears in any other mint quote or melt quote known to it with error code `20015`.

The mint responds with a `PostMintQuoteBolt11HoldResponse`:

```json
{
  "quote": <str>,
  "request": <str>, // The bolt11 hold invoice to pay
  "amount": <int>,
  "unit": <str_enum[UNIT]>,
  "method": "bolt11_hold",
  "pubkey": <str>,
  "payment_hash": <hex_str>,
  "hold_state": <str_enum[HOLD_STATE]>,
  "settle_deadline": <int|null>,
  "amount_paid": <int>,
  "amount_issued": <int>,
  "updated_at": <int>,
  "expiry": <int|null>
}
```

- `request` is a BOLT11 invoice whose payment hash equals `payment_hash`.
- `hold_state` is defined in [Hold states](#hold-states).
- `settle_deadline` is the last Bitcoin block height at which the mint guarantees to accept the preimage. It is set when the quote becomes `"HELD"` and is `null` while the quote is `"UNPAID"`. It remains unchanged once the quote is `"SETTLED"` or `"CANCELLED"`.
- `expiry` is the Unix timestamp until which `request` can be paid. HTLCs accepted before `expiry` remain held after it.

`amount_paid`, `amount_issued`, and `updated_at` are defined in [NUT-04][04]. Held HTLCs are not a payment: the mint **MUST NOT** increase `amount_paid` before the HTLCs are settled. The mint **MUST** increase `updated_at` whenever `hold_state` or `settle_deadline` changes.

The wallet checks the quote with `GET /v1/mint/quote/bolt11_hold/{quote_id}`, which returns a `PostMintQuoteBolt11HoldResponse`.

### Settle deadline

The mint computes `settle_deadline` as the lowest expiry height of the held HTLCs minus `settle_margin_blocks` from its settings. The margin is the time the mint reserves to settle or cancel the HTLCs before its channel peers would force-close.

### Wallet verification

Before passing `request` to the payer, the wallet **MUST** decode it and verify that its payment hash equals `payment_hash`, and that its amount and final CLTV delta are as requested.

Before committing funds that depend on the preimage being revealed, the wallet **MUST** verify that `hold_state` is `"HELD"` and that `settle_deadline` is later than the latest block height at which it can learn the preimage, with a margin sufficient to submit it. In a submarine swap, this is the height after which the counterparty can no longer claim the on-chain lockup.

### Example

Request with curl:

```bash
curl -X POST https://mint.host:3338/v1/mint/quote/bolt11_hold -H "Content-Type: application/json" -d \
'{
  "amount": 10000,
  "unit": "sat",
  "pubkey": "03d56ce4e446a85bbdaa547b4ec2b073d40ff802831352b8272b7dd7a4de5a7cac",
  "payment_hash": "ec4916dd28fc4c10d78e287ca5d9cc51ee1ae73cbfde08c6b37324cbfaac8bc5"
}'
```

Response:

```json
{
  "quote": "019e6d5a-2347-7000-8322-05d51d498303",
  "request": "lnbc100u1pj4apw9...",
  "amount": 10000,
  "unit": "sat",
  "method": "bolt11_hold",
  "pubkey": "03d56ce4e446a85bbdaa547b4ec2b073d40ff802831352b8272b7dd7a4de5a7cac",
  "payment_hash": "ec4916dd28fc4c10d78e287ca5d9cc51ee1ae73cbfde08c6b37324cbfaac8bc5",
  "hold_state": "UNPAID",
  "settle_deadline": null,
  "amount_paid": 0,
  "amount_issued": 0,
  "updated_at": 1701704657,
  "expiry": 1701708257
}
```

Check mint quote:

```bash
curl -X GET https://mint.host:3338/v1/mint/quote/bolt11_hold/019e6d5a-2347-7000-8322-05d51d498303
```

Response after the invoice is paid:

```json
{
  "quote": "019e6d5a-2347-7000-8322-05d51d498303",
  "request": "lnbc100u1pj4apw9...",
  "amount": 10000,
  "unit": "sat",
  "method": "bolt11_hold",
  "pubkey": "03d56ce4e446a85bbdaa547b4ec2b073d40ff802831352b8272b7dd7a4de5a7cac",
  "payment_hash": "ec4916dd28fc4c10d78e287ca5d9cc51ee1ae73cbfde08c6b37324cbfaac8bc5",
  "hold_state": "HELD",
  "settle_deadline": 870420,
  "amount_paid": 0,
  "amount_issued": 0,
  "updated_at": 1701705012,
  "expiry": 1701708257
}
```

## Settling

To settle a held quote, the preimage is sent to the mint:

```http
POST https://mint.host:3338/v1/mint/quote/bolt11_hold/{quote_id}/settle
```

With the data being of the form `PostSettleBolt11HoldRequest`:

```json
{
  "preimage": <hex_str>
}
```

The request carries no other authentication. Knowledge of the preimage authorizes settlement, so the wallet **MAY** delegate settlement to a third party. Minting still requires the [NUT-20][20] signature.

The mint **MUST** verify that `SHA256(preimage)` equals the quote's `payment_hash`. If `hold_state` is `"HELD"` and the current block height does not exceed `settle_deadline`, the mint **MUST** persist the preimage before settling the HTLCs. After settlement succeeds, the mint sets `hold_state` to `"SETTLED"`, increases `amount_paid` by `amount`, and responds with the updated `PostMintQuoteBolt11HoldResponse`.

If the mint has persisted the preimage but has not confirmed settlement, it **MUST** keep retrying settlement and **MUST NOT** cancel the HTLCs.

The request is idempotent. Repeating it with the correct preimage while `hold_state` is `"SETTLED"` **MUST** return the current quote.

Otherwise, the mint **MUST** return an error:

| Condition                                                    | Error code |
| ------------------------------------------------------------ | ---------- |
| `SHA256(preimage)` does not equal `payment_hash`             | 20011      |
| `hold_state` is `"UNPAID"`                                   | 20012      |
| `hold_state` is `"CANCELLED"`                                | 20013      |
| `hold_state` is `"HELD"` and the height exceeds the deadline | 20014      |

### Example

Request with curl:

```bash
curl -X POST https://mint.host:3338/v1/mint/quote/bolt11_hold/019e6d5a-2347-7000-8322-05d51d498303/settle -H "Content-Type: application/json" -d \
'{"preimage": "0000000000000000000000000000000000000000000000000000000000000001"}'
```

Response:

```json
{
  "quote": "019e6d5a-2347-7000-8322-05d51d498303",
  "request": "lnbc100u1pj4apw9...",
  "amount": 10000,
  "unit": "sat",
  "method": "bolt11_hold",
  "pubkey": "03d56ce4e446a85bbdaa547b4ec2b073d40ff802831352b8272b7dd7a4de5a7cac",
  "payment_hash": "ec4916dd28fc4c10d78e287ca5d9cc51ee1ae73cbfde08c6b37324cbfaac8bc5",
  "hold_state": "SETTLED",
  "settle_deadline": 870420,
  "amount_paid": 10000,
  "amount_issued": 0,
  "updated_at": 1701790400,
  "expiry": 1701708257
}
```

## Cancellation

The mint **MUST NOT** cancel held HTLCs while the block height does not exceed `settle_deadline`. After that height, the mint **SHOULD** cancel them early enough to avoid an on-chain resolution of the channel, and sets `hold_state` to `"CANCELLED"`.

## Lockup auto-settle

Settling normally requires someone who learns the preimage to submit it (see [Settling](#settling)). A mint **MAY** instead learn the preimage by itself from the on-chain output that the wallet funds, so that a wallet that is offline for the whole lockup still gets its quote `"SETTLED"`. This capability is optional, and the rest of this NUT does not depend on it.

The wallet includes `lockup` in the quote request, which carries the redeem script of the P2WSH output of the swap:

```json
{
  "lockup": {
    "script": <hex_str>
  }
}
```

`script` is the hex-encoded redeem script of the swap HTLC, as produced by the counterparty's software. Its claim branch pays out to a spend whose witness reveals a preimage that hashes to the payment hash, and its refund branch pays the wallet, which funds the lockup, back after a locktime. The mint **MUST** verify that the script matches that template and that its claim branch commits to `RIPEMD160(payment_hash)`. The mint **MUST** reject a script it does not recognise, or that commits to anything else, with error code `20017`. A mint that advertises `auto_settle_onchain` as `false` in its [settings](#mint-settings) **MUST** reject a request carrying `lockup` with the same code.

Once the quote exists, the mint **MUST** watch the P2WSH output of `script`. When that output is spent by a transaction whose witness reveals a preimage `P` with `SHA256(P)` equal to `payment_hash`, and the current block height does not exceed `settle_deadline`, the mint performs the steps of [Settling](#settling) by itself: it persists `P`, settles the held HTLCs, sets `hold_state` to `"SETTLED"`, and increases `amount_paid` by `amount`. If the quote is not `"HELD"` yet, or settlement fails, the mint keeps retrying.

The mint **MUST NOT** settle from the lockup:

- when the current block height exceeds `settle_deadline`,
- when the witness of the spending transaction does not reveal a preimage matching `payment_hash`, for example because the wallet took the refund branch, or
- when `hold_state` is `"CANCELLED"`.

The mint **MUST** keep watching a quote until one of these happens:

- the quote is `"SETTLED"` or `"CANCELLED"`. An `"UNPAID"` invoice that expires is cancelled by the mint and can no longer be paid, so such a quote ends up here,
- the block height exceeds `settle_deadline`, or
- the mint no longer knows the invoice, for example because it was deleted or garbage collected.

Watching **MUST** survive a restart of the mint, including for a spend that confirmed while the mint was offline.

Auto-settle adds an alternative way to settle, not an alternative way to be paid: submitting the preimage to the endpoint of [Settling](#settling) **MUST** stay available, and the two paths **MUST** be idempotent with each other.

### Example

Request with curl:

```bash
curl -X POST https://mint.host:3338/v1/mint/quote/bolt11_hold -H "Content-Type: application/json" -d \
'{
  "amount": 10000,
  "unit": "sat",
  "pubkey": "03d56ce4e446a85bbdaa547b4ec2b073d40ff802831352b8272b7dd7a4de5a7cac",
  "payment_hash": "ec4916dd28fc4c10d78e287ca5d9cc51ee1ae73cbfde08c6b37324cbfaac8bc5",
  "lockup": {"script": "8201208763a914...68ac"}
}'
```

The response is a `PostMintQuoteBolt11HoldResponse` as in [Mint Quote](#mint-quote), with `hold_state` `"UNPAID"`. When the counterparty pays the invoice, the quote becomes `"HELD"`. The wallet then funds the lockup, and when the counterparty claims it the revealed preimage makes the quote `"SETTLED"` without anyone calling the settle endpoint.

### Security

Once the counterparty spends the lockup, the preimage is public in the spending transaction, so the mint learns nothing that any other observer of the chain could not learn. Auto-settle therefore adds no new trust and changes no safety property of this NUT:

- The mint **MUST** verify `SHA256(P)` against `payment_hash` before settling; a witness that reveals another preimage **MUST NOT** settle the quote.
- Minting ecash still requires the [NUT-20][20] signature of the wallet, so auto-settle **MUST NOT** increase `amount_issued` by itself.
- `settle_deadline` still bounds the mint's promise, and the mint **MUST NOT** settle a lockup when the current block height exceeds `settle_deadline`.
- The mint learns the `payment_hash` of the swap and the swap keys and locktime from `script`. A wallet that does not want the mint to know these **MUST NOT** send `lockup`.

## Internal settlement

The mint **MUST NOT** mark a `bolt11_hold` quote as paid through internal settlement with a melt quote. The mint **MUST** reject a melt quote for the invoice of one of its own `bolt11_hold` quotes.

## Minting Tokens

The wallet mints as described in [NUT-04][04] using `POST /v1/mint/bolt11_hold`, including a [NUT-20][20] `signature`.

The mint **MUST** allow minting while `hold_state` is `"SETTLED"`, even after `expiry`. In any other `hold_state`, the mint **MUST** reject the request with error code `20001`.

## WebSocket subscriptions

A mint that supports [NUT-17][17] for this method uses the `SubscriptionKind` `bolt11_hold_mint_quote`, with mint quote IDs as `filters`. The mint **MUST** send a notification whenever `hold_state`, `settle_deadline`, `amount_paid`, or `amount_issued` changes. The payload is a `PostMintQuoteBolt11HoldResponse`.

## Mint Settings

The options below are carried in the `options` object of the `bolt11_hold` entry of the [NUT-04][04] mint method settings, which the mint advertises in `GET /v1/info` under `nuts.4.methods`. The following options **MUST** be set:

- `min_final_cltv_expiry_delta` and `max_final_cltv_expiry_delta` bound the final CLTV delta a wallet can request. The minimum is used when the request omits it.
- `settle_margin_blocks` is the number of blocks the mint subtracts from the lowest HTLC expiry height to compute `settle_deadline`.
- `max_pending_quotes` is the maximum number of `"UNPAID"` or `"HELD"` quotes the mint accepts across all users. When the mint holds that many, it **MUST** reject a new quote request with error code `20018`. Quotes that are `"SETTLED"` or `"CANCELLED"` do not count, and a mint that watches the lockup of a quote counts that quote too.
- `auto_settle_onchain` is `true` when the mint settles a quote from the lockup given in its request, as described in [Lockup auto-settle](#lockup-auto-settle). A wallet **MUST NOT** send `lockup` to a mint that does not advertise `true`.

### Example `MintMethodSetting`

```json
{
  "method": "bolt11_hold",
  "unit": "sat",
  "min_amount": 1000,
  "max_amount": 1000000,
  "options": {
    "min_final_cltv_expiry_delta": 144,
    "max_final_cltv_expiry_delta": 576,
    "settle_margin_blocks": 12,
    "max_pending_quotes": 100,
    "auto_settle_onchain": true
  }
}
```

## Error codes

| Code  | Description                                      |
| ----- | ------------------------------------------------ |
| 20011 | Preimage does not match payment hash             |
| 20012 | Quote is not held                                |
| 20013 | Quote is cancelled                               |
| 20014 | Settle deadline has passed                       |
| 20015 | Payment hash already used                        |
| 20016 | Final CLTV expiry delta outside of allowed range |
| 20017 | Lockup script invalid or not supported           |
| 20018 | Too many pending quotes                          |

[04]: 04.md
[17]: 17.md
[20]: 20.md
