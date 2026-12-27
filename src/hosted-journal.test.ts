import { readFile } from 'node:fs/promises';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { getPlatformProxy } from 'wrangler';
import { ownerKey, sha256 } from 'significant-hobbies-hub/hosted-journal';
import { HostedJournalRuntime } from './worker/hosted-journal/runtime';
import type { HostedPrincipal, HostedRecord, StageInput } from './worker/hosted-journal/contract';
import { JournalCipher, snapshotDigest } from './worker/hosted-journal/crypto';
import { HostedJournalRpc } from './worker/hosted-journal/index';
import { scanRecords } from './worker/hosted-journal/records';

const issuer = 'https://fleet-test.us.auth0.com/';
const audience = 'https://mcp.significanthobbies.com/calorie/mcp';
const environment = { AUTH0_ISSUER: issuer, AUTH0_MCP_AUDIENCE: audience };
const subject = 'google-oauth2|synthetic-owner';
const principal = { issuer, subject, appleOwnerFingerprint: 'a'.repeat(64) };
const foodId = '00000000-0000-4000-8000-000000000001';
const entryId = '00000000-0000-4000-8000-000000000002';
const stamp = '2026-11-01T05:30:00Z';
const nutrition = { calories: 100, protein: 4, carbohydrates: 20, fat: 1, fibre: 2 };
const food = {
  name: 'Synthetic private apple',
  servingName: 'piece',
  nutrients: nutrition,
  isFavorite: false,
  isArchived: false,
  isCustom: true,
};
const fixture = [
  { kind: 'food', id: foodId, data: { ...food, futureNativeField: 'preserve this' } },
  {
    kind: 'foodEntry',
    id: entryId,
    data: {
      foodID: foodId.toUpperCase(),
      foodName: food.name,
      meal: 'Breakfast',
      timestamp: stamp,
      servings: 1,
      nutrients: nutrition,
    },
  },
  {
    kind: 'waterEntry',
    id: '00000000-0000-4000-8000-000000000003',
    data: { timestamp: stamp, millilitres: 200 },
  },
  {
    kind: 'weightEntry',
    id: '00000000-0000-4000-8000-000000000004',
    data: { date: stamp, kilograms: 65 },
  },
  {
    kind: 'routine',
    id: '00000000-0000-4000-8000-000000000005',
    data: { name: 'Synthetic reminder', period: 'Morning', isArchived: false },
  },
  {
    kind: 'checkIn',
    id: '00000000-0000-4000-8000-000000000006',
    data: { routineID: '00000000-0000-4000-8000-000000000005', date: stamp },
  },
  {
    kind: 'goalCycle',
    id: '00000000-0000-4000-8000-000000000007',
    data: {
      kind: 'cut',
      goal: 'Synthetic goal',
      startOn: '2026-11-01',
      createdAt: stamp,
      updatedAt: stamp,
    },
  },
  {
    kind: 'profile',
    id: '00000000-0000-0000-0000-0000000000a1',
    data: {
      name: 'Synthetic profile',
      goal: 'Maintain',
      activity: 'Moderate',
      waterTargetMillilitres: 2500,
    },
  },
  {
    kind: 'cycleContext',
    id: '00000000-0000-0000-0000-0000000000a2',
    data: { enabled: true, typicalCycleDays: 28, latestPeriodStart: stamp },
  },
  { kind: 'theme', id: '00000000-0000-0000-0000-0000000000a3', data: { theme: 'Dark' } },
  {
    kind: 'dailyNote',
    id: '2026-11-01',
    data: { date: '2026-11-01', text: 'Synthetic sensitive daily note' },
  },
] as const;

function snapshot(): StageInput['records'] {
  return fixture.map(({ kind, id, data }) => ({
    kind,
    id,
    sourceModifiedAt: -62_135_596_800_000,
    payload: JSON.stringify({
      ...data,
      recordType: kind,
      ...(['profile', 'cycleContext', 'theme', 'dailyNote'].includes(kind)
        ? {}
        : { id: id.toUpperCase() }),
    }),
  }));
}

function unwrap<T>(
  response: { ok: true; data: T } | { ok: false; error: { code: string; message: string } }
): T {
  if (!response.ok) throw new Error(`${response.error.code}: ${response.error.message}`);
  return response.data;
}

let platform: Awaited<
  ReturnType<typeof getPlatformProxy<{ HOSTED_TEST_DB: D1Database; LEGACY_TEST_DB: D1Database }>>
>;
let db: D1Database;
let rpc: HostedJournalRpc;
let cipher: JournalCipher;
let pair: CryptoKeyPair;
let keys: Parameters<typeof import('./server/auth0-mcp').verifyCalorieAuth0Grant>[2];
const migrationId = '1'.repeat(64);
let writeAuthorization: string;
let active: Awaited<ReturnType<typeof qualify>>;

function base64(value: string | ArrayBuffer) {
  const bytes = typeof value === 'string' ? new TextEncoder().encode(value) : new Uint8Array(value);
  return btoa(String.fromCharCode(...bytes))
    .replaceAll('+', '-')
    .replaceAll('/', '_')
    .replaceAll('=', '');
}
async function bearer(scope: string, sub = subject, permissions?: string[]) {
  const now = Math.floor(Date.now() / 1000);
  const header = base64(JSON.stringify({ alg: 'RS256', kid: 'synthetic' }));
  const payload = base64(
    JSON.stringify({
      iss: issuer,
      aud: audience,
      sub,
      iat: now,
      exp: now + 300,
      scope,
      permissions,
    })
  );
  const input = `${header}.${payload}`;
  const signature = await crypto.subtle.sign(
    'RSASSA-PKCS1-v1_5',
    pair.privateKey,
    new TextEncoder().encode(input)
  );
  return `Bearer ${input}.${base64(signature)}`;
}

async function qualify(owner: HostedPrincipal, migration = migrationId) {
  const authority = unwrap(await rpc.prepare(owner, { migrationId: migration }));
  const request = {
    epoch: authority.epoch,
    nativeRevision: authority.nativeRevision,
    requestId: crypto.randomUUID(),
    records: snapshot(),
  };
  const staged = unwrap(await rpc.stage(owner, request));
  const replay = unwrap(await rpc.stage(owner, request));
  const digest = await snapshotDigest(staged.records);
  const badManifest = await rpc.activate(owner, {
    epoch: authority.epoch,
    nativeRevision: authority.nativeRevision,
    count: request.records.length,
    digest: '0'.repeat(64),
  });
  return {
    ...unwrap(
      await rpc.activate(owner, {
        epoch: authority.epoch,
        nativeRevision: authority.nativeRevision,
        count: request.records.length,
        digest,
      })
    ),
    staged,
    replay,
    badManifest,
  };
}

async function tool(name: string, args: unknown, authorization = writeAuthorization) {
  return rpc.tool(principal, {
    authorization,
    epoch: active.epoch,
    consentRevision: active.consentRevision,
    tool: name,
    args,
  });
}

function publicRecord(response: Awaited<ReturnType<typeof tool>>) {
  return unwrap(response) as {
    kind: string;
    id: string;
    version: string;
    modifiedAt: number;
    data: Record<string, unknown> | null;
  };
}

beforeAll(async () => {
  platform = await getPlatformProxy({
    configPath: 'src/worker/hosted-journal/wrangler.synthetic.json',
    persist: false,
    envFiles: [],
    remoteBindings: false,
  });
  db = platform.env.HOSTED_TEST_DB;
  const schema = await readFile(
    new URL('../hosted-migrations/0001_hosted_journal.sql', import.meta.url),
    'utf8'
  );
  await db.batch(
    schema
      .split(';')
      .filter((statement) => statement.trim())
      .map((statement) => db.prepare(statement))
  );
  const key = await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, [
    'encrypt',
    'decrypt',
  ]);
  pair = (await crypto.subtle.generateKey(
    {
      name: 'RSASSA-PKCS1-v1_5',
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: 'SHA-256',
    },
    true,
    ['sign', 'verify']
  )) as CryptoKeyPair;
  const jwk = await crypto.subtle.exportKey('jwk', pair.publicKey);
  keys = [{ ...jwk, kty: 'RSA', alg: 'RS256', kid: 'synthetic' }];
  cipher = new JournalCipher('test-key', new Map([['test-key', key]]));
  rpc = new HostedJournalRpc(db, cipher, environment, keys);
  writeAuthorization = await bearer('calorie.read calorie.write');
  active = await qualify(principal);
}, 30_000);
afterAll(async () => {
  await platform?.dispose();
});

describe('isolated hosted journal SQL authority', () => {
  it('uses the exact pinned shared core schema', async () => {
    expect(
      await readFile(
        new URL('../hosted-migrations/0001_hosted_journal.sql', import.meta.url),
        'utf8'
      )
    ).toBe(
      await readFile(
        new URL(import.meta.resolve('significant-hobbies-hub/hosted-journal/schema.sql')),
        'utf8'
      )
    );
  });

  it('stages all native domains losslessly and returns an owner-scoped monotonic feed', async () => {
    expect(active).toMatchObject({
      state: 'active',
      mcpAllowed: true,
      nativeAllowed: true,
      sequence: fixture.length,
    });
    const page = unwrap(
      await rpc.changes(principal, {
        epoch: active.epoch,
        nativeRevision: active.nativeRevision,
        cursor: 0,
        limit: 5,
      })
    );
    expect(active.replay).toEqual(active.staged);
    expect(active.badManifest).toMatchObject({ ok: false, error: { code: 'conflict' } });
    expect(page.changes.map((change) => change.sequence)).toEqual(
      fixture.map((_record, index) => index + 1)
    );
    expect(page.hasMore).toBe(false);
    expect(
      await rpc.changes(principal, {
        epoch: active.epoch,
        nativeRevision: active.nativeRevision,
        cursor: 5,
        limit: 1,
      })
    ).toMatchObject({ ok: false, error: { code: 'invalid_input' } });
    const remainder = unwrap(
      await rpc.changes(principal, {
        epoch: active.epoch,
        nativeRevision: active.nativeRevision,
        cursor: page.nextCursor,
        limit: 20,
      })
    );
    expect(remainder.hasMore).toBe(false);
    expect([...page.changes, ...remainder.changes].map(({ record }) => record.payload)).toEqual(
      snapshot().map((record) => record.payload)
    );
    expect(await rpc.authority({ ...principal, subject: 'google-oauth2|other' })).toMatchObject({
      ok: false,
      error: { code: 'not_found' },
    });
    expect(
      await rpc.prepare(
        { ...principal, subject: 'google-oauth2|other' },
        { migrationId: '2'.repeat(64) }
      )
    ).toMatchObject({ ok: false });
    // Neither sensitive payloads nor request contents appear in any database column.
    for (const table of ['hosted_records', 'hosted_changes', 'hosted_receipts']) {
      const rows = JSON.stringify((await db.prepare(`SELECT * FROM ${table}`).all()).results);
      expect(rows).not.toContain('Synthetic sensitive daily note');
      expect(rows).not.toContain('Synthetic private apple');
      expect(rows).not.toContain('preserve this');
    }
  });

  it('uses delegated scope, exact subject, confirmation and active authority for every tool', async () => {
    const id = crypto.randomUUID();
    const readAuthorization = await bearer('calorie.read', subject, [
      'calorie.read',
      'calorie.write',
    ]);
    expect(
      await tool('get_journal_record', { kind: 'food', id: foodId }, readAuthorization)
    ).toMatchObject({ ok: true, state: 'read' });
    expect(
      await tool(
        'create_journal_record',
        { kind: 'food', id, data: food, confirm: true },
        readAuthorization
      )
    ).toMatchObject({ ok: false, error: { code: 'insufficient_scope' } });
    expect(
      await tool(
        'get_journal_record',
        { kind: 'food', id: foodId },
        await bearer('calorie.read calorie.write', 'google-oauth2|other')
      )
    ).toMatchObject({ ok: false });
    expect(
      await tool('create_journal_record', { kind: 'food', id, data: food, confirm: false })
    ).toMatchObject({ ok: false, error: { code: 'invalid_input' } });
    expect(
      await rpc.tool(principal, {
        authorization: writeAuthorization,
        epoch: active.epoch,
        consentRevision: active.consentRevision - 1,
        tool: 'get_journal_record',
        args: { kind: 'food', id: foodId },
      })
    ).toMatchObject({ ok: false, error: { code: 'consent_changed' } });
  });

  it('commits saved-food logging with last-used atomically, stable receipt replay and CAS tombstones', async () => {
    const id = crypto.randomUUID();
    const create = { kind: 'food', id, data: food, confirm: true };
    const saved = publicRecord(await tool('create_journal_record', create));
    expect(publicRecord(await tool('create_journal_record', create))).toEqual(saved);
    expect(
      await tool('create_journal_record', { ...create, data: { ...food, name: 'Other' } })
    ).toMatchObject({ ok: false, error: { code: 'conflict' } });
    const entry = crypto.randomUUID();
    const log = {
      id: entry,
      foodId: id,
      meal: 'Lunch',
      servings: 2.5,
      timestamp: stamp,
      confirm: true,
    };
    const beforeLog = unwrap(await rpc.authority(principal)).sequence;
    const logged = publicRecord(await tool('log_saved_food', log));
    const atomicPage = unwrap(
      await rpc.changes(principal, {
        epoch: active.epoch,
        nativeRevision: active.nativeRevision,
        cursor: beforeLog,
        limit: 1,
      })
    );
    expect(atomicPage.changes.map(({ record }) => record.id)).toEqual([entry, id]);
    expect(atomicPage.nextCursor).toBe(beforeLog + 2);
    expect(logged.data?.nutrients).toMatchObject({ calories: 250, protein: 10, fibre: 5 });
    expect(publicRecord(await tool('log_saved_food', log))).toEqual(logged);
    expect(await tool('log_saved_food', { ...log, servings: 3 })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    const used = publicRecord(await tool('get_journal_record', { kind: 'food', id }));
    expect(used.version).not.toBe(saved.version);
    expect(used.data?.lastUsedAt).toBe(stamp);
    const patch = {
      kind: 'foodEntry',
      id: entry,
      expectedVersion: logged.version,
      data: { servings: 3 },
      confirm: true,
    };
    const updated = publicRecord(await tool('update_journal_record', patch));
    expect(updated.data?.nutrients).toMatchObject({ calories: 300, protein: 12 });
    expect(publicRecord(await tool('update_journal_record', patch))).toEqual(updated);
    expect(await tool('update_journal_record', { ...patch, data: { servings: 4 } })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    const remove = {
      kind: 'foodEntry',
      id: entry,
      expectedVersion: updated.version,
      confirm: true,
    };
    const tombstone = publicRecord(await tool('delete_journal_record', remove));
    expect(tombstone.data).toBeNull();
    expect(publicRecord(await tool('delete_journal_record', remove))).toEqual(tombstone);
    expect(
      publicRecord(await tool('get_journal_record', { kind: 'foodEntry', id: entry }))
    ).toEqual(tombstone);
    expect(
      publicRecord(
        await tool('delete_journal_record', {
          kind: 'food',
          id,
          expectedVersion: used.version,
          confirm: true,
        })
      ).data
    ).toBeNull();
  });

  it('rolls back both records and request receipt if the second atomic log change fails', async () => {
    const id = crypto.randomUUID();
    const request = { id, foodId, meal: 'Snack', servings: 2, timestamp: stamp, confirm: true };
    const before = publicRecord(await tool('get_journal_record', { kind: 'food', id: foodId }));
    await db
      .prepare(
        "CREATE TRIGGER reject_synthetic_food_change BEFORE INSERT ON hosted_changes WHEN NEW.kind = 'food' BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END"
      )
      .run();
    try {
      expect(await tool('log_saved_food', request)).toMatchObject({
        ok: false,
        state: 'indeterminate',
      });
      expect(await tool('get_journal_record', { kind: 'foodEntry', id })).toMatchObject({
        ok: false,
        error: { code: 'not_found' },
      });
      expect(publicRecord(await tool('get_journal_record', { kind: 'food', id: foodId }))).toEqual(
        before
      );
    } finally {
      await db.prepare('DROP TRIGGER reject_synthetic_food_change').run();
    }
    const created = publicRecord(await tool('log_saved_food', request));
    expect(publicRecord(await tool('log_saved_food', request))).toEqual(created);
  });

  it('supports typed existing journal domains and bounded derived read surfaces', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|domain-owner',
      appleOwnerFingerprint: '4'.repeat(64),
    };
    const authority = await qualify(owner, '7'.repeat(64));
    const authorization = await bearer('calorie.read calorie.write', owner.subject);
    const call = (name: string, args: unknown) =>
      rpc.tool(owner, {
        authorization,
        epoch: authority.epoch,
        consentRevision: authority.consentRevision,
        tool: name,
        args,
      });
    for (const { kind, id, data } of fixture) {
      const record = publicRecord(await call('get_journal_record', { kind, id }));
      expect(record.data).toMatchObject(
        Object.fromEntries(
          Object.entries(data).filter(
            ([key]) =>
              !['futureNativeField', 'date'].includes(key) ||
              kind === 'weightEntry' ||
              kind === 'checkIn'
          )
        )
      );
      expect(await call('get_journal_record_schema', { kind })).toMatchObject({ ok: true });
      const list = unwrap(await call('list_journal_records', { kind, limit: 20 })) as {
        items: { id: string }[];
      };
      expect(list.items.some((item) => item.id === id)).toBe(true);
      if (['food', 'foodEntry'].includes(kind)) continue;
      const patch = Object.fromEntries(
        Object.entries(data).filter(([key]) => key !== 'date' || kind !== 'dailyNote')
      );
      const updated = publicRecord(
        await call('update_journal_record', {
          kind,
          id,
          data: patch,
          expectedVersion: record.version,
          confirm: true,
        })
      );
      expect(updated.version).not.toBe(record.version);
      if (['profile', 'cycleContext', 'theme'].includes(kind)) {
        expect(
          await call('delete_journal_record', {
            kind,
            id,
            expectedVersion: updated.version,
            confirm: true,
          })
        ).toMatchObject({ ok: false });
      } else {
        // Exercise stable create/update/delete on a new record without destroying fixture source data.
        const newId = kind === 'dailyNote' ? '2026-11-02' : crypto.randomUUID();
        const created = publicRecord(
          await call('create_journal_record', { kind, id: newId, data: patch, confirm: true })
        );
        expect(
          publicRecord(
            await call('delete_journal_record', {
              kind,
              id: newId,
              expectedVersion: created.version,
              confirm: true,
            })
          ).data
        ).toBeNull();
      }
    }
    expect(await call('search_saved_foods', { q: 'Synthetic private apple' })).toMatchObject({
      ok: true,
      data: { total: 1, source: 'hosted-journal' },
    });
    expect(
      await call('get_daily_nutrition', { date: '2026-11-01', timezone: 'UTC' })
    ).toMatchObject({
      ok: true,
      data: { totals: { calories: 100, waterMl: 200 }, source: 'hosted-journal' },
    });
    expect(
      await call('get_nutrition_history', {
        start: '2026-11-01',
        end: '2026-11-02',
        timezone: 'UTC',
      })
    ).toMatchObject({ ok: true, data: { total: 2 } });
    expect(await call('list_goal_cycles', {})).toMatchObject({ ok: true, data: { total: 1 } });
  }, 30_000);

  it('applies explicit hosted daily context and routine completion as replayable atomic semantic actions', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|semantic-owner',
      appleOwnerFingerprint: 'e'.repeat(64),
    };
    const authority = await qualify(owner, '2'.repeat(64));
    const authorization = await bearer('calorie.read calorie.write', owner.subject);
    const call = (name: string, args: unknown, token = authorization) =>
      rpc.tool(owner, {
        authorization: token,
        epoch: authority.epoch,
        consentRevision: authority.consentRevision,
        tool: name,
        args,
      });
    const daily = {
      date: '2026-11-01',
      timezone: 'Asia/Kolkata',
      requestId: crypto.randomUUID(),
      weightKilograms: 66,
      note: '  Updated synthetic context  ',
      cycle: { enabled: false },
      confirm: true,
    };
    const readAuthorization = await bearer('calorie.read', owner.subject);
    expect(await call('set_daily_context', daily, readAuthorization)).toMatchObject({
      ok: false,
      error: { code: 'insufficient_scope' },
    });
    expect(await call('set_daily_context', { ...daily, confirm: false })).toMatchObject({
      ok: false,
      error: { code: 'invalid_input' },
    });
    const before = unwrap(await rpc.authority(owner));
    await db
      .prepare(`CREATE TRIGGER reject_synthetic_context_change BEFORE INSERT ON hosted_changes
      WHEN NEW.kind='dailyNote' AND NEW.record_id='2026-11-01' BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END`)
      .run();
    try {
      expect(await call('set_daily_context', daily)).toMatchObject({
        ok: false,
        state: 'indeterminate',
        error: { code: 'execution_unconfirmed' },
      });
      expect(unwrap(await rpc.authority(owner))).toEqual(before);
      expect(
        unwrap(await call('get_journal_record', { kind: 'weightEntry', id: fixture[3].id }))
      ).toMatchObject({ data: { kilograms: 65 } });
      expect(
        await call('get_journal_record', { kind: 'weightEntry', id: daily.requestId })
      ).toMatchObject({ ok: false, error: { code: 'not_found' } });
      expect(unwrap(await call('get_journal_record', { kind: 'cycleContext' }))).toMatchObject({
        data: { enabled: true },
      });
    } finally {
      await db.prepare('DROP TRIGGER reject_synthetic_context_change').run();
    }
    const result = await call('set_daily_context', daily);
    expect(result).toMatchObject({
      ok: true,
      state: 'applied',
      data: {
        date: daily.date,
        timezone: daily.timezone,
        weight: { id: daily.requestId, data: { kilograms: 66, date: '2026-10-31T18:30:00Z' } },
        note: { data: { text: 'Updated synthetic context' } },
        cycle: { data: { enabled: false, latestPeriodStart: null, typicalCycleDays: null } },
      },
    });
    expect(await call('set_daily_context', daily)).toEqual(result);
    expect(await call('set_daily_context', { ...daily, weightKilograms: 67 })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    const changes = unwrap(
      await rpc.changes(owner, {
        epoch: authority.epoch,
        nativeRevision: authority.nativeRevision,
        cursor: before.sequence,
        limit: 20,
      })
    );
    expect(changes.changes.map(({ record }) => record.kind).sort()).toEqual([
      'cycleContext',
      'dailyNote',
      'weightEntry',
      'weightEntry',
    ]);
    expect(
      changes.changes.find(({ record }) => record.id === fixture[3].id)?.record.payload
    ).toBeNull();
    expect(changes.nextCursor).toBe(before.sequence + 4);
    const clear = { ...daily, requestId: crypto.randomUUID(), weightKilograms: null, note: '   ' };
    expect(await call('set_daily_context', clear)).toMatchObject({
      ok: true,
      data: { weight: null, note: null },
    });
    expect(
      unwrap(await call('get_journal_record', { kind: 'weightEntry', id: daily.requestId }))
    ).toMatchObject({ data: null });
    expect(
      unwrap(await call('get_journal_record', { kind: 'dailyNote', id: daily.date }))
    ).toMatchObject({ data: null });
    const set = {
      routineId: fixture[4].id,
      date: '2026-11-02',
      timezone: 'Asia/Kolkata',
      completed: true,
      confirm: true,
    };
    const one = { ...set, requestId: crypto.randomUUID() };
    const two = { ...set, requestId: crypto.randomUUID() };
    const both = await Promise.all([
      call('set_routine_check_in', one),
      call('set_routine_check_in', two),
    ]);
    expect(both[0]).toMatchObject({ ok: true, state: 'applied', data: { completed: true } });
    expect(both[1]).toEqual(both[0]);
    expect(await call('set_routine_check_in', one)).toEqual(both[0]);
    const list = unwrap(await call('list_journal_records', { kind: 'checkIn', limit: 20 })) as {
      items: { id: string }[];
    };
    expect(list.items).toHaveLength(2);
    expect(
      await call('set_routine_check_in', {
        ...set,
        requestId: crypto.randomUUID(),
        completed: false,
      })
    ).toMatchObject({ ok: true, data: { completed: false, checkIn: null } });
    const after = unwrap(await call('list_journal_records', { kind: 'checkIn', limit: 20 })) as {
      items: { id: string }[];
    };
    expect(after.items.map((item) => item.id)).toEqual([fixture[5].id]);
  }, 30_000);

  it('matches native target, score, timing and fasting semantics across encrypted journal reads', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|summary-owner',
      appleOwnerFingerprint: '5'.repeat(64),
    };
    const authority = await qualify(owner, '4'.repeat(64));
    const authorization = await bearer('calorie.read calorie.write', owner.subject);
    const call = (name: string, args: unknown) =>
      rpc.tool(owner, {
        authorization,
        epoch: authority.epoch,
        consentRevision: authority.consentRevision,
        tool: name,
        args,
      });
    const profile = unwrap(await call('get_journal_record', { kind: 'profile' })) as {
      version: string;
    };
    expect(
      await call('update_journal_record', {
        kind: 'profile',
        expectedVersion: profile.version,
        confirm: true,
        data: {
          manualMacroTargets: { calories: 100, protein: 4, carbohydrates: 20, fat: 1, fibre: 2 },
          wakeTime: '06:30',
          sleepHours: 8,
          fastingThresholdHours: 14,
        },
      })
    ).toMatchObject({ ok: true });
    const goal = unwrap(
      await call('get_journal_record', { kind: 'goalCycle', id: fixture[6].id })
    ) as { version: string };
    expect(
      await call('update_journal_record', {
        kind: 'goalCycle',
        id: fixture[6].id,
        expectedVersion: goal.version,
        confirm: true,
        data: { calorieRange: [100, 150], proteinRange: [4, 6] },
      })
    ).toMatchObject({ ok: true });
    const prior = { ...fixture[1].data, timestamp: '2026-10-31T12:00:00Z' };
    expect(
      await call('create_journal_record', {
        kind: 'foodEntry',
        id: crypto.randomUUID(),
        data: prior,
        confirm: true,
      })
    ).toMatchObject({ ok: true });
    const day = { date: '2026-11-01', timezone: 'Asia/Kolkata' };
    const summary = await call('get_daily_nutrition', day);
    expect(summary).toMatchObject({
      ok: true,
      state: 'read',
      data: {
        totals: { calories: 100, proteinG: 4, carbsG: 20, fatG: 1, fibreG: 2, waterMl: 200 },
        targetExplanation: {
          target: { calories: 100, protein: 4, carbohydrates: 20, fat: 1, fibre: 2 },
          isEstimate: false,
        },
        dailyScoreTargets: {
          calorieRange: [100, 150],
          calorieTarget: 100,
          proteinTarget: 4,
          fibreTarget: 2,
        },
        dailyScore: {
          score: 100,
          calorieFactor: 1,
          proteinFactor: 1,
          fibreFactor: 1,
          fallbackCount: 0,
        },
        fasting: {
          thresholdHours: 14,
          completed: [
            { startAt: Date.parse(prior.timestamp), endAt: Date.parse(stamp), durationHours: 17.5 },
          ],
        },
        guidance: expect.arrayContaining([
          {
            id: 'sleep',
            title: 'Wind-down meal',
            timing: 'Finish a larger meal 2–3 hours before sleep',
            explanation:
              'Using your 22:00 bedtime preference. This is a comfort estimate, not a medical rule.',
          },
          expect.objectContaining({ id: 'fast', timing: 'Your reporting threshold is 14 hours' }),
        ]),
      },
    });
    const saved = unwrap(await call('get_journal_record', { kind: 'food', id: foodId })) as {
      version: string;
    };
    expect(
      await call('update_journal_record', {
        kind: 'food',
        id: foodId,
        expectedVersion: saved.version,
        confirm: true,
        data: { nutrients: { calories: 250, protein: 4, carbohydrates: 20, fat: 1, fibre: 2 } },
      })
    ).toMatchObject({ ok: true });
    expect(await call('get_daily_nutrition', day)).toMatchObject({
      ok: true,
      data: {
        totals: { calories: 100 },
        dailyScore: { score: 50, calorieFactor: 0, fallbackCount: 0, nutrients: { calories: 250 } },
      },
    });
    const edited = unwrap(await call('get_journal_record', { kind: 'food', id: foodId })) as {
      version: string;
    };
    expect(
      await call('update_journal_record', {
        kind: 'food',
        id: foodId,
        expectedVersion: edited.version,
        confirm: true,
        data: { isArchived: true },
      })
    ).toMatchObject({ ok: true });
    expect(await call('get_daily_nutrition', day)).toMatchObject({
      ok: true,
      data: { dailyScore: { score: 100, fallbackCount: 1, nutrients: { calories: 100 } } },
    });
    expect(await call('search_saved_foods', { q: food.name, status: 'active' })).toMatchObject({
      ok: true,
      data: { total: 0, items: [] },
    });
    expect(await call('search_saved_foods', { q: food.name, status: 'archived' })).toMatchObject({
      ok: true,
      data: { total: 1, items: [{ id: foodId }] },
    });
    const currentProfile = unwrap(await call('get_journal_record', { kind: 'profile' })) as {
      version: string;
    };
    expect(
      await call('update_journal_record', {
        kind: 'profile',
        expectedVersion: currentProfile.version,
        confirm: true,
        data: {
          manualMacroTargets: null,
          age: 30,
          heightCentimetres: 175,
          weightKilograms: 72,
          equationProfile: 'Mifflin–St Jeor (+5 constant)',
        },
      })
    ).toMatchObject({ ok: true });
    expect(await call('get_daily_nutrition', day)).toMatchObject({
      ok: true,
      data: {
        targetExplanation: {
          target: {
            calories: 2586.5625,
            protein: 161.66015625,
            carbohydrates: 290.98828125,
            fat: 86.21875,
            fibre: 28,
          },
          title: 'Estimated daily targets',
          isEstimate: true,
          detail:
            'Mifflin–St Jeor: resting energy 1,669 × 1.55 activity, then +0 kcal for maintain. This is an estimate, not medical advice.',
        },
      },
    });
    expect(
      await call('get_nutrition_history', {
        start: '2026-10-31',
        end: '2026-11-02',
        timezone: day.timezone,
        offset: 1,
        limit: 1,
      })
    ).toMatchObject({
      ok: true,
      data: {
        total: 3,
        nextOffset: 2,
        items: [{ date: day.date, calories: 100, fatG: 1, waterMl: 200 }],
      },
    });
    // Havana's local midnight repeats at the DST transition. Both UTC instants
    // belong to November 1 and must contribute to the same native day.
    expect(
      await call('create_journal_record', {
        kind: 'waterEntry',
        id: crypto.randomUUID(),
        confirm: true,
        data: { timestamp: '2026-11-01T04:30:00Z', millilitres: 75 },
      })
    ).toMatchObject({ ok: true });
    expect(
      await call('get_daily_nutrition', { date: '2026-11-01', timezone: 'America/Havana' })
    ).toMatchObject({ ok: true, data: { totals: { waterMl: 275 } } });
    expect(
      await call('get_nutrition_history', {
        start: '2026-11-01',
        end: '2026-11-01',
        timezone: 'America/Havana',
      })
    ).toMatchObject({ ok: true, data: { items: [{ date: '2026-11-01', waterMl: 275 }] } });
  }, 30_000);

  it('streams past the old 6,000-row cap without retaining previous pages', async () => {
    const count = 6020;
    let cursor = 0;
    const store = {
      scanPage(_owner: unknown, after: { kind: string; id: string }) {
        expect(after.id).toBe(cursor ? String(cursor).padStart(5, '0') : '');
        const page = Array.from({ length: Math.min(200, count - cursor) }, (_, index) => ({
          kind: 'waterEntry',
          id: String(cursor + index + 1).padStart(5, '0'),
          version: 'synthetic',
          modifiedAt: 1,
          payload: JSON.stringify({ timestamp: stamp, millilitres: 50 }),
        }));
        cursor += page.length;
        return page;
      },
    };
    const context = { store, owner: {} } as unknown as Parameters<typeof scanRecords>[0];
    let seen = 0;
    for await (const record of scanRecords(context, ['waterEntry'])) {
      seen += 1;
      expect(record.id).toBe(String(seen).padStart(5, '0'));
    }
    expect(seen).toBe(count);
  });

  it('reads a single day and paginated history from a journal beyond the former full-scan byte cap', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|large-journal',
      appleOwnerFingerprint: '6'.repeat(64),
    };
    const authority = await qualify(owner, '6'.repeat(64));
    const start = performance.now();
    const total = 100;
    // Bulk seed the real encrypted ledger projection/change feed for this read-scale
    // test. The native and MCP write APIs are exercised by the separate CAS tests.
    const ownerId = await ownerKey('calorie', owner);
    let rawBytes = 0;
    for (let offset = 0; offset < total; offset += 10) {
      const rows = await Promise.all(
        Array.from({ length: Math.min(10, total - offset) }, async (_, index) => {
          const id = crypto.randomUUID(),
            version = crypto.randomUUID();
          const modifiedAt = Date.parse(stamp),
            sequence = authority.sequence + offset + index + 1;
          const payload = JSON.stringify({
            id: id.toUpperCase(),
            recordType: 'waterEntry',
            timestamp: `2026-10-${String(((offset + index) % 30) + 1).padStart(2, '0')}T00:00:00Z`,
            millilitres: 50,
            futureNativeField: 'x'.repeat(90000),
          });
          rawBytes += new TextEncoder().encode(payload).length;
          const context = [
            'record',
            ownerId,
            authority.epoch,
            'waterEntry',
            id,
            version,
            modifiedAt,
            sequence,
            sequence,
          ];
          const sealed = await cipher.seal(payload, context);
          const digest = await cipher.seal(await sha256(payload), [...context, 'manifest']);
          const values = [
            ownerId,
            'waterEntry',
            id,
            version,
            modifiedAt,
            sequence,
            sequence,
            sealed,
          ] as const;
          return [
            db
              .prepare(
                `INSERT INTO hosted_records(owner_id,kind,record_id,version,modified_at,sequence,batch_end,sealed,digest_sealed) VALUES (?,?,?,?,?,?,?,?,?)`
              )
              .bind(...values, digest),
            db
              .prepare(
                `INSERT INTO hosted_changes(owner_id,kind,record_id,version,modified_at,sequence,batch_end,sealed) VALUES (?,?,?,?,?,?,?,?)`
              )
              .bind(...values),
          ];
        })
      );
      await db.batch(rows.flat());
    }
    await db
      .prepare(
        'UPDATE hosted_authorities SET sequence=sequence+?,record_count=record_count+? WHERE owner_id=?'
      )
      .bind(total, total, ownerId)
      .run();
    expect(rawBytes).toBeGreaterThan(8_000_000);
    const authorization = await bearer('calorie.read', owner.subject);
    const call = (name: string, args: unknown) =>
      rpc.tool(owner, {
        authorization,
        epoch: authority.epoch,
        consentRevision: authority.consentRevision,
        tool: name,
        args,
      });
    const readStart = performance.now();
    expect(
      await call('get_daily_nutrition', { date: '2026-11-01', timezone: 'UTC' })
    ).toMatchObject({ ok: true, data: { totals: { calories: 100, waterMl: 200, fatG: 1 } } });
    const dailyMs = performance.now() - readStart;
    const historyStart = performance.now();
    expect(
      await call('get_nutrition_history', {
        start: '2026-10-31',
        end: '2026-11-02',
        timezone: 'UTC',
        offset: 1,
        limit: 1,
      })
    ).toMatchObject({
      ok: true,
      data: {
        items: [{ date: '2026-11-01', calories: 100, waterMl: 200, fatG: 1 }],
        total: 3,
        nextOffset: 2,
      },
    });
    console.log(
      `Large synthetic hosted ledger: ${total} additional encrypted records / ${rawBytes} raw bytes, seed ${Math.round(readStart - start)}ms, daily ${Math.round(dailyMs)}ms, history ${Math.round(performance.now() - historyStart)}ms.`
    );
  }, 120_000);

  it('requires independent health consent and round trips confirmed results and training through the native feed', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|labs',
      appleOwnerFingerprint: await sha256('labs'),
    };
    const auth = await qualify(owner, await sha256('migration-labs'));
    const { epoch, consentRevision, nativeRevision } = auth;
    const authorization = await bearer('calorie.read calorie.write', owner.subject);
    const call = (tool: string, args: unknown, token = authorization) =>
      rpc.tool(owner, { authorization: token, epoch, consentRevision, tool, args });
    const request = () => ({ requestId: crypto.randomUUID(), confirm: true });
    const access = {
      recordType: 'healthAccess',
      id: '00000000-0000-4000-8000-000000000099',
      consentRevision,
      reports: true,
      workouts: true,
    };
    const grant = async (reports: boolean, expectedVersion: string | null, workouts = true) =>
      unwrap(
        await rpc.nativeCommit(owner, {
          epoch,
          nativeRevision,
          requestId: crypto.randomUUID(),
          mutations: [
            {
              kind: 'healthAccess',
              id: access.id,
              payload: JSON.stringify({ ...access, reports, workouts }),
              expectedVersion,
            },
          ],
        })
      );
    expect(await call('list_reports', {})).toMatchObject({
      ok: false,
      error: { code: 'consent_changed' },
    });
    const granted = await grant(true, null);
    const report = {
      recordType: 'labReport',
      id: crypto.randomUUID(),
      patient: 'Synthetic',
      lab: 'Test lab',
      collected: stamp,
      timed: true,
      zone: 'UTC',
      rows: [
        {
          id: crypto.randomUUID(),
          label: 'Serum ferritin',
          result: '<12',
          unit: 'ng/mL',
          verified: true,
          page: 2,
        },
      ],
    };
    const proposal = { report, expectedVersion: null };
    const preview = unwrap(await call('stage_report_import', proposal)) as { preview: string };
    expect(unwrap(await call('list_reports', {}))).toMatchObject({ items: [] });
    const confirmed = { ...request(), ...proposal, preview: preview.preview };
    expect(
      await call('confirm_report_import', confirmed, await bearer('calorie.read', owner.subject))
    ).toMatchObject({ ok: false });
    expect(
      await call('confirm_report_import', { ...confirmed, report: { ...report, lab: 'Altered' } })
    ).toMatchObject({ ok: false });
    expect(await call('confirm_report_import', { ...confirmed, confirm: false })).toMatchObject({
      ok: false,
    });
    const saved = await call('confirm_report_import', confirmed);
    const version = publicRecord(saved).version;
    expect(await call('confirm_report_import', confirmed)).toEqual(saved);
    expect(await call('get_report', { id: report.id }, writeAuthorization)).toMatchObject({
      ok: false,
    });
    expect(unwrap(await call('get_history', { marker: 'Ferritin' }))).toMatchObject({
      items: [{ row: { result: '<12', page: 2 } }],
    });
    const second = { ...report, id: crypto.randomUUID() };
    const copy = unwrap(
      await call('stage_report_import', { report: second, expectedVersion: null })
    ) as { preview: string };
    expect(copy).toMatchObject({ duplicates: [report.id] });
    const duplicate = { ...confirmed, ...request(), report: second, preview: copy.preview };
    expect(await call('confirm_report_import', duplicate)).toMatchObject({ ok: false });
    unwrap(await call('confirm_report_import', { ...duplicate, keepSeparate: true }));
    expect(
      unwrap(await call('compare_reports', { earlier: report.id, later: second.id }))
    ).toMatchObject({ items: [{ delta: null }] });
    const correction = {
      report: { ...report, rows: [{ ...report.rows[0], result: '18' }] },
      expectedVersion: version,
    };
    const staged = unwrap(await call('stage_report_import', correction)) as { preview: string };
    const updated = publicRecord(
      await call('confirm_report_import', {
        ...request(),
        ...correction,
        preview: staged.preview,
        keepSeparate: true,
      })
    );
    expect(
      await call('delete_report', { ...request(), id: report.id, expectedVersion: version })
    ).toMatchObject({ ok: false });
    unwrap(
      await call('delete_report', { ...request(), id: report.id, expectedVersion: updated.version })
    );
    expect(await call('get_report', { id: report.id })).toMatchObject({ ok: false });
    const workout = {
      id: crypto.randomUUID(),
      recordType: 'workout',
      name: 'Pull',
      template: false,
      started: stamp,
      ended: stamp,
      exercises: [
        {
          name: 'Row',
          demoID: 'Barbell_Deadlift',
          id: crypto.randomUUID(),
          paired: false,
          sets: [{ id: crypto.randomUUID(), kg: 20, reps: 10, warmup: false, completed: stamp }],
        },
      ],
    };
    const session = { ...request(), workout, expectedVersion: null };
    expect(
      await call('save_workout', {
        ...session,
        ...request(),
        workout: { ...workout, exercises: [{ ...workout.exercises[0], demoID: '../unsafe' }] },
      })
    ).toMatchObject({ ok: false });
    const logged = await call('save_workout', session);
    expect(await call('save_workout', session)).toEqual(logged);
    expect(unwrap(await call('list_workouts', { exercise: 'row' }))).toMatchObject({
      items: [{ name: 'Pull' }],
    });
    expect(unwrap(await call('get_workout', { id: workout.id }))).toMatchObject({ data: workout });
    expect(
      unwrap(await call('list_workouts', { catalogue: true, exercise: 'flat bench' }))
    ).toMatchObject({
      items: expect.arrayContaining([expect.objectContaining({ name: 'Bench press' })]),
    });
    expect(unwrap(await call('list_workouts', { catalogue: true, exercise: 'row' }))).toMatchObject(
      {
        items: expect.arrayContaining([
          expect.objectContaining({ name: 'Row', demoID: 'Barbell_Deadlift' }),
        ]),
      }
    );
    const changes = unwrap(
      await rpc.changes(owner, { epoch, nativeRevision, cursor: granted.sequence, limit: 20 })
    );
    expect(changes.changes.map((v) => v.record.id)).toEqual([
      report.id,
      second.id,
      report.id,
      report.id,
      workout.id,
    ]);
    expect(changes.changes[3].record.payload).toBeNull();
    const dates = { start: '2026-10-31', end: '2026-11-01', timezone: 'UTC' };
    expect(unwrap(await call('get_daily_metrics', dates))).toMatchObject({
      items: [
        { coverage: 'unknown', nutrition: null },
        { events: expect.arrayContaining([expect.objectContaining({ kind: 'workout', sets: 1 })]) },
      ],
    });
    expect(unwrap(await call('list_events', dates))).toMatchObject({
      items: expect.arrayContaining([expect.objectContaining({ name: 'Pull' })]),
    });
    unwrap(
      await call('create_journal_record', {
        kind: 'waterEntry',
        id: crypto.randomUUID(),
        data: { timestamp: '2026-10-31T05:30:00Z', millilitres: 150 },
        confirm: true,
      })
    );
    expect(unwrap(await call('get_daily_metrics', dates))).toMatchObject({
      items: [
        { nutrition: null, waterMl: 150 },
        { nutrition: { proteinG: 4 }, waterMl: 200 },
      ],
    });
    const labsOnly = await grant(true, granted.records[0].version, false);
    expect(unwrap(await call('list_reports', {}))).toHaveProperty('items');
    const plan = {
      ...request(),
      expectedVersion: null,
      workout: {
        ...workout,
        id: crypto.randomUUID(),
        template: true,
        ended: undefined,
        exercises: workout.exercises.map((e) => ({
          ...e,
          sets: e.sets.map((s) => ({ ...s, completed: undefined })),
        })),
      },
    };
    for (const denied of [
      await call('list_workouts', {}),
      await call('save_workout', plan),
      await call('save_workout', session),
    ]) {
      expect(denied).toMatchObject({ ok: false, error: { code: 'consent_changed' } });
    }
    const both = await grant(true, labsOnly.records[0].version);
    const savedPlan = await call('save_workout', plan);
    expect(unwrap(savedPlan)).toMatchObject({ id: plan.workout.id });
    expect(await call('save_workout', plan)).toEqual(savedPlan);
    const list = unwrap(await call('list_workouts', {}));
    expect(list).toMatchObject({
      items: expect.arrayContaining([
        expect.objectContaining({ id: plan.workout.id, template: true }),
      ]),
    });
    expect(list).toHaveProperty('items.length', 2);
    expect(unwrap(await call('list_reports', {}))).toHaveProperty('items');
    await grant(false, both.records[0].version);
    expect(await call('list_markers', {})).toMatchObject({ ok: false });
    expect(await call('confirm_report_import', confirmed)).toMatchObject({ ok: false });
    unwrap(
      await call('delete_workout', {
        ...request(),
        id: workout.id,
        expectedVersion: publicRecord(logged).version,
      })
    );
  });
  it('replays native workouts once and keeps them outside journal MCP grants', async () => {
    const id = crypto.randomUUID();
    const workout = {
      id,
      recordType: 'workout',
      started: stamp,
      name: 'Legs',
      template: false,
      exercises: [
        {
          id: crypto.randomUUID(),
          name: 'Squat',
          paired: false,
          sets: [{ id: crypto.randomUUID(), kg: 55, reps: 8, warmup: false, completed: stamp }],
        },
      ],
    };
    const commit = {
      epoch: active.epoch,
      nativeRevision: active.nativeRevision,
      requestId: crypto.randomUUID(),
      mutations: [
        { kind: 'workout' as const, id, payload: JSON.stringify(workout), expectedVersion: null },
      ],
    };
    const result = unwrap(await rpc.nativeCommit(principal, commit));
    expect(unwrap(await rpc.nativeCommit(principal, commit))).toEqual(result);
    expect(result.records[0].payload).toBe(commit.mutations[0].payload);
    expect(await tool('get_journal_record', { kind: 'workout', id })).toMatchObject({ ok: false });
    const invalid = { ...workout, exercises: [...workout.exercises, ...workout.exercises] };
    expect(
      await rpc.nativeCommit(principal, {
        ...commit,
        requestId: crypto.randomUUID(),
        mutations: [
          {
            ...commit.mutations[0],
            expectedVersion: result.records[0].version,
            payload: JSON.stringify(invalid),
          },
        ],
      })
    ).toMatchObject({ ok: false });
    expect(
      unwrap(
        await rpc.nativeCommit(principal, {
          ...commit,
          requestId: crypto.randomUUID(),
          mutations: [
            { ...commit.mutations[0], expectedVersion: result.records[0].version, payload: null },
          ],
        })
      ).records[0].payload
    ).toBeNull();
  });

  it('keeps native CAS batches atomic, preserves exact payload and handles concurrent writers', async () => {
    const current = publicRecord(await tool('get_journal_record', { kind: 'food', id: foodId }));
    const payload = JSON.stringify({
      ...current.data,
      id: foodId.toUpperCase(),
      recordType: 'food',
      futureNativeField: 'retain native extra',
      nutrients: { ...nutrition, futurePrivateValue: 'retain nested extra' },
    });
    const base = { epoch: active.epoch, nativeRevision: active.nativeRevision };
    const bad = {
      ...base,
      requestId: crypto.randomUUID(),
      mutations: [
        { kind: 'food' as const, id: foodId, payload, expectedVersion: current.version },
        {
          kind: 'foodEntry' as const,
          id: entryId,
          payload: null,
          expectedVersion: crypto.randomUUID(),
        },
      ],
    };
    expect(await rpc.nativeCommit(principal, bad)).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    expect(
      publicRecord(await tool('get_journal_record', { kind: 'food', id: foodId })).version
    ).toBe(current.version);
    const one = { ...base, requestId: crypto.randomUUID(), mutations: [bad.mutations[0]] };
    const two = { ...one, requestId: crypto.randomUUID() };
    const results = await Promise.all([
      rpc.nativeCommit(principal, one),
      rpc.nativeCommit(principal, two),
    ]);
    expect(results.filter((response) => response.ok)).toHaveLength(1);
    const successful = results[0].ok ? one : two;
    const receipt = unwrap(results.find((response) => response.ok)!);
    expect(receipt.records[0].payload).toBe(payload);
    expect(unwrap(await rpc.nativeCommit(principal, successful))).toEqual(receipt);
    expect(
      await rpc.nativeCommit(principal, {
        ...successful,
        mutations: [{ ...bad.mutations[0], payload: null }],
      })
    ).toMatchObject({ ok: false, error: { code: 'conflict' } });
    const edited = publicRecord(
      await tool('update_journal_record', {
        kind: 'food',
        id: foodId,
        expectedVersion: receipt.records[0].version,
        data: { name: 'Synthetic renamed' },
        confirm: true,
      })
    );
    expect(edited.data?.nutrients).toEqual(nutrition);
    expect(edited.data).not.toHaveProperty('futureNativeField');
    const feed = unwrap(
      await rpc.changes(principal, { ...base, cursor: receipt.sequence, limit: 20 })
    );
    expect(JSON.parse(feed.changes[0].record.payload!)).toMatchObject({
      futureNativeField: 'retain native extra',
      nutrients: { futurePrivateValue: 'retain nested extra' },
    });
  });

  it('recovers a lost native key during staging without altering the snapshot or granting MCP', async () => {
    const other = {
      ...principal,
      subject: 'google-oauth2|staged-recovery',
      appleOwnerFingerprint: 'c'.repeat(64),
    };
    const initial = unwrap(await rpc.prepare(other, { migrationId }));
    const request = {
      epoch: initial.epoch,
      nativeRevision: initial.nativeRevision,
      requestId: crypto.randomUUID(),
      records: snapshot(),
    };
    const staged = unwrap(await rpc.stage(other, request));
    const revision = unwrap(
      await rpc.reauthorizeNative(other, {
        epoch: initial.epoch,
        expectedNativeRevision: initial.nativeRevision,
        recoveryId: '5'.repeat(64),
      })
    );
    expect(revision).toMatchObject({
      epoch: initial.epoch,
      state: 'staging',
      nativeRevision: initial.nativeRevision + 1,
      mcpAllowed: false,
      sequence: staged.sequence,
    });
    expect(await rpc.stage(other, request)).toMatchObject({
      ok: false,
      error: { code: 'consent_changed' },
    });
    expect(
      unwrap(await rpc.stage(other, { ...request, nativeRevision: revision.nativeRevision }))
    ).toEqual(staged);
    expect(
      unwrap(
        await rpc.activate(other, {
          epoch: initial.epoch,
          nativeRevision: revision.nativeRevision,
          count: staged.records.length,
          digest: await snapshotDigest(staged.records),
        })
      ).state
    ).toBe('active');
  });

  it('keeps unrelated grants independent during concurrent commits and rejects stale revoke retries', async () => {
    const other = {
      ...principal,
      subject: 'google-oauth2|cross-grant',
      appleOwnerFingerprint: 'd'.repeat(64),
    };
    const current = await qualify(other);
    const authorization = await bearer('calorie.read calorie.write', other.subject);
    const newId = crypto.randomUUID();
    const revoke = { epoch: current.epoch, nativeRevision: current.nativeRevision };
    const write = {
      authorization,
      epoch: current.epoch,
      consentRevision: current.consentRevision,
      tool: 'create_journal_record',
      args: { kind: 'food', id: newId, data: food, confirm: true },
    };
    const [writeResult, revokeResult] = await Promise.all([
      rpc.tool(other, write),
      rpc.revokeNative(other, revoke),
    ]);
    expect(writeResult).toMatchObject({ ok: true, state: 'applied' });
    const revoked = revokeResult.ok
      ? revokeResult.data
      : unwrap(await rpc.revokeNative(other, revoke));
    expect(revoked.nativeAllowed).toBe(false);
    expect(
      await rpc.revokeNative(other, { ...revoke, nativeRevision: revoke.nativeRevision - 1 })
    ).toMatchObject({ ok: false });
    const recovered = unwrap(
      await rpc.reauthorizeNative(other, {
        epoch: current.epoch,
        expectedNativeRevision: revoked.nativeRevision,
        recoveryId: '6'.repeat(64),
      })
    );
    const commitId = crypto.randomUUID();
    const nativeCommit = {
      epoch: current.epoch,
      nativeRevision: recovered.nativeRevision,
      requestId: crypto.randomUUID(),
      mutations: [
        {
          kind: 'waterEntry' as const,
          id: commitId,
          expectedVersion: null,
          payload: JSON.stringify({
            id: commitId.toUpperCase(),
            recordType: 'waterEntry',
            timestamp: stamp,
            millilitres: 100,
          }),
        },
      ],
    };
    const mcpRevoke = {
      authorization,
      epoch: current.epoch,
      consentRevision: current.consentRevision,
    };
    const [commitResult, mcpResult] = await Promise.all([
      rpc.nativeCommit(other, nativeCommit),
      rpc.revokeMcp(other, mcpRevoke),
    ]);
    expect(commitResult).toMatchObject({ ok: true });
    const mcp = mcpResult.ok ? mcpResult.data : unwrap(await rpc.revokeMcp(other, mcpRevoke));
    expect(mcp.mcpAllowed).toBe(false);
    expect(
      await rpc.revokeMcp(other, { ...mcpRevoke, consentRevision: mcpRevoke.consentRevision - 1 })
    ).toMatchObject({ ok: false, error: { code: 'consent_changed' } });
  });

  it('fences aborted migrations and revocations while allowing explicit grant recovery', async () => {
    const other = {
      ...principal,
      subject: 'google-oauth2|second-synthetic-owner',
      appleOwnerFingerprint: 'b'.repeat(64),
    };
    const staging = unwrap(await rpc.prepare(other, { migrationId }));
    const cancelled = unwrap(
      await rpc.abort(other, { epoch: staging.epoch, nativeRevision: staging.nativeRevision })
    );
    expect(cancelled.state).toBe('cancelled');
    expect(unwrap(await rpc.prepare(other, { migrationId }))).toEqual(cancelled);
    const activated = await qualify(other, '3'.repeat(64));
    expect(activated.epoch).not.toBe(staging.epoch);
    expect(await rpc.prepare(other, { migrationId })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    const revoked = unwrap(
      await rpc.revokeNative(principal, {
        epoch: active.epoch,
        nativeRevision: active.nativeRevision,
      })
    );
    expect(revoked.nativeAllowed).toBe(false);
    expect(revoked.mcpAllowed).toBe(true);
    expect(
      await rpc.changes(principal, {
        epoch: active.epoch,
        nativeRevision: active.nativeRevision,
        cursor: 0,
        limit: 1,
      })
    ).toMatchObject({ ok: false, error: { code: 'consent_changed' } });
    expect(await tool('get_journal_record', { kind: 'food', id: foodId })).toMatchObject({
      ok: true,
    });
    const recovery = {
      epoch: active.epoch,
      expectedNativeRevision: revoked.nativeRevision,
      recoveryId: '4'.repeat(64),
    };
    const recovered = unwrap(await rpc.reauthorizeNative(principal, recovery));
    expect(recovered.nativeRevision).toBe(revoked.nativeRevision + 1);
    expect(unwrap(await rpc.reauthorizeNative(principal, recovery))).toEqual(recovered);
    const mcpRevoked = unwrap(
      await rpc.revokeMcp(principal, {
        authorization: writeAuthorization,
        epoch: active.epoch,
        consentRevision: active.consentRevision,
      })
    );
    expect(mcpRevoked.mcpAllowed).toBe(false);
    expect(mcpRevoked.nativeAllowed).toBe(true);
    expect(await tool('get_journal_record', { kind: 'food', id: foodId })).toMatchObject({
      ok: false,
      error: { code: 'consent_changed' },
    });
    expect(
      await rpc.changes(principal, {
        epoch: active.epoch,
        nativeRevision: recovered.nativeRevision,
        cursor: 0,
        limit: 1,
      })
    ).toMatchObject({ ok: true });
  });
  it('reauthorizes revoked MCP consent with the exact current native grant and revision', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|synthetic-reauthorization',
      appleOwnerFingerprint: '8'.repeat(64),
    };
    const activeOwner = await qualify(owner, '5'.repeat(64));
    const token = await bearer('calorie.read calorie.write', owner.subject);
    const revoked = unwrap(
      await rpc.revokeMcp(owner, {
        epoch: activeOwner.epoch,
        consentRevision: activeOwner.consentRevision,
        authorization: token,
      })
    );
    expect(revoked.mcpAllowed).toBe(false);
    const input = {
      epoch: revoked.epoch,
      nativeRevision: revoked.nativeRevision,
      consentRevision: revoked.consentRevision,
      confirm: true as const,
    };
    const granted = unwrap(await rpc.authorizeMcp(owner, input));
    expect(granted).toMatchObject({
      mcpAllowed: true,
      consentRevision: revoked.consentRevision + 1,
    });
    expect(unwrap(await rpc.authorizeMcp(owner, input))).toEqual(granted);
    expect(
      await rpc.authorizeMcp(owner, { ...input, consentRevision: input.consentRevision - 1 })
    ).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    expect(
      await rpc.tool(owner, {
        authorization: token,
        epoch: granted.epoch,
        consentRevision: revoked.consentRevision,
        tool: 'get_journal_record',
        args: { kind: 'food', id: foodId },
      })
    ).toMatchObject({ ok: false, error: { code: 'consent_changed' } });
    expect(
      await rpc.tool(owner, {
        authorization: token,
        epoch: granted.epoch,
        consentRevision: granted.consentRevision,
        tool: 'get_journal_record',
        args: { kind: 'food', id: foodId },
      })
    ).toMatchObject({ ok: true });
  });

  it('atomically erases an exact exported journal and keeps a terminal authority fence', async () => {
    const owner = {
      ...principal,
      subject: 'google-oauth2|synthetic-erasure',
      appleOwnerFingerprint: 'f'.repeat(64),
    };
    const activated = await qualify(owner, '9'.repeat(64));
    const input = {
      epoch: activated.epoch,
      nativeRevision: activated.nativeRevision,
      sequence: activated.sequence,
      count: activated.staged.records.length,
      digest: await snapshotDigest(activated.staged.records),
      confirm: true as const,
    };
    expect(await rpc.erase(owner, { ...input, sequence: input.sequence - 1 })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    const erased = unwrap(await rpc.erase(owner, input));
    expect(erased).toMatchObject({ state: 'frozen', nativeAllowed: false, mcpAllowed: false });
    expect(unwrap(await rpc.erase(owner, input))).toEqual(erased);
    expect(await rpc.erase(owner, { ...input, digest: '0'.repeat(64) })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
    for (const table of ['hosted_records', 'hosted_changes', 'hosted_receipts']) {
      expect(
        await db
          .prepare(`SELECT COUNT(*) AS count FROM ${table} WHERE owner_id=?`)
          .bind(await ownerKey('calorie', owner))
          .first<number>('count')
      ).toBe(0);
    }
    expect(await rpc.prepare(owner, { migrationId: '8'.repeat(64) })).toMatchObject({
      ok: false,
      error: { code: 'conflict' },
    });
  });

  it('gates the private runtime and atomically fences legacy sessions without cancelling an uncertain lease', async () => {
    const legacy = platform.env.LEGACY_TEST_DB;
    await legacy
      .prepare('CREATE TABLE account (accountId TEXT, providerId TEXT, userId TEXT)')
      .run();
    for (const name of [
      '0009_icloud_mcp_connections.sql',
      '0010_hosted_legacy_fences.sql',
      '0011_hosted_account_retirement.sql',
    ]) {
      const sql = await readFile(new URL(`../migrations/${name}`, import.meta.url), 'utf8');
      const statements = sql.match(
        /CREATE TABLE[\s\S]*?;|CREATE INDEX[\s\S]*?;|CREATE TRIGGER[\s\S]*?END;|ALTER TABLE[\s\S]*?;/gu
      );
      expect(statements?.length).toBeGreaterThan(0);
      await legacy.batch(statements!.map((statement) => legacy.prepare(statement)));
    }
    const rawSubject = 'synthetic-legacy-runtime';
    await legacy
      .prepare(
        "INSERT INTO account (accountId,providerId,userId) VALUES (?,'google','synthetic-user')"
      )
      .bind(rawSubject)
      .run();
    const owner = {
      ...principal,
      subject: `google-oauth2|${rawSubject}`,
      appleOwnerFingerprint: '7'.repeat(64),
    };
    await legacy
      .prepare(
        'INSERT INTO mcp_icloud_connections (subject, cloudkit_owner, encrypted_token, lease_id) VALUES (?, ?, ?, ?)'
      )
      .bind(rawSubject, 'synthetic-apple', 'synthetic-encrypted-token', 'uncertain-lease')
      .run();
    await legacy
      .prepare(
        'INSERT INTO mcp_icloud_pairings (ticket_hash, subject, expires_at) VALUES (?, ?, ?)'
      )
      .bind('synthetic-ticket', rawSubject, Date.now() + 60_000)
      .run();
    const runtimeEnv = {
      ...environment,
      DB: legacy,
      HOSTED_JOURNAL_DB: db,
      HOSTED_JOURNAL_KEYS: JSON.stringify({
        current: 'fixture-v1',
        keys: { 'fixture-v1': base64(new Uint8Array(32).buffer) },
      }),
      HOSTED_JOURNAL_MODE: 'qualification',
      HOSTED_JOURNAL_QUALIFICATION_SUBJECT: owner.subject,
    };
    const runtime = new HostedJournalRuntime(runtimeEnv);
    expect(await runtime.prepare(principal, { migrationId: '6'.repeat(64) })).toMatchObject({
      ok: false,
      error: { code: 'unavailable' },
    });
    expect(await runtime.prepare(owner, { migrationId: '6'.repeat(64) })).toMatchObject({
      ok: false,
      error: { code: 'busy' },
    });
    expect(
      await legacy
        .prepare('SELECT lease_id FROM mcp_icloud_connections WHERE subject=?')
        .bind(rawSubject)
        .first('lease_id')
    ).toBe('uncertain-lease');
    await legacy
      .prepare('UPDATE mcp_icloud_connections SET lease_id=NULL WHERE subject=?')
      .bind(rawSubject)
      .run();
    const prepared = unwrap(await runtime.prepare(owner, { migrationId: '6'.repeat(64) }));
    expect(prepared.state).toBe('staging');
    await expect(
      legacy.prepare('DELETE FROM account WHERE accountId=?').bind(rawSubject).run()
    ).rejects.toThrow();
    expect(
      await legacy
        .prepare('SELECT COUNT(*) AS count FROM mcp_icloud_connections WHERE subject=?')
        .bind(rawSubject)
        .first('count')
    ).toBe(0);
    expect(
      await legacy
        .prepare('SELECT COUNT(*) AS count FROM mcp_icloud_pairings WHERE subject=?')
        .bind(rawSubject)
        .first('count')
    ).toBe(0);
    await expect(
      legacy
        .prepare(
          'INSERT INTO mcp_icloud_connections (subject, cloudkit_owner, encrypted_token) VALUES (?,?,?)'
        )
        .bind(rawSubject, 'synthetic-apple', 'opaque')
        .run()
    ).rejects.toThrow();
    await expect(
      legacy
        .prepare(
          'INSERT INTO mcp_icloud_pairings (subject, ticket_hash, expires_at) VALUES (?,?,?)'
        )
        .bind(rawSubject, 'new-ticket', 100)
        .run()
    ).rejects.toThrow();
    const paused = new HostedJournalRuntime({ ...runtimeEnv, HOSTED_JOURNAL_MODE: 'paused' });
    expect(await paused.prepare(owner, { migrationId: '7'.repeat(64) })).toMatchObject({
      ok: false,
    });
    expect(unwrap(await paused.run(owner, true, (service) => service.authority(owner)))).toEqual(
      prepared
    );
    const aborted = unwrap(
      await paused.terminal(owner, (service) =>
        service.abort(owner, {
          epoch: prepared.epoch,
          nativeRevision: prepared.nativeRevision,
        })
      )
    );
    expect(aborted.state).toBe('cancelled');

    // A new explicit migration can reserve the retired fence only once.
    // Simulate loss of the cross-database epoch binding after product prepare.
    await legacy
      .prepare(`CREATE TRIGGER synthetic_fail_epoch
      BEFORE UPDATE OF authority_epoch ON mcp_icloud_hosted_fences
      WHEN NEW.authority_epoch IS NOT NULL
      BEGIN SELECT RAISE(ABORT, 'synthetic lost epoch binding'); END`)
      .run();
    const concurrent = await Promise.all([
      runtime.prepare(owner, { migrationId: '7'.repeat(64) }),
      runtime.prepare(owner, { migrationId: '8'.repeat(64) }),
    ]);
    expect(concurrent).toEqual(
      expect.arrayContaining([
        expect.objectContaining({ ok: false, error: expect.objectContaining({ code: 'busy' }) }),
        expect.objectContaining({
          ok: false,
          error: expect.objectContaining({ code: 'unavailable' }),
        }),
      ])
    );
    const pending = await legacy
      .prepare(
        'SELECT migration_id, authority_epoch, hosted_retired_at FROM mcp_icloud_hosted_fences WHERE subject=?'
      )
      .bind(rawSubject)
      .first<{
        migration_id: string;
        authority_epoch: string | null;
        hosted_retired_at: number | null;
      }>();
    expect(pending?.authority_epoch).toBeNull();
    expect(pending?.hosted_retired_at).toBeNull();
    const stagedWithoutAck = unwrap(
      await paused.run(owner, true, (service) => service.authority(owner))
    );
    expect(stagedWithoutAck.state).toBe('staging');
    await expect(
      legacy.prepare('DELETE FROM account WHERE accountId=?').bind(rawSubject).run()
    ).rejects.toThrow();
    await legacy.prepare('DROP TRIGGER synthetic_fail_epoch').run();
    const resumed = unwrap(await runtime.prepare(owner, { migrationId: pending!.migration_id }));
    expect(resumed).toEqual(stagedWithoutAck);
    expect(await runtime.prepare(owner, { migrationId: '6'.repeat(64) })).toMatchObject({
      ok: false,
      error: { code: 'busy' },
    });
    expect(
      unwrap(
        await paused.terminal(owner, (service) =>
          service.abort(owner, {
            epoch: resumed.epoch,
            nativeRevision: resumed.nativeRevision,
          })
        )
      ).state
    ).toBe('cancelled');

    expect(
      (await legacy.prepare('DELETE FROM account WHERE accountId=?').bind(rawSubject).run()).meta
        .changes
    ).toBe(1);
    expect(
      await legacy
        .prepare('SELECT COUNT(*) AS count FROM mcp_icloud_hosted_fences WHERE subject=?')
        .bind(rawSubject)
        .first('count')
    ).toBe(1);
  });
});
