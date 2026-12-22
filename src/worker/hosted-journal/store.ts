import type { RecordKind } from '../icloud-records';
import {
  type Authority,
  type HostedPrincipal,
  type HostedRecord,
  HostedJournalError,
  MAX_RECORDS,
  type NativeRecord,
  validateBatch,
} from './contract';
import { canonicalJson, type JournalCipher, ownerKey, sha256 } from './crypto';

type AuthorityRow = {
  owner_id: string;
  epoch: string;
  state: Authority['state'];
  consent_revision: number;
  native_revision: number;
  native_allowed: number;
  mcp_allowed: number;
  sequence: number;
  record_count: number;
  manifest_digest: string | null;
  manifest_count: number | null;
};
export type Owner = AuthorityRow;
type RecordRow = {
  kind: RecordKind;
  record_id: string;
  version: string;
  modified_at: number;
  sequence: number;
  batch_end: number;
  sealed: string;
};
type Receipt<T> = { hash: string; result: T };
export type RecordWrite = { record: HostedRecord; isNew: boolean };
export type MutationPlan<T> = { writes: RecordWrite[]; result: T };

export function authorityResult(row: Owner): Authority {
  return {
    epoch: row.epoch,
    state: row.state,
    sequence: row.sequence,
    consentRevision: row.consent_revision,
    mcpAllowed: row.mcp_allowed === 1,
    nativeRevision: row.native_revision,
    nativeAllowed: row.native_allowed === 1,
  };
}

export function newRecord(
  record: NativeRecord,
  prior: HostedRecord | null,
  modifiedAt = Date.now()
): RecordWrite {
  return {
    record: {
      kind: record.kind,
      id: record.id,
      payload: record.payload,
      version: crypto.randomUUID(),
      modifiedAt: prior ? Math.max(modifiedAt, prior.modifiedAt + 1) : modifiedAt,
    },
    isNew: prior === null,
  };
}

function recordContext(owner: Owner, row: Omit<RecordRow, 'sealed'>) {
  return [
    'record',
    owner.owner_id,
    owner.epoch,
    row.kind,
    row.record_id,
    row.version,
    row.modified_at,
    row.sequence,
    row.batch_end,
  ];
}

const ownerGuard =
  'owner_id = ? AND epoch = ? AND state = ? AND consent_revision = ? AND native_revision = ? AND sequence = ?';
function guardValues(owner: Owner) {
  return [
    owner.owner_id,
    owner.epoch,
    owner.state,
    owner.consent_revision,
    owner.native_revision,
    owner.sequence,
  ];
}

export class HostedStore {
  constructor(
    private readonly db: D1Database,
    private readonly cipher: JournalCipher
  ) {}

  private readOwner(ownerId: string) {
    return this.db
      .prepare('SELECT * FROM hosted_authorities WHERE owner_id = ?')
      .bind(ownerId)
      .first<Owner>();
  }

  async authority(principal: HostedPrincipal) {
    const owner = await this.readOwner(await ownerKey(principal));
    if (!owner)
      throw new HostedJournalError('not_found', 'Hosted journal authority has not been prepared.');
    return owner;
  }

  private async migration(ownerId: string, migrationId: string) {
    return this.db
      .prepare('SELECT epoch FROM hosted_migrations WHERE owner_id = ? AND migration_id = ?')
      .bind(ownerId, migrationId)
      .first<{ epoch: string }>();
  }

  async prepare(principal: HostedPrincipal, migrationId: string) {
    if (!/^[0-9a-f]{64}$/u.test(migrationId))
      throw new HostedJournalError('invalid_input', 'Invalid migration ID.');
    const ownerId = await ownerKey(principal);
    const googlePin = await sha256(canonicalJson([principal.issuer, principal.subject]));
    const prior = await this.readOwner(ownerId);
    const previous = await this.migration(ownerId, migrationId);
    if (previous) {
      if (prior?.epoch === previous.epoch) return prior;
      throw new HostedJournalError(
        'conflict',
        'This migration belongs to a previous authority epoch.'
      );
    }
    if (prior && prior.state !== 'cancelled')
      throw new HostedJournalError(
        'conflict',
        'A hosted authority already exists. Recover access to it instead.'
      );
    const epoch = crypto.randomUUID();
    const prepare = prior
      ? this.db
          .prepare(`UPDATE hosted_authorities SET epoch = ?, state = 'staging', sequence = 0, record_count = 0,
        manifest_digest = NULL, manifest_count = NULL, consent_revision = consent_revision + 1,
        native_revision = native_revision + 1, native_allowed = 1, mcp_allowed = 0 WHERE ${ownerGuard}`)
          .bind(epoch, ...guardValues(prior))
      : this.db
          .prepare(`INSERT INTO hosted_authorities (owner_id, google_pin, apple_pin, epoch, state, consent_revision,
        native_revision, native_allowed, mcp_allowed, sequence, record_count) VALUES (?, ?, ?, ?, 'staging', 1, 1, 1, 0, 0, 0)`)
          .bind(ownerId, googlePin, principal.appleOwnerFingerprint, epoch);
    const remember = this.db
      .prepare(`INSERT INTO hosted_migrations (owner_id, migration_id, epoch) VALUES
      ((SELECT owner_id FROM hosted_authorities WHERE owner_id = ? AND epoch = ? AND state = 'staging'), ?, ?)`)
      .bind(ownerId, epoch, migrationId, epoch);
    try {
      await this.db.batch([prepare, remember]);
    } catch {
      const current = await this.readOwner(ownerId);
      const replay = await this.migration(ownerId, migrationId);
      if (current && replay?.epoch === current.epoch) return current;
      throw new HostedJournalError(
        current ? 'conflict' : 'account_mismatch',
        'The linked hosted authority could not be prepared.'
      );
    }
    return this.authority(principal);
  }

  async assertUnchanged(owner: Owner) {
    const row = await this.db
      .prepare(`SELECT owner_id FROM hosted_authorities WHERE ${ownerGuard}`)
      .bind(...guardValues(owner))
      .first();
    if (!row)
      throw new HostedJournalError(
        'conflict',
        'The journal changed during this request. Try again.'
      );
  }

  async read(owner: Owner, kind: RecordKind, id: string) {
    const row = await this.db
      .prepare('SELECT * FROM hosted_records WHERE owner_id = ? AND kind = ? AND record_id = ?')
      .bind(owner.owner_id, kind, id)
      .first<RecordRow>();
    return row ? this.decode(owner, row) : null;
  }

  private async decode(owner: Owner, row: RecordRow): Promise<HostedRecord> {
    const payload = await this.cipher.open<string | null>(row.sealed, recordContext(owner, row));
    return {
      kind: row.kind,
      id: row.record_id,
      version: row.version,
      modifiedAt: row.modified_at,
      payload,
    };
  }

  async recordPage(
    owner: Owner,
    after: { kind: string; id: string },
    kinds?: readonly RecordKind[],
    limit = 20
  ) {
    const restriction = kinds ? ` AND kind IN (${kinds.map(() => '?').join(',')})` : '';
    const rows = await this.db
      .prepare(`SELECT * FROM hosted_records WHERE owner_id = ? AND (kind, record_id) > (?, ?)${restriction}
      ORDER BY kind, record_id LIMIT ?`)
      .bind(owner.owner_id, after.kind, after.id, ...(kinds ?? []), limit)
      .all<RecordRow>();
    return Promise.all(rows.results.map((row) => this.decode(owner, row)));
  }

  async scanPage(owner: Owner, after: { kind: string; id: string }, kinds: readonly RecordKind[]) {
    const rows = await this.db
      .prepare(`WITH candidates AS (
      SELECT * FROM hosted_records WHERE owner_id = ? AND (kind, record_id) > (?, ?)
      AND kind IN (${kinds.map(() => '?').join(',')}) ORDER BY kind, record_id LIMIT 200
    ), bounded AS (SELECT *, SUM(length(sealed)) OVER (ORDER BY kind, record_id) AS page_bytes FROM candidates)
    SELECT kind, record_id, version, modified_at, sequence, batch_end, sealed FROM bounded
    WHERE page_bytes <= 2000000 ORDER BY kind, record_id`)
      .bind(owner.owner_id, after.kind, after.id, ...kinds)
      .all<RecordRow>();
    return Promise.all(rows.results.map((row) => this.decode(owner, row)));
  }

  async manifestPage(owner: Owner, after: { kind: string; id: string }) {
    const rows = await this.db
      .prepare(`SELECT kind, record_id, version, modified_at, sequence, batch_end, digest_sealed FROM hosted_records
      WHERE owner_id = ? AND (kind, record_id) > (?, ?) ORDER BY kind, record_id LIMIT 200`)
      .bind(owner.owner_id, after.kind, after.id)
      .all<Omit<RecordRow, 'sealed'> & { digest_sealed: string }>();
    return Promise.all(
      rows.results.map(async (row) => ({
        kind: row.kind,
        id: row.record_id,
        modifiedAt: row.modified_at,
        payloadHash: await this.cipher.open<string>(row.digest_sealed, [
          ...recordContext(owner, row),
          'manifest',
        ]),
      }))
    );
  }

  async changes(owner: Owner, cursor: number) {
    if (cursor !== 0) {
      const boundary = await this.db
        .prepare('SELECT batch_end FROM hosted_changes WHERE owner_id = ? AND sequence = ?')
        .bind(owner.owner_id, cursor)
        .first<{ batch_end: number }>();
      if (boundary?.batch_end !== cursor)
        throw new HostedJournalError(
          'invalid_input',
          'The cursor is not a committed batch boundary.'
        );
    }
    const rows = await this.db
      .prepare(
        'SELECT * FROM hosted_changes WHERE owner_id = ? AND sequence > ? AND sequence <= ? ORDER BY sequence LIMIT ?'
      )
      .bind(owner.owner_id, cursor, owner.sequence, 20)
      .all<RecordRow>();
    return Promise.all(
      rows.results.map(async (row) => ({
        sequence: row.sequence,
        batchEnd: row.batch_end,
        record: await this.decode(owner, row),
      }))
    );
  }

  private async receipt<T>(owner: Owner, key: string, hash: string) {
    const row = await this.db
      .prepare('SELECT sealed FROM hosted_receipts WHERE owner_id = ? AND request_key = ?')
      .bind(owner.owner_id, key)
      .first<{ sealed: string }>();
    if (!row) return null;
    const receipt = await this.cipher.open<Receipt<T>>(row.sealed, [
      'receipt',
      owner.owner_id,
      owner.epoch,
      key,
    ]);
    if (receipt.hash !== hash)
      throw new HostedJournalError(
        'conflict',
        'This request ID was already used with different data.'
      );
    return receipt;
  }

  private async receiptGuard<T>(owner: Owner, key: string, receipt: Receipt<T>) {
    const sealed = await this.cipher.seal(receipt, ['receipt', owner.owner_id, owner.epoch, key]);
    // A false guard yields NULL for a NOT NULL column and aborts the entire D1 batch.
    // Unlike a zero-row UPDATE, it cannot allow other statements to commit.
    return this.db
      .prepare(`INSERT INTO hosted_receipts (owner_id, request_key, sealed) VALUES
      ((SELECT owner_id FROM hosted_authorities WHERE ${ownerGuard}), ?, ?)`)
      .bind(...guardValues(owner), key, sealed);
  }

  private async recordStatements(
    owner: Owner,
    write: RecordWrite,
    sequence: number,
    batchEnd: number
  ) {
    const { record } = write;
    const row = {
      kind: record.kind,
      record_id: record.id,
      version: record.version,
      modified_at: record.modifiedAt,
      sequence,
      batch_end: batchEnd,
    };
    const sealed = await this.cipher.seal(record.payload, recordContext(owner, row));
    const digest = await this.cipher.seal(
      record.payload === null ? '-' : await sha256(record.payload),
      [...recordContext(owner, row), 'manifest']
    );
    const values = [
      owner.owner_id,
      row.kind,
      row.record_id,
      row.version,
      row.modified_at,
      sequence,
      batchEnd,
      sealed,
    ];
    return [
      this.db
        .prepare(`INSERT INTO hosted_records (owner_id, kind, record_id, version, modified_at, sequence, batch_end, sealed, digest_sealed)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (owner_id, kind, record_id) DO UPDATE SET
        version = excluded.version, modified_at = excluded.modified_at, sequence = excluded.sequence, batch_end = excluded.batch_end, sealed = excluded.sealed, digest_sealed = excluded.digest_sealed`)
        .bind(...values, digest),
      this.db
        .prepare(
          'INSERT INTO hosted_changes (owner_id, kind, record_id, version, modified_at, sequence, batch_end, sealed) VALUES (?, ?, ?, ?, ?, ?, ?, ?)'
        )
        .bind(...values),
    ];
  }

  private async commit<T>(owner: Owner, key: string, hash: string, plan: MutationPlan<T>) {
    validateBatch(plan.writes.map((write) => write.record));
    const count = owner.record_count + plan.writes.filter((write) => write.isNew).length;
    if (count > MAX_RECORDS)
      throw new HostedJournalError(
        'too_many_records',
        'The hosted journal has reached its supported record count.'
      );
    const guard = await this.receiptGuard(owner, key, { hash, result: plan.result });
    const statements = await Promise.all(
      plan.writes.map((write, index) =>
        this.recordStatements(
          owner,
          write,
          owner.sequence + index + 1,
          owner.sequence + plan.writes.length
        )
      )
    );
    const update = this.db
      .prepare(`UPDATE hosted_authorities SET sequence = ?, record_count = ? WHERE ${ownerGuard}`)
      .bind(owner.sequence + plan.writes.length, count, ...guardValues(owner));
    await this.db.batch([guard, ...statements.flat(), update]);
    return plan.result;
  }

  async mutate<T>(
    principal: HostedPrincipal,
    authorize: (owner: Owner) => void,
    key: string,
    args: unknown,
    plan: (owner: Owner) => Promise<MutationPlan<T>>
  ): Promise<T> {
    const hash = await sha256(canonicalJson(args));
    for (let attempt = 0; attempt < 3; attempt++) {
      const owner = await this.authority(principal);
      authorize(owner);
      const replay = await this.receipt<T>(owner, key, hash);
      if (replay) {
        await this.assertUnchanged(owner);
        return replay.result;
      }
      const next = await plan(owner);
      try {
        return await this.commit(owner, key, hash, next);
      } catch (error) {
        const current = await this.authority(principal);
        authorize(current);
        const committed = await this.receipt<T>(current, key, hash);
        if (committed) {
          await this.assertUnchanged(current);
          return committed.result;
        }
        if (error instanceof HostedJournalError) throw error;
        if (guardValues(current).every((value, index) => value === guardValues(owner)[index]))
          throw new HostedJournalError(
            'execution_unconfirmed',
            'The hosted commit could not be confirmed. Retry the same request.'
          );
      }
    }
    throw new HostedJournalError('conflict', 'The hosted journal is busy. Retry the same request.');
  }

  async activate(owner: Owner, count: number, digest: string) {
    const result = await this.db
      .prepare(`UPDATE hosted_authorities SET state = 'active', mcp_allowed = 1,
      consent_revision = consent_revision + 1, manifest_count = ?, manifest_digest = ? WHERE ${ownerGuard}`)
      .bind(count, digest, ...guardValues(owner))
      .run();
    if (result.meta.changes !== 1)
      throw new HostedJournalError('conflict', 'The staging journal changed before activation.');
  }

  async abort(owner: Owner) {
    const guard = await this.receiptGuard(owner, `abort:${owner.epoch}`, {
      hash: '',
      result: true,
    });
    const update = this.db
      .prepare(`UPDATE hosted_authorities SET state = 'cancelled', native_allowed = 0, mcp_allowed = 0,
      consent_revision = consent_revision + 1, native_revision = native_revision + 1, sequence = 0, record_count = 0 WHERE ${ownerGuard}`)
      .bind(...guardValues(owner));
    await this.db.batch([
      guard,
      ...['hosted_changes', 'hosted_records', 'hosted_receipts'].map((table) =>
        this.db.prepare(`DELETE FROM ${table} WHERE owner_id = ?`).bind(owner.owner_id)
      ),
      update,
    ]);
  }

  async reauthorizeNative(owner: Owner, expectedNativeRevision: number, recoveryId: string) {
    if (!/^[0-9a-f]{64}$/u.test(recoveryId))
      throw new HostedJournalError('invalid_input', 'Invalid recovery ID.');
    const key = `recovery:${recoveryId}`;
    const hash = await sha256(canonicalJson([owner.epoch, expectedNativeRevision]));
    const replay = await this.receipt<Authority>(owner, key, hash);
    if (replay) {
      if (owner.native_allowed && owner.native_revision === replay.result.nativeRevision)
        return authorityResult(owner);
      throw new HostedJournalError('consent_changed', 'This recovered grant is no longer current.');
    }
    if (
      !['active', 'staging'].includes(owner.state) ||
      owner.native_revision !== expectedNativeRevision
    )
      throw new HostedJournalError('conflict', 'The native grant changed before recovery.');
    const result = {
      ...authorityResult(owner),
      nativeRevision: owner.native_revision + 1,
      nativeAllowed: true,
    };
    const guard = await this.receiptGuard(owner, key, { hash, result });
    const update = this.db
      .prepare(
        `UPDATE hosted_authorities SET native_allowed = 1, native_revision = native_revision + 1 WHERE ${ownerGuard}`
      )
      .bind(...guardValues(owner));
    await this.db.batch([guard, update]);
    return result;
  }

  async revoke(owner: Owner, grant: 'native' | 'mcp') {
    const change =
      grant === 'native'
        ? 'native_allowed = 0, native_revision = native_revision + 1'
        : 'mcp_allowed = 0, consent_revision = consent_revision + 1';
    const result = await this.db
      .prepare(`UPDATE hosted_authorities SET ${change} WHERE ${ownerGuard}`)
      .bind(...guardValues(owner))
      .run();
    if (result.meta.changes !== 1)
      throw new HostedJournalError('conflict', 'Consent changed while revoking access. Retry.');
  }
}
