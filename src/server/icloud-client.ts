const CLOUDKIT_BASE =
  'https://api.apple-cloudkit.com/database/1/iCloud.com.significanthobbies.calorie/production/private/';

export class ICloudError extends Error {
  constructor(
    readonly code: string,
    message: string
  ) {
    super(message);
  }
}

export type CloudObject = Record<string, unknown>;

export function cloudObject(value: unknown): CloudObject {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new ICloudError('invalid_response', 'iCloud returned an invalid response.');
  }
  return value as CloudObject;
}

export function cloudArray(value: unknown): CloudObject[] {
  if (!Array.isArray(value)) {
    throw new ICloudError('invalid_response', 'iCloud returned an invalid record list.');
  }
  return value.map(cloudObject);
}

export function checkCloudError(value: CloudObject) {
  if (!value.serverErrorCode) return;
  switch (value.serverErrorCode) {
    case 'AUTHENTICATION_REQUIRED':
      throw new ICloudError('reconnect_required', 'Connect your Apple Account again.');
    case 'CONFLICT':
    case 'SERVER_RECORD_CHANGED':
    case 'ALREADY_EXISTS':
    case 'EXISTS':
      throw new ICloudError('conflict', 'The record changed. Read it again before retrying.');
    case 'NOT_FOUND':
    case 'UNKNOWN_ITEM':
      throw new ICloudError('not_found', 'The iCloud record was not found.');
    case 'ZONE_NOT_FOUND':
      throw new ICloudError('zone_not_found', 'Enable iCloud sync in Calorie first.');
    default:
      throw new ICloudError('upstream_error', 'iCloud could not complete the operation.');
  }
}

function cloudUrl(path: string, apiToken: string, webToken?: string) {
  const url = new URL(path, CLOUDKIT_BASE);
  url.searchParams.set('ckAPIToken', apiToken);
  if (webToken) url.searchParams.set('ckWebAuthToken', webToken);
  return url;
}

async function fetchCloud(
  url: URL,
  body?: CloudObject
): Promise<{ response: Response; data: CloudObject }> {
  try {
    const response = await fetch(url, {
      method: body ? 'POST' : 'GET',
      headers: {
        Accept: 'application/json',
        'Content-Type': 'application/json',
        Origin: 'https://calorie.significanthobbies.com',
      },
      body: body ? JSON.stringify(body) : undefined,
      redirect: 'manual',
      signal: AbortSignal.timeout(8000),
    });
    // Never send the single-use web authentication token to a redirect target.
    if (response.status >= 300 && response.status < 400) {
      throw new ICloudError('upstream_error', 'iCloud returned an unexpected redirect.');
    }
    return { response, data: cloudObject(await response.json()) };
  } catch {
    throw new ICloudError('upstream_error', 'iCloud did not return a usable response.');
  }
}

/** Apple's redirect is the only place where the browser enters credentials. */
export async function appleLoginUrl(apiToken: string): Promise<string> {
  let data: CloudObject;
  try {
    ({ data } = await fetchCloud(cloudUrl('users/current', apiToken)));
  } catch {
    throw new ICloudError('apple_sign_in_unavailable', 'Apple sign-in could not be reached.');
  }
  if (data.serverErrorCode !== 'AUTHENTICATION_REQUIRED' || typeof data.redirectURL !== 'string') {
    throw new ICloudError('apple_sign_in_unavailable', 'Apple sign-in is unavailable.');
  }
  const url = new URL(data.redirectURL);
  if (
    url.protocol !== 'https:' ||
    url.hostname !== 'idmsa.apple.com' ||
    url.username ||
    url.password ||
    url.port
  ) {
    throw new ICloudError(
      'apple_sign_in_unavailable',
      'Apple returned an invalid sign-in redirect.'
    );
  }
  return url.href;
}

export class ICloudClient {
  constructor(
    private readonly apiToken: string,
    private token: string,
    private readonly saveToken: (token: string | null) => Promise<void>
  ) {}

  async request(path: string, body?: CloudObject): Promise<CloudObject> {
    let result: Awaited<ReturnType<typeof fetchCloud>>;
    try {
      result = await fetchCloud(cloudUrl(path, this.apiToken, this.token), body);
    } catch (error) {
      // A network failure may have consumed the single-use Apple token.
      await this.saveToken(null);
      throw error;
    }
    const { response, data } = result;
    if (data.serverErrorCode === 'AUTHENTICATION_REQUIRED') {
      await this.saveToken(null);
      checkCloudError(data);
    }
    const next = response.headers.get('X-Apple-CloudKit-Web-Auth-Token') ?? data.ckWebAuthToken;
    if (typeof next !== 'string' || !next || next.length > 8192) {
      await this.saveToken(null);
      throw new ICloudError('reconnect_required', 'The iCloud session expired. Connect again.');
    }
    await this.saveToken(next);
    this.token = next;
    checkCloudError(data);
    if (!response.ok) {
      throw new ICloudError('upstream_error', 'iCloud could not complete the operation.');
    }
    return data;
  }

  async currentAccount() {
    const data = await this.request('users/current');
    if (typeof data.userRecordName !== 'string' || !data.userRecordName) {
      throw new ICloudError('invalid_response', 'Apple did not identify the iCloud account.');
    }
    const name = [data.firstName, data.lastName]
      .filter((part): part is string => typeof part === 'string')
      .join(' ')
      .trim()
      .slice(0, 200);
    return { owner: data.userRecordName, name };
  }
}
