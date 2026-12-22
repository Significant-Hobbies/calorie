import { z } from 'zod';
import { type Authority, JournalCipher } from 'significant-hobbies-hub/hosted-journal';
import type { AuthBindings } from '../../server/auth';
import type { HostedPrincipal } from './contract';
import { HostedJournalRpc } from './index';

export type HostedJournalRuntimeBindings = Pick<
  AuthBindings,
  'DB' | 'AUTH0_ISSUER' | 'AUTH0_MCP_AUDIENCE'
> & {
  HOSTED_JOURNAL_DB?: D1Database;
  HOSTED_JOURNAL_KEYS?: string;
  HOSTED_JOURNAL_MODE?: string;
  HOSTED_JOURNAL_QUALIFICATION_SUBJECT?: string;
};

const unavailable = {
  ok: false as const,
  error: { code: 'unavailable', message: 'Hosted journal service is unavailable.' },
};
const busy = {
  ok: false as const,
  error: { code: 'busy', message: 'Resolve the previous iCloud operation before migration.' },
};
const keyId = z.string().regex(/^[A-Za-z0-9_-]{1,50}$/u);
const keyRing = z.strictObject({
  current: keyId,
  keys: z.record(keyId, z.string().regex(/^[A-Za-z0-9_-]{43}$/u)),
});

async function hostedCipher(raw: string) {
  const config = keyRing.parse(JSON.parse(raw));
  const entries = Object.entries(config.keys);
  if (!entries.length || entries.length > 10 || !Object.hasOwn(config.keys, config.current)) {
    throw new Error('Hosted journal encryption is unavailable.');
  }
  const keys = await Promise.all(
    entries.map(async ([id, value]) => {
      const bytes = Uint8Array.from(
        atob(value.replaceAll('-', '+').replaceAll('_', '/') + '='),
        (character) => character.charCodeAt(0)
      );
      if (bytes.length !== 32) throw new Error('Hosted journal encryption is unavailable.');
      const key = await crypto.subtle.importKey('raw', bytes, 'AES-GCM', false, [
        'encrypt',
        'decrypt',
      ]);
      return [id, key] as const;
    })
  );
  return new JournalCipher(config.current, new Map(keys));
}

/** The old product Worker has its own Apple sessions. Fence the exact linked
 * subject before creating the hosted owner. A previous or in-flight lease
 * is never discarded merely to allow migration. The source journal stays
 * in iCloud; only the retired endpoint's credentials are removed. */
async function fenceLegacyICloud(db: D1Database, subject: string, migrationId: string) {
  await db.batch([
    db
      .prepare(`INSERT INTO mcp_icloud_hosted_fences (subject, created_at, migration_id)
       SELECT ?, ?, ? WHERE NOT EXISTS (
         SELECT 1 FROM mcp_icloud_connections WHERE subject = ? AND lease_id IS NOT NULL
       ) ON CONFLICT(subject) DO UPDATE SET migration_id=excluded.migration_id, authority_epoch=NULL, hosted_retired_at=NULL
       WHERE mcp_icloud_hosted_fences.hosted_retired_at IS NOT NULL
         AND (mcp_icloud_hosted_fences.migration_id IS NULL OR mcp_icloud_hosted_fences.migration_id != excluded.migration_id)`)
      .bind(subject, Date.now(), migrationId, subject),
    db
      .prepare(`DELETE FROM mcp_icloud_connections WHERE subject = ? AND lease_id IS NULL
       AND EXISTS (SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = ?)`)
      .bind(subject, subject),
    db
      .prepare(`DELETE FROM mcp_icloud_pairings WHERE subject = ?
       AND EXISTS (SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = ?)`)
      .bind(subject, subject),
  ]);
  return Boolean(
    await db
      .prepare('SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = ? AND migration_id = ?')
      .bind(subject, migrationId)
      .first()
  );
}

async function bindLegacyAuthority(
  db: D1Database,
  subject: string,
  migrationId: string,
  authority: Authority
) {
  const saved = await db
    .prepare(`UPDATE mcp_icloud_hosted_fences SET authority_epoch=?
    WHERE subject=? AND migration_id=? AND (authority_epoch IS NULL OR authority_epoch=?)`)
    .bind(authority.epoch, subject, migrationId, authority.epoch)
    .run();
  if (saved.meta.changes !== 1) throw new Error('Legacy authority fence changed.');
}

async function retireLegacyAuthority(db: D1Database, subject: string, authority: Authority) {
  if (authority.state !== 'frozen' && authority.state !== 'cancelled') return;
  await db
    .prepare(`UPDATE mcp_icloud_hosted_fences SET hosted_retired_at=COALESCE(hosted_retired_at,?)
    WHERE subject=? AND authority_epoch=?`)
    .bind(Date.now(), subject, authority.epoch)
    .run();
}

type AuthorityResponse =
  | { ok: true; data: Authority }
  | { ok: false; error: { code: string; message: string } };

const principalSchema = z.strictObject({
  issuer: z.string(),
  subject: z.string().regex(/^google-oauth2\\|[A-Za-z0-9._-]{3,256}$/u),
  appleOwnerFingerprint: z.string().regex(/^[0-9a-f]{64}$/u),
});
const migration = z.strictObject({ migrationId: z.string().regex(/^[0-9a-f]{64}$/u) });

export class HostedJournalRuntime {
  private service?: Promise<HostedJournalRpc>;

  constructor(private readonly env: HostedJournalRuntimeBindings) {}

  private authorized(principal: HostedPrincipal, control: boolean) {
    const parsed = principalSchema.safeParse(principal);
    return (
      parsed.success &&
      (control || this.env.HOSTED_JOURNAL_MODE === 'qualification') &&
      parsed.data.subject === this.env.HOSTED_JOURNAL_QUALIFICATION_SUBJECT &&
      parsed.data.issuer === this.env.AUTH0_ISSUER &&
      Boolean(
        this.env.AUTH0_MCP_AUDIENCE && this.env.HOSTED_JOURNAL_DB && this.env.HOSTED_JOURNAL_KEYS
      )
    );
  }

  private async rpc() {
    if (!this.service) this.service = this.createService();
    return this.service;
  }

  private async createService() {
    const db = this.env.HOSTED_JOURNAL_DB;
    const keys = this.env.HOSTED_JOURNAL_KEYS;
    if (!db || db === this.env.DB || !keys)
      throw new Error('Hosted journal configuration is unavailable.');
    return new HostedJournalRpc(db, await hostedCipher(keys), this.env);
  }

  /** Control operations remain available when enrollment/writes are paused. */
  async run<T>(
    principal: HostedPrincipal,
    control: boolean,
    action: (rpc: HostedJournalRpc) => Promise<T>
  ) {
    if (!this.authorized(principal, control)) return unavailable;
    try {
      return await action(await this.rpc());
    } catch {
      return unavailable;
    }
  }

  prepare(principal: HostedPrincipal, raw: { migrationId: string }) {
    return this.run(principal, false, async (rpc) => {
      const input = migration.safeParse(raw);
      if (!input.success)
        return {
          ok: false as const,
          error: { code: 'invalid_input', message: 'Invalid migration identity.' },
        };
      const subject = principal.subject.slice('google-oauth2|'.length);
      if (!(await fenceLegacyICloud(this.env.DB, subject, input.data.migrationId))) return busy;
      const response = await rpc.prepare(principal, input.data);
      if (response.ok) {
        await bindLegacyAuthority(this.env.DB, subject, input.data.migrationId, response.data);
        await retireLegacyAuthority(this.env.DB, subject, response.data);
      }
      return response;
    });
  }

  terminal(
    principal: HostedPrincipal,
    action: (rpc: HostedJournalRpc) => Promise<AuthorityResponse>
  ) {
    return this.run(principal, true, async (rpc) => {
      const response = await action(rpc);
      if (response.ok)
        await retireLegacyAuthority(
          this.env.DB,
          principal.subject.slice('google-oauth2|'.length),
          response.data
        );
      return response;
    });
  }
}
