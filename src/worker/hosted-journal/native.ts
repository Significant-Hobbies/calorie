import { isExtended } from './contract';
import { z } from 'zod';
import { HostedReplicaSync } from 'significant-hobbies-hub/hosted-journal';
import { describeJournalSchema } from '../icloud-records';
import {
  type NativeKind as RecordKind,
  changesInput,
  type ChangesInput,
  HostedJournalError,
  type HostedPrincipal,
  type HostedRecord,
  manifestInput,
  type ManifestInput,
  nativeCommitInput,
  type NativeCommitInput,
  stageInput,
  type StageInput,
} from './contract';
import { authorityResult, type HostedStore, type Owner } from './store';

const nativeGrant = z.object({
  epoch: z.uuid(),
  nativeRevision: z.number().int().positive().safe(),
});
const strictGrant = z.strictObject(nativeGrant.shape);
const eraseInput = manifestInput
  .extend({
    nativeRevision: z.number().int().positive().safe(),
    sequence: z.number().int().nonnegative().safe(),
    confirm: z.literal(true),
  })
  .strict();
export type EraseInput = z.infer<typeof eraseInput>;
const authorizeMcpInput = z.strictObject({
  ...nativeGrant.shape,
  consentRevision: z.number().int().positive().safe(),
  confirm: z.literal(true),
});
export type AuthorizeMcpInput = z.infer<typeof authorizeMcpInput>;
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
  if (
    record.payload === null &&
    !isExtended(record.kind) &&
    !describeJournalSchema(record.kind).deletable
  )
    throw new HostedJournalError(
      'invalid_input',
      'Update singleton settings instead of deleting them.'
    );
}

export class NativeHostedJournal {
  private readonly replica: HostedReplicaSync<RecordKind>;

  constructor(private readonly store: HostedStore) {
    this.replica = new HostedReplicaSync(store);
  }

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
    return this.replica.stage(principal, input, (owner) =>
      checkNative(owner, { epoch: input.epoch, nativeRevision }, 'staging')
    );
  }

  async activate(principal: HostedPrincipal, raw: ManifestInput & { nativeRevision: number }) {
    const grant = nativeGrant.parse(raw);
    const owner = await this.store.authority(principal);
    checkNative(owner, grant, owner.state === 'active' ? 'active' : 'staging');
    const { nativeRevision, ...request } = raw;
    const input = manifestInput.parse(request);
    return this.replica.activate(principal, input, (current) =>
      checkNative(
        current,
        { epoch: input.epoch, nativeRevision },
        current.state === 'active' ? 'active' : 'staging'
      )
    );
  }

  async nativeCommit(
    principal: HostedPrincipal,
    raw: NativeCommitInput & { nativeRevision: number }
  ) {
    const grant = nativeGrant.parse(raw);
    checkNative(await this.store.authority(principal), grant, 'active');
    const { nativeRevision, ...request } = raw;
    const input = nativeCommitInput.parse(request);
    for (const record of input.mutations) rejectSingletonDelete(record);
    return this.replica.commit(principal, input, (owner) =>
      checkNative(owner, { epoch: input.epoch, nativeRevision }, 'active')
    );
  }

  async changes(principal: HostedPrincipal, raw: ChangesInput & { nativeRevision: number }) {
    const grant = nativeGrant.parse(raw);
    const owner = await this.store.authority(principal);
    checkNative(owner, grant, 'active');
    const { nativeRevision, ...request } = raw;
    const input = changesInput.parse(request);
    return this.replica.changes(principal, input, (current) =>
      checkNative(current, { epoch: input.epoch, nativeRevision }, 'active')
    );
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

  async authorizeMcp(principal: HostedPrincipal, raw: AuthorizeMcpInput) {
    const input = authorizeMcpInput.parse(raw);
    const owner = await this.store.authority(principal);
    checkNative(owner, input, 'active');
    return this.store.grantMcp(owner, input.consentRevision);
  }

  async erase(principal: HostedPrincipal, raw: EraseInput) {
    const input = eraseInput.parse(raw);
    const owner = await this.store.authority(principal);
    checkEpoch(owner, input.epoch);
    const expected = { sequence: input.sequence, count: input.count, digest: input.digest };
    if (owner.state === 'frozen' && owner.native_revision === input.nativeRevision + 1) {
      return this.store.eraseActive(owner, expected);
    }
    checkNative(owner, input, 'active');
    return this.store.eraseActive(owner, expected);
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
