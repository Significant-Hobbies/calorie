import { HostedJournalError, type HostedPrincipal, type HostedRecord } from './contract';

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: false });

export async function sha256(value: string) {
  const digest = await crypto.subtle.digest('SHA-256', encoder.encode(value));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export function canonicalJson(value: unknown): string {
  return JSON.stringify(value, (_key, item: unknown) => {
    if (!item || typeof item !== 'object' || Array.isArray(item)) return item;
    return Object.fromEntries(
      Object.entries(item).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    );
  });
}

export function ownerKey(principal: HostedPrincipal) {
  if (
    !/^google-oauth2\|[A-Za-z0-9._-]{3,256}$/u.test(principal.subject) ||
    !/^[0-9a-f]{64}$/u.test(principal.appleOwnerFingerprint) ||
    !/^https:\/\/[A-Za-z0-9.-]+\.auth0\.com\/$/u.test(principal.issuer)
  ) {
    throw new HostedJournalError('account_mismatch', 'Verify the linked Calorie account.');
  }
  return sha256(
    canonicalJson(['calorie', principal.issuer, principal.subject, principal.appleOwnerFingerprint])
  );
}

function encode(bytes: Uint8Array) {
  return btoa(Array.from(bytes, (byte) => String.fromCharCode(byte)).join(''));
}

function decode(value: string) {
  return Uint8Array.from(atob(value), (character) => character.charCodeAt(0));
}

export class JournalCipher {
  constructor(
    private readonly current: string,
    private readonly keys: ReadonlyMap<string, CryptoKey>
  ) {
    if (!keys.has(current) || !/^[A-Za-z0-9_-]{1,50}$/u.test(current))
      throw new Error('Hosted journal encryption is unavailable.');
  }

  async seal(value: unknown, context: unknown[]) {
    const nonce = crypto.getRandomValues(new Uint8Array(12));
    const ciphertext = await crypto.subtle.encrypt(
      {
        name: 'AES-GCM',
        iv: nonce,
        additionalData: encoder.encode(canonicalJson([this.current, ...context])),
      },
      this.keys.get(this.current)!,
      encoder.encode(JSON.stringify(value))
    );
    return `${this.current}.${encode(nonce)}.${encode(new Uint8Array(ciphertext))}`;
  }

  async open<T>(sealed: string, context: unknown[]): Promise<T> {
    try {
      const [keyId, nonce, ciphertext, extra] = sealed.split('.');
      const key = this.keys.get(keyId);
      if (!key || extra !== undefined || decode(nonce).length !== 12)
        throw new Error('Invalid encrypted row.');
      const bytes = await crypto.subtle.decrypt(
        {
          name: 'AES-GCM',
          iv: decode(nonce),
          additionalData: encoder.encode(canonicalJson([keyId, ...context])),
        },
        key,
        decode(ciphertext)
      );
      return JSON.parse(decoder.decode(bytes)) as T;
    } catch {
      throw new HostedJournalError('unavailable', 'The encrypted journal could not be read.');
    }
  }
}

export async function snapshotDigest(records: readonly HostedRecord[]) {
  const sorted = [...records].sort((a, b) => {
    const left = `${a.kind}\t${a.id}`;
    const right = `${b.kind}\t${b.id}`;
    return left < right ? -1 : left > right ? 1 : 0;
  });
  const lines: string[] = [];
  for (const record of sorted) {
    const payloadHash = record.payload === null ? '-' : await sha256(record.payload);
    lines.push(`${record.kind}\t${record.id}\t${record.modifiedAt}\t${payloadHash}\n`);
  }
  return sha256(lines.join(''));
}
