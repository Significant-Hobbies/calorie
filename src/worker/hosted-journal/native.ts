import { z } from 'zod';
import { describeJournalSchema, journalName } from '../icloud-records';
import {
  byteLength,
  changesInput,
  type ChangesInput,
  HostedJournalError,
  type HostedPrincipal,
  type HostedRecord,
  manifestInput,
  type ManifestInput,
  MAX_BATCH_BYTES,
  MAX_RECORDS,
  nativeCommitInput,
  type NativeCommitInput,
  stageInput,
  type StageInput,
  validateBatch,
} from './contract';
import { sha256 } from './crypto';
import { authorityResult, type HostedStore, newRecord, type Owner } from './store';

const nativeGrant = z.object({
  epoch: z.uuid(),
  nativeRevision: z.number().int().positive().safe(),
});
const strictGrant = z.strictObject(nativeGrant.shape);
const migrationId = z.strictObject({ migrationId: z.string().regex(/^[0-9a-f]{64}$/u) });
const recoveryInput = z.strictObject({
  epoch: z.uuid(),
  expectedNativeRevision: z.number().int().positive().safe(),
  recoveryId: z.string().regex(/^[0-9a-f]{64}$/u),
});
type NativeGrant = z.infer<typeof nativeGrant>;

function checkEpoch(owner: Owner, epoch: string) {
  if (owner.epoch !== epoch)
    throw new HostedJournalError('conflict', 'The hosted journal authority changed.');
}

function checkNative(owner: Owner, grant: NativeGrant, state: Owner['state']) {
  checkEpoch(owner, grant.epoch);
  if (!owner.native_allowed || owner.native_revision !== grant.nativeRevision)
    throw new HostedJournalError('consent_changed', 'Native hosted journal access was revoked.');
  if (owner.state !== state)
    throw new HostedJournalError(
      'unavailable',
      'The requested hosted journal state is unavailable.'
    );
}

function rejectSingletonDelete(record: { kind: HostedRecord['kind']; payload: string | null }) {
  if (record.payload === null && !describeJournalSchema(record.kind).deletable)
    throw new HostedJournalError(
      'invalid_input',
      'Update singleton settings instead of deleting them.'
    );
}

function nativeResult(records: HostedRecord[], sequence: number) {
  return { records, sequence };
}

export class NativeHostedJournal {
  constructor(private readonly store: HostedStore) {}

  async prepare(principal: HostedPrincipal, input: { migrationId: string }) {
    return authorityResult(
      await this.store.prepare(principal, migrationId.parse(input).migrationId)
    );
  }
  async authority(principal: HostedPrincipal) {
    return authorityResult(await this.store.authority(principal));
  }

  async stage(principal: HostedPrincipal, raw: StageInput & { nativeRevision: number }) {
    const grant = nativeGrant.parse(raw);
    checkNative(await this.store.authority(principal), grant, 'staging');
    const { nativeRevision, ...request } = raw;
    const input = stageInput.parse(request);
    validateBatch(input.records);
    return this.store.mutate(
      principal,
      (owner) => checkNative(owner, { epoch: input.epoch, nativeRevision }, 'staging'),
      `stage:${input.requestId.toLowerCase()}`,
      input,
      async (owner) => {
        const writes = await Promise.all(
          input.records.map(async (record) => {
            if (await this.store.read(owner, record.kind, record.id))
              throw new HostedJournalError(
                'conflict',
                'The snapshot contains a previously staged record.'
              );
            return newRecord(record, null, record.sourceModifiedAt);
          })
        );
        return {
          writes,
          result: nativeResult(
            writes.map((write) => write.record),
            owner.sequence + writes.length
          ),
        };
      }
    );
  }

  private async verifyManifest(owner: Owner, input: ManifestInput) {
    if (owner.record_count !== input.count)
      throw new HostedJournalError('conflict', 'The staged snapshot count does not match.');
    let after = { kind: '', id: '' };
    const lines: string[] = [];
    while (lines.length <= MAX_RECORDS) {
      const page = await this.store.manifestPage(owner, after);
      for (const record of page)
        lines.push(`${record.kind}\t${record.id}\t${record.modifiedAt}\t${record.payloadHash}\n`);
      const last = page.at(-1);
      if (!last || page.length < 200) break;
      after = { kind: last.kind, id: last.id };
    }
    const singletonRecords = await Promise.all(
      (['profile', 'cycleContext', 'theme'] as const).map((kind) =>
        this.store.read(owner, kind, journalName(kind).id)
      )
    );
    if (
      lines.length !== input.count ||
      (await sha256(lines.join(''))) !== input.digest ||
      singletonRecords.some((record) => !record?.payload)
    )
      throw new HostedJournalError(
        'conflict',
        'The complete staged snapshot could not be verified.'
      );
  }

  async activate(principal: HostedPrincipal, raw: ManifestInput & { nativeRevision: number }) {
    const grant = nativeGrant.parse(raw);
    const owner = await this.store.authority(principal);
    checkNative(owner, grant, owner.state === 'active' ? 'active' : 'staging');
    const { nativeRevision, ...request } = raw;
    const input = manifestInput.parse(request);
    if (owner.state === 'active') {
      checkNative(owner, { epoch: input.epoch, nativeRevision }, 'active');
      if (owner.manifest_count !== input.count || owner.manifest_digest !== input.digest)
        throw new HostedJournalError('conflict', 'A different snapshot was already activated.');
      return authorityResult(owner);
    }
    checkNative(owner, { epoch: input.epoch, nativeRevision }, 'staging');
    await this.verifyManifest(owner, input);
    await this.store.activate(owner, input.count, input.digest);
    return this.authority(principal);
  }

  async nativeCommit(
    principal: HostedPrincipal,
    raw: NativeCommitInput & { nativeRevision: number }
  ) {
    const grant = nativeGrant.parse(raw);
    checkNative(await this.store.authority(principal), grant, 'active');
    const { nativeRevision, ...request } = raw;
    const input = nativeCommitInput.parse(request);
    validateBatch(input.mutations);
    for (const record of input.mutations) rejectSingletonDelete(record);
    return this.store.mutate(
      principal,
      (owner) => checkNative(owner, { epoch: input.epoch, nativeRevision }, 'active'),
      `native:${input.requestId.toLowerCase()}`,
      input,
      async (owner) => {
        const writes = await Promise.all(
          input.mutations.map(async (record) => {
            const current = await this.store.read(owner, record.kind, record.id);
            if (
              (current?.version ?? null) !== record.expectedVersion ||
              (!current && record.payload === null)
            )
              throw new HostedJournalError(
                'conflict',
                'A native journal record changed. Pull the latest versions before retrying.'
              );
            return newRecord(record, current);
          })
        );
        return {
          writes,
          result: nativeResult(
            writes.map((write) => write.record),
            owner.sequence + writes.length
          ),
        };
      }
    );
  }

  async changes(principal: HostedPrincipal, raw: ChangesInput & { nativeRevision: number }) {
    const grant = nativeGrant.parse(raw);
    const owner = await this.store.authority(principal);
    checkNative(owner, grant, 'active');
    const { nativeRevision, ...request } = raw;
    const input = changesInput.parse(request);
    checkNative(owner, { epoch: input.epoch, nativeRevision }, 'active');
    if (input.cursor > owner.sequence)
      throw new HostedJournalError('invalid_input', 'The hosted journal cursor is invalid.');
    const rows = await this.store.changes(owner, input.cursor);
    let bytes = 0;
    const changes = [];
    let group = [];
    for (const { sequence, batchEnd, record } of rows) {
      group.push({ sequence, record });
      if (sequence !== batchEnd) continue;
      const groupBytes = group.reduce(
        (sum, change) => sum + byteLength(change.record.payload ?? ''),
        0
      );
      if (
        changes.length &&
        (changes.length + group.length > input.limit || bytes + groupBytes > MAX_BATCH_BYTES)
      )
        break;
      changes.push(...group);
      bytes += groupBytes;
      group = [];
    }
    const nextCursor = changes.at(-1)?.sequence ?? input.cursor;
    await this.store.assertUnchanged(owner);
    return { changes, nextCursor, hasMore: nextCursor < owner.sequence };
  }

  async abort(principal: HostedPrincipal, raw: NativeGrant) {
    const input = strictGrant.parse(raw);
    const owner = await this.store.authority(principal);
    checkEpoch(owner, input.epoch);
    if (owner.state === 'cancelled' && owner.native_revision === input.nativeRevision + 1)
      return authorityResult(owner);
    checkNative(owner, input, 'staging');
    await this.store.abort(owner);
    return this.authority(principal);
  }

  async reauthorizeNative(
    principal: HostedPrincipal,
    input: { epoch: string; expectedNativeRevision: number; recoveryId: string }
  ) {
    const parsed = recoveryInput.parse(input);
    const owner = await this.store.authority(principal);
    checkEpoch(owner, parsed.epoch);
    return this.store.reauthorizeNative(owner, parsed.expectedNativeRevision, parsed.recoveryId);
  }

  async revokeNative(principal: HostedPrincipal, raw: NativeGrant) {
    const input = strictGrant.parse(raw);
    const owner = await this.store.authority(principal);
    checkEpoch(owner, input.epoch);
    if (
      owner.state === 'active' &&
      !owner.native_allowed &&
      owner.native_revision === input.nativeRevision + 1
    )
      return authorityResult(owner);
    checkNative(owner, input, 'active');
    await this.store.revoke(owner, 'native');
    return this.authority(principal);
  }
}
