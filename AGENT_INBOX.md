# Drive Agent Inbox — Protocol v2

Smart Wallet has no backend server (static GitHub Pages + local Hive storage),
so a trusted agent (Muse) adds records through a **Google Drive inbox file**
instead of an HTTP API.

## How it works

1. In the app: **Settings → Connect Muse (Agent Inbox) → Generate API key &
   connect** (Google account must be connected first).
2. The app generates a pairing key (`swk_…`, shown **once**) and creates two files
   in the user's Google Drive using the `drive.file` scope:
   - `smartwallet_agent_inbox.json` — the record queue.
   - `smartwallet_agent_snapshot.json` — latest database snapshot
     (accounts, categories, transactions, planned payments, debts, templates),
     refreshed on every sync. Read this first to get valid `accountId` /
     `categoryId` values and current balances.
3. **Authorization (v2):** write access to the inbox file in the owner's
   Google Drive is the authorization boundary. Only the owner's account —
   and an agent the owner has connected to that Drive — can write it, so
   records do **not** need a signature. The pairing key identifies the
   pairing (`keyHash` in the inbox); it is not a signing secret and the
   agent never needs the raw key.
4. To add records, the agent downloads `smartwallet_agent_inbox.json` from the
   user's Drive, appends unsigned records to `records`, and uploads it back.
   **Preserve** `version`, `ownerEmail`, `keyHash`, `createdAt`, and
   `processedIds` exactly as found.
5. The app auto-syncs on launch and whenever it regains focus/resumes
   (silently, if connected), and on **Sync now**. Order is deterministic
   (`SyncCoordinator`): cloud-backup reconcile/pull first, then inbox
   import, then — if records were applied — an immediate cloud backup
   upload, so the pre-import backup can never be pulled back over the
   imported data. A backup modified at/before the last agent import is
   never restored (`SyncGuard`). The app syncs:
   it applies valid new records (a signature, if present, must verify),
   removes
   applied/duplicate records from `records`, adds their ids to
   `processedIds`, keeps failed records in `records` for retry, uploads the
   updated inbox, and uploads a fresh snapshot.

`keyHash` identifies the current pairing. If it changes, the user
regenerated/revoked the pairing — unsigned records still apply as long as
the app is connected; signed records must use the current key.

## Inbox file format

```json
{
  "version": 2,
  "ownerEmail": "user@example.com",
  "keyHash": "<sha256 hex of the pairing key>",
  "createdAt": "2027-01-01T16:10:00.000Z",
  "updatedAt": "2027-01-01T16:10:00.000Z",
  "records": [ /* records, see below */ ],
  "processedIds": ["<ids already applied; never reuse>"]
}
```

## Record format

```json
{
  "id": "unique-id-per-record (uuid recommended)",
  "type": "debt_credit | transaction | planned_payment",
  "createdAt": "ISO-8601 timestamp",
  "payload": { }
}
```

### Signature (optional)

Unsigned is the normal v2 format above. A record MAY carry
`"signature": "<HMAC-SHA256 hex>"`; if present it must verify against the
pairing key or the record is rejected and stays pending.

```
signature = HMAC_SHA256_HEX(
  key     = raw pairing key (UTF-8),
  message = id + "|" + type + "|" + createdAt + "|" + canonicalJson(payload)
)
```

`canonicalJson` rules:

- Object keys sorted lexicographically, recursively; no whitespace.
- Strings: standard JSON encoding.
- Integral numbers have no decimal point (`5000`, not `5000.0`) — so writing
  `5000` or `5000.0` signs identically.
- Lists keep order.

### Worked example

Key (example only): `swk_example_key_do_not_use`

Payload:

```json
{"direction":"lent","personName":"Sreejaya","amount":5000,"startDate":"2027-01-01T00:00:00.000","notes":"via Muse"}
```

Canonical payload:

```
{"amount":5000,"direction":"lent","notes":"via Muse","personName":"Sreejaya","startDate":"2027-01-01T00:00:00.000"}
```

Signing string (`id=example-0001`, `type=debt_credit`,
`createdAt=2027-01-01T21:40:00.000Z`):

```
example-0001|debt_credit|2027-01-01T21:40:00.000Z|{"amount":5000,"direction":"lent","notes":"via Muse","personName":"Sreejaya","startDate":"2027-01-01T00:00:00.000"}
```

Signature:

```
8941f2db723fb98f68200c092389dce4c93af9cafa5f196998c8083ee0016cf7
```

`keyHash` for that example key:

```
77407790262b22afb36b5ca4a21722b3d86bda4ee9938bc95e88ccb2ff805d49
```

Python reference:

```python
import hashlib, hmac, json

def canonical(value):
    if isinstance(value, dict):
        return "{" + ",".join(
            json.dumps(k, ensure_ascii=False) + ":" + canonical(value[k])
            for k in sorted(value)
        ) + "}"
    if isinstance(value, list):
        return "[" + ",".join(canonical(v) for v in value) + "]"
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "null"
    if isinstance(value, (int, float)):
        if float(value).is_integer() and abs(value) < 1e15:
            return str(int(value))
        return repr(float(value))
    return json.dumps(value, ensure_ascii=False)

def sign(api_key, record_id, record_type, created_at, payload):
    message = f"{record_id}|{record_type}|{created_at}|{canonical(payload)}"
    return hmac.new(api_key.encode(), message.encode(), hashlib.sha256).hexdigest()
```

## Payloads

### `debt_credit` — money lent / borrowed

| Field | Required | Notes |
|---|---|---|
| `direction` | yes | `lent` or `borrowed` |
| `personName` | yes | Non-empty |
| `amount` | yes | Positive number |
| `startDate` | yes | ISO-8601 |
| `dueDate` | no | ISO-8601 |
| `notes` | no | |
| `accountId` | no | Must exist in snapshot if given; if omitted, the first wallet account is used |
| `categoryId` | no | Unknown ids are dropped, record still applies |
| `affectsAccount` | no | Default `false` = record only, balance untouched. `true` also creates the linked income/expense transaction and moves the balance |
| `status` | no | `active` (default) or `closed`; closed forces `affectsAccount=false` |

### `transaction`

| Field | Required | Notes |
|---|---|---|
| `type` | yes | `income`, `expense`, or `transfer` |
| `amount` | yes | Positive number |
| `accountId` | yes | Must exist in snapshot |
| `toAccountId` | transfer only | Must exist in snapshot |
| `categoryId` | no | Unknown ids are dropped |
| `date` | yes | ISO-8601 |
| `note` | no | |

Transactions always move account balances, exactly like manual entry.

### `planned_payment`

| Field | Required | Notes |
|---|---|---|
| `name` | yes | Non-empty |
| `amount` | yes | Positive number |
| `nextDueDate` | yes | ISO-8601 |
| `accountId` | no | Must exist if given; omitted = first wallet account |
| `categoryId` | no | Unknown ids are dropped |
| `isRecurring` | no | Default `false` |
| `period` | if recurring | `daily`, `weekly`, `monthly`, `yearly` |
| `note` | no | |

## Sync semantics & failure handling

- **Idempotent:** a record whose `id` is already in `processedIds` (or
  duplicated in the inbox) is skipped, never applied twice. Always use a
  fresh unique id per record.
- **Bad records don't block good ones:** malformed, badly-signed, or
  unapplicable records (e.g. unknown `accountId`, or no account exists yet
  for a debt/planned record without one) stay in `records` as pending and
  are retried on the next sync. Fix or remove them via Drive if they can
  never apply. The Settings card shows pending count and last result
  (`X applied, Y skipped, Z failed`).
- **Regenerate key:** old signatures stop verifying; pending records signed
  with the old key will fail until re-signed or made unsigned. Unsigned
  records are unaffected.
- **Revoke:** clears the key on the device and stops sync. The Drive files
  remain (they are the user's files) but nothing is imported.

## Security notes / threat model

- The boundary is the user's Google account: anyone who can write to
  their Drive can write to the inbox file, and such records will be
  imported. Keep the Google account secure; do not share the inbox file
  with editors you do not trust to add wallet records.
- The pairing key is an identifier, not a signing secret. The raw key is
  stored in the app's local Hive settings box (to verify optional
  signatures); only `sha256(key)` is stored in the Drive inbox file.
- The snapshot file contains the user's full wallet data in plain JSON in
  their own Drive. Treat it as sensitive; do not copy it elsewhere.
- This is a personal, single-user mechanism — not a multi-tenant API. For a
  public product, use a real backend (e.g. Supabase/Firebase) with
  server-side hashed keys instead.
