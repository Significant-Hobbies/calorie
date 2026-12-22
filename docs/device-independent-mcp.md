# Device-independent Calorie MCP

Tracking: [Calorie #148](https://github.com/Significant-Hobbies/calorie/issues/148).

Calorie supports an explicit hosted journal authority so an authorized ChatGPT action
can commit while every native device is offline. A device-mediated request needs the
installed app to execute it. A hosted request commits in Calorie's product service and
returns the committed record. The app later imports the same authoritative record.

The hosted option is opt-in. Existing local-only and private iCloud journals remain
available under their existing modes. Switching a journal requires an affirmative
owner decision, a verified account, and a complete migration. All eleven current
native journal record kinds are included. The owner explicitly approved the existing
typed Calorie MCP journal and derived-read coverage in hosted mode, including sensitive
native domains. Authorization is per owner and all MCP writes require confirmation.

## Authority and identities

The product service owns an isolated D1 database for hosted records. Its canonical
owner key is the SHA-256 digest of the canonical JSON tuple containing the Calorie
product name, exact Auth0 issuer, Google OAuth subject, and SHA-256 fingerprint of
that owner's native Apple CloudKit user record name. Product identity and Apple
fingerprint each have a uniqueness constraint to prevent ambiguous reassignment.

The companion must independently verify the exact Google owner and fresh native Apple
owner via a one-time challenge and the existing native P256 proof mechanism. Hosted
native requests use the verified enrolled key, a new short-lived challenge for each
request, and the signed exact JSON payload. The product service is reachable only
through the companion's private service binding. It independently verifies the original
Auth0 bearer for each MCP operation, checks the exact issuer, audience, Google subject,
and delegated `calorie.read`/`calorie.write` scopes. The same OAuth scopes retain their
meaning, while persisted hosted consent is separately accepted and revocable.

The private RPC receives an authenticated principal from the companion boundary. Its
fields are `issuer`, `subject`, and `appleOwnerFingerprint`. No public input can select
an arbitrary owner. PR1's implementation has no registered Worker route or deployed
binding, including no production database or encryption key. Synthetic tests invoke
that service with generated keys and a fresh ephemeral D1 database.

The authority modes are:

- `staging`: verify and transfer the complete native source; MCP and ordinary hosted
  commits are disabled.
- `active`: hosted storage is the sole writable journal for this owner; native and MCP
  access each have a separate revocable grant.
- `cancelled`: a staging migration was cancelled before activation. Its transferred
  rows, change history, and stage receipts are deleted atomically. Its migration ID
  remains recorded to prevent a delayed prepare request reopening that migration.
- `frozen`: reserved for a future verified export/authority withdrawal. All journal
  operations fail closed while frozen.

A migration has a stable 64-hex ID and an opaque UUID `epoch`. Repeating the same
prepare returns the same authority; a cancelled previous migration cannot be reopened
by its old ID. Starting an explicitly new migration creates a new epoch. Every
mutation verifies the epoch, state, both persisted consent revisions and the owner
sequence at durable commit. The native revision also binds the current native grant.
Native device replacement explicitly increments the native revision and has its own
durable stable recovery receipt, so an earlier device cannot commit after replacement.
Native grant revocation preserves the owner's hosted data and active MCP consent.
MCP grant revocation similarly preserves the native journal. Neither revocation
implicitly reopens iCloud writes.

## Migration and native sync

The native mirror currently represents `food`, `foodEntry`, `waterEntry`, `weightEntry`,
`routine`, `checkIn`, `goalCycle`, `profile`, `cycleContext`, `theme`, and `dailyNote`.
Their existing stable IDs, raw exact JSON payload bytes, tombstones, and modified
stamps are transferred. Native snapshots validate the shapes accepted by Swift Codable
without applying MCP's tighter text lengths, positivity or field normalization rules.
Unknown future fields in a mapped payload remain intact. An unknown record kind or
malformed native row prevents complete migration. No unsupported row may be silently
discarded. The app retains its own document schema and legacy account/import metadata
locally, which are outside the current mirror's eleven journal record types.

The companion first freezes direct iCloud writes and the existing native execution
queue using a durable per-subject authority fence. This requires the exact existing
Apple owner pin, no in-flight direct lease, and no claimed or indeterminate write.
During migration, each updated native installation also checks the owner's private
CloudKit authority marker (`CalorieHostedAuthority-v1`) before ordinary iCloud writes.
The native app creates the empty marker zone and verifies it before cutover. Older
binaries cannot honor this marker and must be quiesced or updated before activation.
A fresh install seeing the marker must require explicit hosted recovery.

The migration transfers a full, frozen source snapshot, including every mapped live
row and known tombstone. Before activation, the native client must prove that the
source had no untransferred changes. The staged server independently checks the
count and SHA-256 content digest and requires live profile, cycle context, and theme
singleton records. It derives the payload hashes itself at stage time and encrypts
those hashes with the records in the same D1 commit. No manifest hash is trusted from
individual caller-supplied records. Only after verification may activation atomically
mark the hosted authority active and accept hosted MCP consent. If the activation
response is interrupted, resume by querying the authority with the same epoch.

The source is a read-only recovery copy after cutover. If an explicitly confirmed
migration aborts before activation, the product atomically cancels and purges stage
rows. The companion may release its source fence only after that cancellation is
verified. The app may remove the exact empty marker only after the same verification.
After activation, failure, native device logout, expired credentials, service outage,
or missing local key must never silently select old iCloud or legacy D1 data.

Native sync keeps an atomically persisted envelope containing the local document,
hosted epoch, versions, cursor, pending stable request IDs, and conflicting local
intent. A native edit sends a versioned batch. Multi-record edits such as logging
food and adjusting last used are applied in one commit. A stale expected version
returns a conflict; the app pulls current records and preserves its pending intent
for resolution. A failed or lost acknowledgement is retried with the same request
ID and exact payload. Updates use the returned versions. The app applies a full
change feed page locally before advancing its cursor. Feed pages never split a
committed multi-record batch; a small requested limit may expand to the first complete
batch (at most twenty records). UI should describe the hosted journal, pending local
changes, conflicts, and the last successful sync truthfully. iOS background work
remains system scheduled; the hosted commit does not rely on a background device.

## Wire contract

The following methods are the private product service's contract. Native calls are
accepted only after the companion verifies the exact enrolled key and owner; its
trusted native revision is added to the signed payload at the service boundary.
Native responses use `{ok:true,data}` or `{ok:false,error:{code,message}}`. Native
HTTP transport unwraps `data` after validating this envelope.

| Method | Input after principal | Success data |
| --- | --- | --- |
| `prepare` | `{migrationId}` | Authority |
| `authority` | none | Authority |
| `stage` | `{epoch,nativeRevision,requestId,records}` | `{records,sequence}` |
| `activate` | `{epoch,nativeRevision,count,digest}` | Authority |
| `nativeCommit` | `{epoch,nativeRevision,requestId,mutations}` | `{records,sequence}` |
| `changes` | `{epoch,nativeRevision,cursor,limit}` | `{changes,nextCursor,hasMore}` |
| `abort` | `{epoch,nativeRevision}` | Authority |
| `erase` | `{epoch,nativeRevision,sequence,count,digest,confirm:true}` | Frozen authority |
| `authorizeMcp` | `{epoch,nativeRevision,consentRevision,confirm:true}` | Authority with new revision |
| `revokeNative` | `{epoch,nativeRevision}` | Authority |
| `reauthorizeNative` | `{epoch,expectedNativeRevision,recoveryId}` | Authority |
| `tool` | `{authorization,epoch,consentRevision,tool,args}` | `{ok:true,state,data}` |
| `revokeMcp` | `{authorization,epoch,consentRevision}` | Authority |

Authority fields are `epoch`, `state`, `sequence`, `consentRevision`, `mcpAllowed`,
`nativeRevision`, `nativeAllowed`. Epochs, request IDs and record versions are UUID
strings. The migration ID and native recovery ID are 64 lowercase hexadecimal
characters. Cursor, sequence, revisions and modified timestamps are safe JSON integers
(Swift `Int64`); timestamps use signed Unix milliseconds, including historic native
stamps. Native keys use lowercase UUIDs or `YYYY-MM-DD` daily note dates. Singleton IDs
match the existing native constants.

A stage record is `{kind,id,payload,sourceModifiedAt}`. A native mutation is
`{kind,id,payload,expectedVersion}`. The `payload` string is exact UTF-8 native JSON
with `recordType` and embedded identity, or `null` for a persistent tombstone.
`expectedVersion:null` creates an absent ID only; an existing tombstone has its own
version and restoring it requires that exact version. Committed records are
`{kind,id,version,modifiedAt,payload}`. Change objects are `{sequence,record}`.

Snapshot digest is lowercase hexadecimal SHA-256 of the concatenation of one UTF-8
line per staged record, sorted by ASCII kind then canonical id:

```text
<kind>\t<id>\t<sourceModifiedAt>\t<payloadHash>\n
```

Here `\t` and `\n` mean literal tab and newline. `payloadHash` is lowercase hexadecimal
SHA-256 of the exact UTF-8 payload string, or `-` for a tombstone. Count includes all
unique staged keys. Server limits are 20,000 record keys, a maximum 20 input records
per stage/commit, 100,000 UTF-8 payload bytes per record, and 500,000 per batch. Larger
valid journals fail explicitly and retain their source until scalable transfer has
been qualified. A change page returns at most 20 records and 500,000 payload bytes.
Search and summary scans have separate 6,000-row and 8,000,000-byte limits. An exceeded
scan returns a bounded error instead of a partial total. MCP pages also respect the
shared gateway response maximum (300,000 serialized data bytes, with an earlier
250,000-byte pagination cutoff); large non-paginated summaries fail safely.

MCP tool results are `{ok:true,state:'read'|'applied',data}` or
`{ok:false,state:'rejected'|'indeterminate',error:{code,message}}`. Tool inputs and
public record result shapes match the existing strict Calorie types, including units,
version preconditions, stable IDs, and `confirm:true`. Typed reads and writes cover
all eleven kinds. Singleton profile, cycle context and theme cannot be deleted via
typed mutations. Saved-food logging stores one scaled food-entry nutrition snapshot
and updates the saved food's last used together. A retry returns the original receipt
and changed parameters for the same stable request conflict. Routines provide typed
user-named reminders and check-ins; the service does not provide medication dosage
or medical advice. Daily and history summaries, saved-food search, and goal cycles
reuse existing aggregation and pagination semantics.

## Durability and privacy

Records, immutable per-version change payloads, source content hashes, and request
receipts are encrypted with AES-256-GCM. Each random nonce and authenticated context
bind the product owner, epoch, record identity/version/modified stamp and commit
sequence, or the exact receipt key. The encryption key ring is supplied from outside
D1. Key IDs allow current-key writes with retained read keys during rotation. Production
keys must be scoped to this isolated product service, and retirement requires verified
re-encryption or expiry of old data. This is server-readable encryption at rest.

D1 stores only the required pseudonymous owner/identity hashes and record, version,
transaction, state, and sequence metadata in plaintext. No raw journal text, nutrition
values, Apple token, Auth0 bearer, or private native key is logged or indexed. Payloads
are decrypted only after owner authorization and inside bounded product processing.

Every mutation stores an encrypted receipt, record versions/tombstones, and changes
inside one D1 batch. The receipt insert contains a non-null authority predicate, so
an intervening sequence, consent or epoch change causes the whole transaction to roll
back. SQLite uniqueness prevents duplicate receipt requests. Request hashes and
committed result data are encrypted in the receipt. A conflicting version or changed
request digest produces a conflict, and an uncertain provider response exposes an
indeterminate state that can be resolved by retrying the exact request. Neither an
accepted native job nor an uncertain write is reported as committed.

An explicit native export and terminal erasure are separate from record tombstones.
The owner first synchronizes and exports the complete local hosted projection,
including tombstones and acknowledged versions. The native signer submits the exact
current sequence, count and digest with explicit confirmation. The digest uses the
same manifest format as migration, with the hosted record's modifiedAt stamp. The
product verifies all three values, then atomically purges current records, changes and
content-bearing receipts, advances both grant revisions, and retains a frozen owner
fence and minimal deletion receipt. An exact lost-acknowledgement replay confirms
the same terminal state. The native app can retain an exported local-only document.
The prior private iCloud zone remains separately controlled for recovery.

An owner can revoke MCP access while retaining native synchronization. Explicit
native reauthorization requires the current native grant and exact revoked consent
revision; a successful grant advances the revision. Subsequent ChatGPT calls also
require live delegated OAuth scopes. A normal record deletion remains a versioned
sync tombstone. Cloudflare D1's point-in-time recovery retains encrypted prior data for
up to 7 days on Workers Free or 30 days on Workers Paid. Do not restore a backup
over a live authority or resurrect data previously erased by the owner.

The hosted service is a separate private Worker, `calorie-hosted-journal`, exposing
only named `CalorieHostedJournalEntrypoint` service binding RPC. Its public fetch returns
404 and Workers.dev and preview URLs are disabled. It uses the isolated
`HOSTED_JOURNAL_DB` schema. The historical account-scoped product D1 is bound only
to atomically retire the obsolete product iCloud MCP sessions and pairings for
the qualifying subject before prepare. A durable D1 trigger fence prevents older
product code from recreating those sessions. Apply the additive legacy fence
migration before enabling the hosted service. Configure `HOSTED_JOURNAL_KEYS` as an
encrypted Worker secret containing the current key ID and a map of base64url 256-bit
keys, and `HOSTED_JOURNAL_QUALIFICATION_SUBJECT` as the verified owner subject.
Keep mode paused through deployment and qualification until the new native app
and companion are ready. No journal records should be copied merely by deploying
either service.

## Release gates

1. PR1 implements the isolated synthetic service, SQL, typed calls, and real local D1
   tests. No deployment, migration in a real account, or production route is activated.
2. PR2 adds native hosted mode, durable local sync/outbox, source freeze marker, full
   manifest transfer and failure recovery. It must demonstrate all domains and source
   quiescence, including absence of stale authority writes by updated devices.
3. PR3 integrates the companion and gateway private binding, explicit hosted consent,
   native proof and old authority fence. Before the first cutover, the historical
   Calorie product `/api/icloud/mcp` and pairing routes and legacy personal/legacy D1
   journal paths must avoid stale authority access. The retired iCloud endpoint has
   its own durable legacy fence and the historical D1 journal is preserved separately.
4. PR4 performs staged owner-only privacy and physical tests, with disposable saved
   food and meal records, verified phone-off hosted commits, native import, reverse
   edit, CAS and cleanup, exact owner isolation, hosted revocation and recovery,
   rollback/export/purge and observed request latency. Broader hosted availability
   requires successful qualification and reviewed operational controls.

A cloud outage after cutover keeps hosted authority and pending local changes. It must
surface a recoverable error and preserve data. Rolling application code back to a
pre-hosted writer is unsafe while an active hosted authority exists. Recovery restores
service and verifies the current authority before accepting writes.
