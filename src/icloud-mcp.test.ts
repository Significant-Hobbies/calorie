import { readFileSync } from 'node:fs';
import { DatabaseSync, type SQLInputValue } from 'node:sqlite';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { appleLoginUrl, type ICloudClient } from './server/icloud-client';
import {
  authorizeICloudPairing,
  beginICloudPairing,
  browserICloudConnections,
  disconnectBrowserICloud,
  disconnectICloud,
  finishICloudPairing,
  iCloudConnectionStatus,
  openICloudPairing,
  stageICloudPairing,
  withICloudSession,
} from './server/icloud-session';
import {
  createJournalRecord,
  deleteJournalRecord,
  getJournalRecord,
  journalZoneExists,
  journalPage,
  logSavedFood,
  updateJournalRecord,
  recordKind,
  describeJournalSchema,
} from './worker/icloud-records';
import app from './worker';

const id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const entryId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const origin = 'https://calorie.significanthobbies.com';
const issuer = 'https://test-fleet.us.auth0.com/';
const audience = 'https://mcp.significanthobbies.com/calorie/mcp';
const timestamp = '2026-12-19T10:00:00Z';

it('uses Worker-compatible manual redirects and rejects HTTP redirect responses', async () => {
  const request = vi.fn(async (_url: URL, init?: RequestInit) => {
    expect(init?.redirect).toBe('manual');
    return Response.redirect('https://untrusted.example/', 302);
  });
  vi.stubGlobal('fetch', request);
  await expect(appleLoginUrl('test-api-identifier')).rejects.toMatchObject({
    code: 'apple_sign_in_unavailable',
  });
  expect(request).toHaveBeenCalledTimes(1);
});

function database() {
  const sql = new DatabaseSync(':memory:');
  sql.exec(
    "CREATE TABLE account (userId TEXT, providerId TEXT, accountId TEXT); INSERT INTO account VALUES ('web-a', 'google', 'google-a'), ('web-b', 'google', 'google-b')"
  );
  for (const migration of [
    '0009_icloud_mcp_connections.sql',
    '0010_hosted_legacy_fences.sql',
    '0011_hosted_account_retirement.sql',
  ]) {
    sql.exec(readFileSync(new URL(`../migrations/${migration}`, import.meta.url), 'utf8'));
  }
  function prepare(query: string) {
    const statement = sql.prepare(query);
    return {
      bind(...args: SQLInputValue[]) {
        return {
          async first() {
            return statement.get(...args) ?? null;
          },
          async all() {
            return { results: statement.all(...args) };
          },
          async run() {
            return { meta: { changes: Number(statement.run(...args).changes) } };
          },
        };
      },
    };
  }
  const db = {
    prepare,
    async batch(statements: Array<ReturnType<ReturnType<typeof prepare>['bind']>>) {
      sql.exec('BEGIN');
      try {
        const result = await Promise.all(statements.map((statement) => statement.run()));
        sql.exec('COMMIT');
        return result;
      } catch (error) {
        sql.exec('ROLLBACK');
        throw error;
      }
    },
  } as unknown as D1Database;
  return { sql, db };
}

type CloudRecord = {
  recordName: string;
  recordType: string;
  recordChangeTag: string;
  fields: Record<string, { value: unknown }>;
};
function cloudFixture() {
  const records = new Map<string, Map<string, CloudRecord>>([
    ['apple-a', new Map()],
    ['apple-b', new Map()],
  ]);
  const tokens = new Map([
    ['token-a-0', 'apple-a'],
    ['token-b-0', 'apple-b'],
    ['token-a-new', 'apple-a'],
  ]);
  const zoneOwners = new Set(['apple-a', 'apple-b']);
  const concurrentZoneCreate = new Map<string, boolean>();
  const failedChanges = new Set<string>();
  const failedZoneLists = new Set<string>();
  const requests: Array<{ path: string; owner: string }> = [];
  let counter = 0;
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: URL | Request | string, init?: RequestInit) => {
      const url = new URL(input instanceof Request ? input.url : input);
      if (
        url.hostname !== 'api.apple-cloudkit.com' ||
        !url.pathname.includes('/iCloud.com.significanthobbies.calorie/production/private/')
      )
        throw new Error('Unexpected CloudKit endpoint.');
      const path = url.pathname.split('/private/')[1];
      const token = url.searchParams.get('ckWebAuthToken') ?? '';
      if (!token)
        return Response.json(
          {
            serverErrorCode: 'AUTHENTICATION_REQUIRED',
            redirectURL: 'https://idmsa.apple.com/IDMSWebAuth/auth?example=true',
          },
          { status: 421 }
        );
      const owner = tokens.get(token);
      if (!owner)
        return Response.json({ serverErrorCode: 'AUTHENTICATION_REQUIRED' }, { status: 421 });
      tokens.delete(token);
      const next = `rotated-${counter++}`;
      tokens.set(next, owner);
      requests.push({ path, owner });
      const reply = (body: object) =>
        Response.json(body, { headers: { 'X-Apple-CloudKit-Web-Auth-Token': next } });
      if (path === 'users/current') return reply({ userRecordName: owner });
      const zoneID = { zoneName: 'Sync', ownerRecordName: owner };
      if (path === 'zones/list') {
        if (failedZoneLists.has(owner)) return reply({ serverErrorCode: 'SERVICE_UNAVAILABLE' });
        return reply({
          zones: [
            {
              zoneID: { zoneName: '_defaultZone', ownerRecordName: owner },
              serverErrorCode: 'ACCESS_DENIED',
            },
            ...(zoneOwners.has(owner) ? [{ zoneID }] : []),
          ],
        });
      }
      const body = JSON.parse(String(init?.body));
      if (path === 'zones/modify') {
        const expected = {
          operations: [{ operationType: 'create', zone: { zoneID: { zoneName: 'Sync' } } }],
        };
        if (JSON.stringify(body) !== JSON.stringify(expected))
          throw new Error('Unexpected zone creation.');
        if (concurrentZoneCreate.has(owner)) {
          if (concurrentZoneCreate.get(owner)) zoneOwners.add(owner);
          return reply({ zones: [{ zoneID, serverErrorCode: 'EXISTS' }] });
        }
        if (zoneOwners.has(owner)) return reply({ zones: [{ zoneID, serverErrorCode: 'EXISTS' }] });
        zoneOwners.add(owner);
        return reply({ zones: [{ zoneID }] });
      }
      if (path === 'changes/zone') {
        if (
          body.zones[0]?.zoneID?.ownerRecordName !== undefined ||
          body.zones[0]?.zoneID?.zoneName !== 'Sync'
        ) {
          throw new Error('Unexpected zone owner.');
        }
        if (!zoneOwners.has(owner) || failedChanges.has(owner))
          return reply({ zones: [{ zoneID, serverErrorCode: 'ZONE_NOT_FOUND' }] });
        return reply({
          zones: [
            {
              zoneID,
              records: [...records.get(owner)!.values()],
              moreComing: false,
            },
          ],
        });
      }
      if (body.zoneID?.zoneName !== 'Sync' || body.zoneID?.ownerRecordName !== undefined)
        throw new Error('Unexpected zone owner.');
      if (!zoneOwners.has(owner)) return reply({ serverErrorCode: 'ZONE_NOT_FOUND' });
      const zone = records.get(owner)!;
      if (path === 'records/lookup')
        return reply({
          records: body.records.map(
            ({ recordName }: { recordName: string }) =>
              zone.get(recordName) ?? { recordName, serverErrorCode: 'NOT_FOUND' }
          ),
        });
      if (path === 'records/modify') {
        if (body.atomic !== true) throw new Error('Expected atomic write.');
        for (const operation of body.operations) {
          const current = zone.get(operation.record.recordName);
          if (
            operation.operationType === 'create'
              ? current
              : current?.recordChangeTag !== operation.record.recordChangeTag
          ) {
            return reply({
              records: [{ recordName: operation.record.recordName, serverErrorCode: 'CONFLICT' }],
            });
          }
        }
        return reply({
          records: body.operations.map(({ record }: { record: CloudRecord }) => {
            const saved = { ...record, recordChangeTag: String(counter++) };
            zone.set(record.recordName, saved);
            return saved;
          }),
        });
      }
      throw new Error('Unrecognized CloudKit request.');
    })
  );
  return { records, requests, zoneOwners, concurrentZoneCreate, failedChanges, failedZoneLists };
}

function setup() {
  const { sql, db } = database();
  const cloud = cloudFixture();
  const env = {
    DB: db,
    CLOUDKIT_API_TOKEN: 'synthetic-api-token',
    BETTER_AUTH_SECRET: 'synthetic-test-key-for-icloud-bridge',
  };
  async function open(subject: string) {
    const pairing = await beginICloudPairing(env, subject);
    return openICloudPairing(env, new URL(pairing.url).searchParams.get('ticket')!);
  }
  async function pair(subject: string, user: string, token: string) {
    const browser = await open(subject);
    await authorizeICloudPairing(env, browser, user);
    const staged = await stageICloudPairing(env, browser, token, user);
    await finishICloudPairing(env, browser, staged.confirmation, user);
    return browser;
  }
  return { sql, db, env, cloud, open, pair };
}

afterEach(() => vi.unstubAllGlobals());

describe('private iCloud MCP connection', () => {
  it('requires matching Google browser identity, binds one Apple account, and consumes the pairing once', async () => {
    const { sql, env, open, pair } = setup();
    const browser = await open('google-a');
    await expect(stageICloudPairing(env, browser, 'token-a-0', 'web-a')).rejects.toMatchObject({
      code: 'invalid_pairing',
    });
    await expect(authorizeICloudPairing(env, browser, 'web-b')).rejects.toMatchObject({
      code: 'invalid_pairing',
    });
    await authorizeICloudPairing(env, browser, 'web-a');
    await expect(stageICloudPairing(env, browser, 'token-a-0', 'web-b')).rejects.toMatchObject({
      code: 'invalid_pairing',
    });
    const staged = await stageICloudPairing(env, browser, 'token-a-0', 'web-a');
    expect(await iCloudConnectionStatus(env, 'google-a')).toEqual({ connected: false });
    await expect(
      finishICloudPairing(env, browser, staged.confirmation, 'web-b')
    ).rejects.toMatchObject({ code: 'account_mismatch' });
    await finishICloudPairing(env, browser, staged.confirmation, 'web-a');
    await expect(stageICloudPairing(env, browser, 'token-a-new', 'web-a')).rejects.toMatchObject({
      code: 'invalid_pairing',
    });
    await expect(pair('google-b', 'web-b', 'token-a-new')).rejects.toMatchObject({
      code: 'account_mismatch',
    });
    expect(await iCloudConnectionStatus(env, 'google-a')).toMatchObject({ connected: true });
    expect(await iCloudConnectionStatus(env, 'google-b')).toEqual({ connected: false });
    const row = sql.prepare('SELECT * FROM mcp_icloud_connections').get();
    expect(row?.cloudkit_owner).toBe('apple-a');
    expect(JSON.stringify(row)).not.toMatch(/token-a|rotated-/u);
  });

  it('does not attach a credential from an Apple callback GET or cross-origin POST', async () => {
    const { env, cloud, open } = setup();
    const browser = await open('google-a');
    await authorizeICloudPairing(env, browser, 'web-a');
    const cookie = `__Host-calorie-icloud-pairing=${browser}`;
    const response = await app.fetch(
      new Request(`${origin}/api/icloud/connect/callback?ckWebAuthToken=token-a-0`, {
        headers: { Cookie: cookie },
      }),
      env as never
    );
    expect(response.status).toBe(200);
    expect(response.headers.get('Referrer-Policy')).toBe('strict-origin');
    expect(response.headers.get('Content-Security-Policy')).toContain("form-action 'self';");
    expect(await response.text()).toContain('Review Apple Account');
    expect(cloud.requests).toHaveLength(0);
    const forged = await app.fetch(
      new Request(`${origin}/api/icloud/connect/apple`, {
        method: 'POST',
        headers: {
          Cookie: cookie,
          Origin: 'https://untrusted.example',
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: 'token=token-a-0',
      }),
      env as never
    );
    expect(forged.status).toBe(403);
    expect(await iCloudConnectionStatus(env, 'google-a')).toEqual({ connected: false });
  });

  it('permits Google verification only on pages with Google sign-in forms', async () => {
    const { env } = setup();
    for (const path of [
      `/api/icloud/connect?ticket=${'a'.repeat(64)}`,
      '/api/icloud/connect/disconnect',
    ]) {
      const response = await app.fetch(new Request(`${origin}${path}`), env as never);
      expect(response.status).toBe(200);
      expect(response.headers.get('Content-Security-Policy')).toContain(
        "form-action 'self' https://accounts.google.com;"
      );
      expect(await response.text()).toContain('Verify Google account');
    }
    const response = await app.fetch(
      new Request(`${origin}/api/icloud/connect/disconnect`, {
        method: 'POST',
        headers: {
          Origin: 'https://untrusted.example',
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: 'subject=google-a',
      }),
      env as never
    );
    expect(response.status).toBe(403);
  });

  it('allows a verified Google browser to revoke its own Apple connection without an MCP write grant', async () => {
    const { env, pair } = setup();
    await pair('google-a', 'web-a', 'token-a-0');
    expect(await browserICloudConnections(env, 'web-b')).toEqual([]);
    await expect(disconnectBrowserICloud(env, 'web-b', 'google-a')).rejects.toMatchObject({
      code: 'invalid_pairing',
    });
    expect(await browserICloudConnections(env, 'web-a')).toEqual(['google-a']);
    expect(await disconnectBrowserICloud(env, 'web-a', 'google-a')).toEqual({ connected: false });
    expect(await browserICloudConnections(env, 'web-a')).toEqual([]);
  });

  it('creates, retries, edits and tombstones actual native payloads while rotating tokens across calls', async () => {
    const { env, pair, cloud } = setup();
    await pair('google-a', 'web-a', 'token-a-0');
    await pair('google-b', 'web-b', 'token-b-0');
    const create = {
      kind: 'waterEntry' as const,
      id,
      data: { timestamp, millilitres: 250 },
      confirm: true as const,
    };
    const asA = <T>(run: (client: ICloudClient, owner: string) => Promise<T>) =>
      withICloudSession(env, 'google-a', run);
    const saved = await asA((client, owner) => createJournalRecord(client, owner, create));
    expect(saved.data).toEqual(create.data);
    expect(await asA((client, owner) => createJournalRecord(client, owner, create))).toEqual(saved);
    const edited = await asA((client, owner) =>
      updateJournalRecord(client, owner, {
        ...create,
        expectedVersion: saved.version,
        data: { millilitres: 400 },
      })
    );
    expect(edited.data).toEqual({ timestamp, millilitres: 400 });
    await expect(
      asA((client, owner) =>
        deleteJournalRecord(client, owner, {
          kind: 'waterEntry',
          id,
          expectedVersion: saved.version,
          confirm: true,
        })
      )
    ).rejects.toMatchObject({ code: 'conflict' });
    await expect(
      withICloudSession(env, 'google-b', (client, owner) =>
        getJournalRecord(client, owner, { kind: 'waterEntry', id })
      )
    ).rejects.toMatchObject({ code: 'not_found' });
    const deleted = await asA((client, owner) =>
      deleteJournalRecord(client, owner, {
        kind: 'waterEntry',
        id,
        expectedVersion: edited.version,
        confirm: true,
      })
    );
    expect(deleted.data).toBeNull();
    const stored = cloud.records.get('apple-a')?.get(`water-${id}`);
    expect(stored?.fields.payload).toBeUndefined();
    expect(stored?.fields.appendOnly.value).toBe(0);
    expect(cloud.records.get('apple-b')?.size).toBe(0);
    await disconnectICloud(env, 'google-a');
    await expect(
      asA((client, owner) => getJournalRecord(client, owner, { kind: 'waterEntry', id }))
    ).rejects.toMatchObject({ code: 'reconnect_required' });
  });

  it('checks a missing journal without mutation and bootstraps only the paired private zone on confirmed creation', async () => {
    const { env, pair, cloud } = setup();
    cloud.zoneOwners.delete('apple-a');
    cloud.zoneOwners.delete('apple-b');
    await pair('google-a', 'web-a', 'token-a-0');
    const asA = <T>(run: (client: ICloudClient, owner: string) => Promise<T>) =>
      withICloudSession(env, 'google-a', run);
    expect(await asA(journalZoneExists)).toBe(false);
    await expect(asA(journalPage)).rejects.toMatchObject({
      code: 'zone_not_found',
      message: expect.stringContaining('No Calorie Sync zone exists'),
    });
    expect(cloud.requests.some(({ path }) => path === 'zones/modify')).toBe(false);
    const input = {
      kind: 'waterEntry' as const,
      id,
      data: { timestamp, millilitres: 250 },
      confirm: true as const,
    };
    const saved = await asA((client, owner) => createJournalRecord(client, owner, input));
    expect(saved.data).toEqual(input.data);
    expect(await asA(journalZoneExists)).toBe(true);
    expect(await asA((client, owner) => createJournalRecord(client, owner, input))).toEqual(saved);
    expect(cloud.requests.filter(({ path }) => path === 'zones/modify')).toEqual([
      { path: 'zones/modify', owner: 'apple-a' },
    ]);
    expect(cloud.zoneOwners.has('apple-b')).toBe(false);
    expect(await asA(journalPage)).toMatchObject({ records: [saved] });
  });

  it('handles simultaneous native zone creation and rejects unverified conflicts', async () => {
    const { env, pair, cloud } = setup();
    cloud.zoneOwners.delete('apple-a');
    cloud.zoneOwners.delete('apple-b');
    cloud.concurrentZoneCreate.set('apple-a', true);
    cloud.concurrentZoneCreate.set('apple-b', false);
    await pair('google-a', 'web-a', 'token-a-0');
    await pair('google-b', 'web-b', 'token-b-0');
    const input = {
      kind: 'waterEntry' as const,
      id,
      data: { timestamp, millilitres: 250 },
      confirm: true as const,
    };
    const create = (client: ICloudClient, owner: string) =>
      createJournalRecord(client, owner, input);
    expect(await withICloudSession(env, 'google-a', create)).toMatchObject({ data: input.data });
    await expect(withICloudSession(env, 'google-b', create)).rejects.toMatchObject({
      code: 'conflict',
    });
    expect(cloud.records.get('apple-b')?.size).toBe(0);
    cloud.failedChanges.add('apple-a');
    await expect(withICloudSession(env, 'google-a', journalPage)).rejects.toMatchObject({
      code: 'upstream_error',
    });
  });

  it('serializes a user’s single-use session and logs saved food with scaled nutrition and atomic last-used update', async () => {
    const { env, pair, cloud } = setup();
    await pair('google-a', 'web-a', 'token-a-0');
    const food = {
      name: 'Dal',
      servingName: 'bowl',
      nutrients: { calories: 120, protein: 8, carbohydrates: 20, fat: 2, fibre: 4 },
      isFavorite: false,
      isArchived: false,
      isCustom: true,
    };
    await withICloudSession(env, 'google-a', (client, owner) =>
      createJournalRecord(client, owner, {
        kind: 'food',
        id,
        data: food,
        confirm: true,
      })
    );
    let resume!: () => void;
    const wait = new Promise<void>((resolve) => {
      resume = resolve;
    });
    let started!: () => void;
    const ready = new Promise<void>((resolve) => {
      started = resolve;
    });
    const logging = withICloudSession(env, 'google-a', async (client, owner) => {
      started();
      await wait;
      return logSavedFood(client, owner, {
        id: entryId,
        foodId: id,
        servings: 2,
        meal: 'Lunch',
        timestamp,
        confirm: true,
      });
    });
    await ready;
    await expect(
      withICloudSession(env, 'google-a', (client, owner) =>
        getJournalRecord(client, owner, { kind: 'food', id })
      )
    ).rejects.toMatchObject({ code: 'busy' });
    resume();
    const entry = await logging;
    expect(entry.data).toMatchObject({
      nutrients: { calories: 240, protein: 16, carbohydrates: 40, fat: 4, fibre: 8 },
      servings: 2,
    });
    const saved = await withICloudSession(env, 'google-a', (client, owner) =>
      getJournalRecord(client, owner, { kind: 'food', id })
    );
    expect(saved.data?.lastUsedAt).toBe(timestamp);
    const replay = await withICloudSession(env, 'google-a', (client, owner) =>
      logSavedFood(client, owner, {
        id: entryId,
        foodId: id,
        servings: 2,
        meal: 'Lunch',
        timestamp,
        confirm: true,
      })
    );
    expect(replay).toEqual(entry);
    const edited = await withICloudSession(env, 'google-a', (client, owner) =>
      updateJournalRecord(client, owner, {
        kind: 'foodEntry',
        id: entryId,
        expectedVersion: entry.version,
        data: { servings: 1.5 },
        confirm: true,
      })
    );
    expect(edited.data).toMatchObject({
      servings: 1.5,
      nutrients: { calories: 180, protein: 12, carbohydrates: 30, fat: 3, fibre: 6 },
    });
    expect(cloud.records.get('apple-a')?.size).toBe(2);
  });

  it('writes remaining iOS journal kinds, preserves Unicode notes and erases connections when Google identity is deleted', async () => {
    const { sql, env, pair } = setup();
    await pair('google-a', 'web-a', 'token-a-0');
    await expect(
      withICloudSession(env, 'google-a', (client, owner) =>
        createJournalRecord(client, owner, {
          kind: 'profile',
          data: {
            name: 'Test',
            goal: 'Maintain',
            activity: 'Moderate',
            waterTargetMillilitres: 2500,
            fastingThresholdHours: 13.5,
          },
          confirm: true,
        })
      )
    ).rejects.toThrow();
    const cases = [
      { kind: 'weightEntry', id, data: { date: timestamp, kilograms: 73.5 } },
      {
        kind: 'routine',
        id,
        data: { name: 'Morning reminder', period: 'Morning', isArchived: false },
      },
      { kind: 'checkIn', id, data: { routineID: id.toUpperCase(), date: timestamp } },
      {
        kind: 'goalCycle',
        id,
        data: {
          kind: 'cut',
          goal: 'Gradual loss',
          startOn: '2026-12-19',
          createdAt: timestamp,
          updatedAt: timestamp,
        },
      },
      {
        kind: 'profile',
        data: {
          name: 'Test',
          goal: 'Maintain',
          activity: 'Moderate',
          waterTargetMillilitres: 2500,
        },
      },
      { kind: 'cycleContext', data: { enabled: false } },
      { kind: 'theme', data: { theme: 'System' } },
      { kind: 'dailyNote', id: '2026-12-19', data: { text: 'दाल 🍋' } },
    ] as const;
    for (const item of cases) {
      const saved = await withICloudSession(env, 'google-a', (client, owner) =>
        createJournalRecord(client, owner, { ...item, confirm: true })
      );
      expect(saved.data).toEqual(item.data);
    }
    sql.prepare('DELETE FROM account WHERE userId = ?').run('web-a');
    expect(await iCloudConnectionStatus(env, 'google-a')).toEqual({ connected: false });
  });

  it('rejects missing auth and legacy read tokens on the direct MCP endpoint', async () => {
    const { env } = setup();
    for (const headers of [{}, { Authorization: 'Bearer calorie_read_legacy' }]) {
      const response = await app.fetch(
        new Request(`${origin}/api/icloud/mcp`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', ...headers },
          body: JSON.stringify({
            jsonrpc: '2.0',
            id: 1,
            method: 'tools/call',
            params: { name: 'create_journal_record' },
          }),
        }),
        env as never
      );
      expect(response.status).toBe(401);
    }
  });

  it('describes all eleven native journal record kinds and never exposes arbitrary types', () => {
    expect(recordKind.options).toHaveLength(11);
    for (const kind of recordKind.options)
      expect(describeJournalSchema(kind)).toMatchObject({
        kind,
        create: { type: 'object' },
        update: { type: 'object' },
      });
    expect(describeJournalSchema('profile').deletable).toBe(false);
  });
});

async function oauthFixture() {
  const pair = (await crypto.subtle.generateKey(
    {
      name: 'RSASSA-PKCS1-v1_5',
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: 'SHA-256',
    },
    true,
    ['sign', 'verify']
  )) as CryptoKeyPair;
  const key = {
    ...(await crypto.subtle.exportKey('jwk', pair.publicKey)),
    kid: 'icloud-mcp-test-key',
    alg: 'RS256',
  };
  const cloudFetch = globalThis.fetch;
  vi.stubGlobal('fetch', async (input: URL | Request | string, init?: RequestInit) => {
    const url = new URL(input instanceof Request ? input.url : input);
    if (url.href === `${issuer}.well-known/jwks.json`) return Response.json({ keys: [key] });
    return cloudFetch(input, init);
  });
  const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString('base64url');
  return async (scope: string) => {
    const now = Math.floor(Date.now() / 1000);
    const payload = `${encode({ alg: 'RS256', kid: key.kid, typ: 'JWT' })}.${encode({
      iss: issuer,
      aud: audience,
      sub: 'google-oauth2|google-a',
      iat: now,
      exp: now + 300,
      scope,
      permissions: ['calorie.read', 'calorie.write'],
    })}`;
    const signature = await crypto.subtle.sign(
      'RSASSA-PKCS1-v1_5',
      pair.privateKey,
      new TextEncoder().encode(payload)
    );
    return `${payload}.${Buffer.from(signature).toString('base64url')}`;
  };
}

it('enforces delegated write at the actual MCP endpoint, validates confirmation, and reports live iCloud totals', async () => {
  const { env, pair, cloud, sql } = setup();
  const token = await oauthFixture();
  await pair('google-a', 'web-a', 'token-a-0');
  const read = await token('calorie.read');
  const write = await token('calorie.read calorie.write');
  async function call(name: string, args: object, bearer: string) {
    const response = await app.fetch(
      new Request(`${origin}/api/icloud/mcp`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${bearer}` },
        body: JSON.stringify({
          jsonrpc: '2.0',
          id: 1,
          method: 'tools/call',
          params: { name, arguments: args },
        }),
      }),
      { ...env, AUTH0_ISSUER: issuer, AUTH0_MCP_AUDIENCE: audience } as never
    );
    expect(response.status).toBe(200);
    return (
      await response.json<{
        result: { isError: boolean; structuredContent: Record<string, unknown> };
      }>()
    ).result;
  }
  const input = { kind: 'waterEntry', id, data: { timestamp, millilitres: 350 }, confirm: true };
  cloud.zoneOwners.delete('apple-a');
  const initialRequests = cloud.requests.length;
  expect(await call('get_icloud_connection', {}, read)).toMatchObject({
    isError: false,
    structuredContent: { item: { connected: true } },
  });
  expect(cloud.requests).toHaveLength(initialRequests);
  expect(await call('get_icloud_connection', { checkJournal: true }, read)).toMatchObject({
    isError: false,
    structuredContent: { item: { connected: true, journalReady: false } },
  });
  cloud.failedZoneLists.add('apple-a');
  expect(await call('get_icloud_connection', { checkJournal: true }, read)).toMatchObject({
    isError: false,
    structuredContent: {
      item: { connected: true, journalReady: null, journalError: { code: 'upstream_error' } },
    },
  });
  cloud.failedZoneLists.delete('apple-a');
  sql
    .prepare('UPDATE mcp_icloud_connections SET lease_id = ?, lease_until = ? WHERE subject = ?')
    .run('test-busy', Date.now() + 60_000, 'google-a');
  const busyRequests = cloud.requests.length;
  expect(await call('get_icloud_connection', { checkJournal: true }, read)).toMatchObject({
    isError: false,
    structuredContent: { item: { connected: true, busy: true } },
  });
  expect(cloud.requests).toHaveLength(busyRequests);
  sql
    .prepare('UPDATE mcp_icloud_connections SET lease_id = NULL, lease_until = 0 WHERE subject = ?')
    .run('google-a');
  expect(await call('create_journal_record', input, read)).toMatchObject({
    isError: true,
    structuredContent: { error: { code: 'insufficient_scope' } },
  });
  expect(await call('disconnect_icloud', { confirm: true }, read)).toMatchObject({
    isError: true,
    structuredContent: { error: { code: 'insufficient_scope' } },
  });
  expect(await iCloudConnectionStatus(env, 'google-a')).toMatchObject({ connected: true });
  expect(await call('create_journal_record', { ...input, confirm: false }, write)).toMatchObject({
    isError: true,
    structuredContent: { error: { code: 'invalid_input' } },
  });
  expect(cloud.records.get('apple-a')?.size).toBe(0);
  expect(cloud.zoneOwners.has('apple-a')).toBe(false);
  expect(await call('create_journal_record', input, write)).toMatchObject({
    isError: false,
    structuredContent: { item: { data: input.data } },
  });
  expect(
    await call('get_daily_nutrition', { date: '2026-12-19', timezone: 'Asia/Kolkata' }, read)
  ).toMatchObject({ isError: false, structuredContent: { item: { totals: { waterMl: 350 } } } });
});
