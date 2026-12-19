import type { AuthBindings } from './auth';
import { appleLoginUrl, ICloudClient, ICloudError } from './icloud-client';

const PAIRING_LIFETIME = 10 * 60 * 1000;
const LEASE_LIFETIME = 60 * 1000;
const PAIRING_TOKEN = /^[a-f0-9]{64}$/u;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

type ICloudBindings = Pick<AuthBindings, 'DB' | 'CLOUDKIT_API_TOKEN' | 'BETTER_AUTH_SECRET'>;

function cloudKitConfig(env: ICloudBindings) {
  if (!env.CLOUDKIT_API_TOKEN || !env.BETTER_AUTH_SECRET) {
    throw new ICloudError('unavailable', 'The iCloud connection has not been configured.');
  }
  return { db: env.DB, apiToken: env.CLOUDKIT_API_TOKEN, secret: env.BETTER_AUTH_SECRET };
}

function randomTicket() {
  return Array.from(crypto.getRandomValues(new Uint8Array(32)), (byte) =>
    byte.toString(16).padStart(2, '0')
  ).join('');
}

async function digest(value: string) {
  return Array.from(
    new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(value))),
    (byte) => byte.toString(16).padStart(2, '0')
  ).join('');
}

async function encryptionKey(secret: string) {
  const source = await crypto.subtle.importKey('raw', encoder.encode(secret), 'HKDF', false, [
    'deriveKey',
  ]);
  return crypto.subtle.deriveKey(
    {
      name: 'HKDF',
      hash: 'SHA-256',
      salt: encoder.encode('calorie-icloud-v1'),
      info: encoder.encode('web-auth-token'),
    },
    source,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt']
  );
}

async function encrypt(secret: string, subject: string, token: string) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv, additionalData: encoder.encode(subject) },
    await encryptionKey(secret),
    encoder.encode(token)
  );
  return JSON.stringify([Array.from(iv), Array.from(new Uint8Array(ciphertext))]);
}

async function decrypt(secret: string, subject: string, stored: string) {
  const [iv, ciphertext] = JSON.parse(stored) as [number[], number[]];
  return decoder.decode(
    await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: new Uint8Array(iv), additionalData: encoder.encode(subject) },
      await encryptionKey(secret),
      new Uint8Array(ciphertext)
    )
  );
}

export async function beginICloudPairing(env: ICloudBindings, subject: string) {
  const { db } = cloudKitConfig(env);
  const ticket = randomTicket();
  const expiresAt = Date.now() + PAIRING_LIFETIME;
  await db.prepare('DELETE FROM mcp_icloud_pairings WHERE expires_at <= ?').bind(Date.now()).run();
  await db
    .prepare(
      `INSERT INTO mcp_icloud_pairings (ticket_hash, subject, expires_at)
     VALUES (?, ?, ?) ON CONFLICT(subject) DO UPDATE SET
     ticket_hash = excluded.ticket_hash, expires_at = excluded.expires_at, browser_hash = NULL,
     google_verified = 0, pending_apple_owner = NULL, pending_apple_token = NULL, confirmation_hash = NULL`
    )
    .bind(await digest(ticket), subject, expiresAt)
    .run();
  return {
    url: `https://calorie.significanthobbies.com/api/icloud/connect?ticket=${ticket}`,
    expiresAt: new Date(expiresAt).toISOString(),
  };
}

export async function openICloudPairing(env: ICloudBindings, ticket: string) {
  const { db } = cloudKitConfig(env);
  if (!PAIRING_TOKEN.test(ticket)) throw invalidPairing();
  const browser = randomTicket();
  const result = await db
    .prepare(
      `UPDATE mcp_icloud_pairings SET browser_hash = ?
     WHERE ticket_hash = ? AND expires_at > ? AND browser_hash IS NULL`
    )
    .bind(await digest(browser), await digest(ticket), Date.now())
    .run();
  if (result.meta.changes !== 1) throw invalidPairing();
  return browser;
}

export async function authorizeICloudPairing(
  env: ICloudBindings,
  browser: string,
  browserUserId: string
) {
  const { db, apiToken } = cloudKitConfig(env);
  if (!PAIRING_TOKEN.test(browser)) throw invalidPairing();
  const verified = await db
    .prepare(
      `UPDATE mcp_icloud_pairings SET google_verified = 1
     WHERE browser_hash = ? AND expires_at > ? AND EXISTS (
       SELECT 1 FROM account WHERE account.userId = ? AND account.providerId = 'google'
       AND account.accountId = mcp_icloud_pairings.subject
     )`
    )
    .bind(await digest(browser), Date.now(), browserUserId)
    .run();
  if (verified.meta.changes !== 1) throw invalidPairing();
  return appleLoginUrl(apiToken);
}

function invalidPairing() {
  return new ICloudError(
    'invalid_pairing',
    'This connection link expired. Start a new connection from MCP.'
  );
}

// Only the authenticated browser can stage an Apple credential. Its identity
// must still be confirmed in a separate same-origin POST before it becomes usable.
export async function stageICloudPairing(
  env: ICloudBindings,
  browser: string,
  token: string,
  browserUserId: string
) {
  const { db, apiToken, secret } = cloudKitConfig(env);
  if (!PAIRING_TOKEN.test(browser) || !token || token.length > 8192) throw invalidPairing();
  const hash = await digest(browser);
  const pairing = await db
    .prepare(
      `SELECT subject FROM mcp_icloud_pairings WHERE browser_hash = ? AND expires_at > ? AND google_verified = 1
       AND pending_apple_owner IS NULL AND EXISTS (
         SELECT 1 FROM account WHERE userId = ? AND providerId = 'google' AND accountId = subject
       )`
    )
    .bind(hash, Date.now(), browserUserId)
    .first<{ subject: string }>();
  if (!pairing) throw invalidPairing();
  // Apple, rather than request data or the Google login, establishes the CloudKit owner.
  const session = { token: '' };
  const client = new ICloudClient(apiToken, token, async (next) => {
    session.token = next ?? '';
  });
  const account = await client.currentAccount();
  const encrypted = await encrypt(secret, pairing.subject, session.token);
  const confirmation = randomTicket();
  const staged = await db
    .prepare(
      `UPDATE mcp_icloud_pairings SET pending_apple_owner = ?, pending_apple_token = ?, confirmation_hash = ?
     WHERE browser_hash = ? AND expires_at > ? AND subject = ? AND google_verified = 1
     AND pending_apple_owner IS NULL AND EXISTS (
        SELECT 1 FROM account WHERE userId = ? AND providerId = 'google' AND accountId = subject
     )`
    )
    .bind(
      account.owner,
      encrypted,
      await digest(confirmation),
      hash,
      Date.now(),
      pairing.subject,
      browserUserId
    )
    .run();
  if (staged.meta.changes !== 1) throw invalidPairing();
  return { confirmation, displayName: account.name, ownerHint: account.owner.slice(-8) };
}

export async function finishICloudPairing(
  env: ICloudBindings,
  browser: string,
  confirmation: string,
  browserUserId: string
) {
  const { db } = cloudKitConfig(env);
  if (!PAIRING_TOKEN.test(browser) || !PAIRING_TOKEN.test(confirmation)) throw invalidPairing();
  const hash = await digest(browser);
  const confirmationHash = await digest(confirmation);
  const now = Date.now();
  const [saved] = await db.batch([
    db
      .prepare(
        `INSERT INTO mcp_icloud_connections (subject, cloudkit_owner, encrypted_token)
       SELECT subject, pending_apple_owner, pending_apple_token FROM mcp_icloud_pairings
       WHERE browser_hash = ? AND confirmation_hash = ? AND expires_at > ? AND google_verified = 1
       AND pending_apple_owner IS NOT NULL AND pending_apple_token IS NOT NULL AND EXISTS (
         SELECT 1 FROM account WHERE userId = ? AND providerId = 'google' AND accountId = subject
       )
       ON CONFLICT DO UPDATE SET encrypted_token = excluded.encrypted_token,
       lease_id = NULL, lease_until = 0
       WHERE mcp_icloud_connections.subject = excluded.subject
       AND mcp_icloud_connections.cloudkit_owner = excluded.cloudkit_owner
       AND (lease_id IS NULL OR lease_until <= ?)`
      )
      .bind(hash, confirmationHash, now, browserUserId, now),
    db
      .prepare(
        "DELETE FROM mcp_icloud_pairings WHERE browser_hash = ? AND confirmation_hash = ? AND EXISTS (SELECT 1 FROM account WHERE userId = ? AND providerId = 'google' AND accountId = subject)"
      )
      .bind(hash, confirmationHash, browserUserId),
  ]);
  if (saved.meta.changes !== 1) {
    throw new ICloudError(
      'account_mismatch',
      'Use the Apple Account previously paired with this MCP account, or wait for the current operation to finish.'
    );
  }
}

export async function iCloudConnectionStatus(env: ICloudBindings, subject: string) {
  const { db } = cloudKitConfig(env);
  const row = await db
    .prepare(
      'SELECT encrypted_token, lease_id, lease_until FROM mcp_icloud_connections WHERE subject = ?'
    )
    .bind(subject)
    .first<{ encrypted_token: string | null; lease_id: string | null; lease_until: number }>();
  if (!row?.encrypted_token || (row.lease_id && row.lease_until <= Date.now())) {
    return { connected: false };
  }
  return { connected: true, busy: Boolean(row.lease_id) };
}

export async function disconnectICloud(env: ICloudBindings, subject: string) {
  const { db } = cloudKitConfig(env);
  // Invalidate pending browser callbacks as well as the stored credential.
  const [cleared] = await db.batch([
    db
      .prepare(
        `DELETE FROM mcp_icloud_connections
       WHERE subject = ? AND (lease_id IS NULL OR lease_until <= ?)`
      )
      .bind(subject, Date.now()),
    db.prepare('DELETE FROM mcp_icloud_pairings WHERE subject = ?').bind(subject),
  ]);
  if (cleared.meta.changes === 0 && (await iCloudConnectionStatus(env, subject)).connected) {
    throw new ICloudError('busy', 'Wait for the current iCloud operation to finish and retry.');
  }
  return { connected: false };
}

export async function browserICloudConnections(env: ICloudBindings, browserUserId: string) {
  const { db } = cloudKitConfig(env);
  const result = await db
    .prepare(
      `SELECT accountId AS subject FROM account WHERE userId = ? AND providerId = 'google'
     AND (EXISTS (SELECT 1 FROM mcp_icloud_connections WHERE subject = accountId)
       OR EXISTS (SELECT 1 FROM mcp_icloud_pairings WHERE subject = accountId))`
    )
    .bind(browserUserId)
    .all<{ subject: string }>();
  return result.results.map(({ subject }) => subject);
}

export async function disconnectBrowserICloud(
  env: ICloudBindings,
  browserUserId: string,
  subject: string
) {
  if (!(await browserICloudConnections(env, browserUserId)).includes(subject))
    throw invalidPairing();
  return disconnectICloud(env, subject);
}

export async function withICloudSession<T>(
  env: ICloudBindings,
  subject: string,
  operation: (client: ICloudClient, owner: string) => Promise<T>
): Promise<T> {
  const { db, apiToken, secret } = cloudKitConfig(env);
  const lease = crypto.randomUUID();
  // If a previous worker died while rotating a token, its old token cannot be
  // trusted. Re-pair instead of retrying a possibly consumed credential.
  const row = await db
    .prepare(
      `UPDATE mcp_icloud_connections SET lease_id = ?, lease_until = ?
     WHERE subject = ? AND encrypted_token IS NOT NULL AND lease_id IS NULL
     RETURNING encrypted_token, cloudkit_owner`
    )
    .bind(lease, Date.now() + LEASE_LIFETIME, subject)
    .first<{ encrypted_token: string; cloudkit_owner: string }>();
  if (!row) {
    const status = await iCloudConnectionStatus(env, subject);
    throw new ICloudError(
      status.connected ? 'busy' : 'reconnect_required',
      status.connected
        ? 'Another iCloud operation is running. Retry shortly.'
        : 'Connect your Apple Account from the MCP first.'
    );
  }
  let credentialPersisted = true;
  const saveToken = async (token: string | null) => {
    credentialPersisted = false;
    const result = await db
      .prepare(
        `UPDATE mcp_icloud_connections SET encrypted_token = ?, lease_until = ?
       WHERE subject = ? AND lease_id = ?`
      )
      .bind(
        token ? await encrypt(secret, subject, token) : null,
        Date.now() + LEASE_LIFETIME,
        subject,
        lease
      )
      .run();
    if (result.meta.changes !== 1) {
      throw new ICloudError('reconnect_required', 'The iCloud session changed. Connect again.');
    }
    credentialPersisted = true;
  };
  try {
    let token: string;
    try {
      token = await decrypt(secret, subject, row.encrypted_token);
    } catch {
      await saveToken(null);
      throw new ICloudError(
        'reconnect_required',
        'The stored iCloud session expired. Connect again.'
      );
    }
    return await operation(new ICloudClient(apiToken, token, saveToken), row.cloudkit_owner);
  } finally {
    if (credentialPersisted)
      await db
        .prepare(
          'UPDATE mcp_icloud_connections SET lease_id = NULL, lease_until = 0 WHERE subject = ? AND lease_id = ?'
        )
        .bind(subject, lease)
        .run();
  }
}
