import { z } from 'zod';
import {
  checkCloudError,
  cloudArray,
  cloudObject,
  type CloudObject,
  type ICloudClient,
  ICloudError,
} from '../server/icloud-client';

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu);
const date = z.iso.date();
const timestamp = z.iso.datetime({ offset: true });
const text = z.string().trim().min(1).max(200);
const nonnegative = z.number().min(0);
const positive = z.number().positive();
const nutrients = z.strictObject({
  calories: nonnegative,
  protein: nonnegative,
  carbohydrates: nonnegative,
  fat: nonnegative,
  fibre: nonnegative,
});
const labels = z.array(text).max(30).nullish();
const range = z.tuple([nonnegative, nonnegative]).refine(([min, max]) => min <= max);
const meal = z.enum(['Breakfast', 'Lunch', 'Dinner', 'Snack']);
const schemas = {
  food: z.strictObject({
    name: text,
    servingName: text,
    servingGrams: positive.nullish(),
    nutrients,
    isFavorite: z.boolean(),
    isArchived: z.boolean(),
    isCustom: z.boolean(),
    isPackaged: z.boolean().nullish(),
    labels,
    defaultAmount: positive.nullish(),
    lastUsedAt: timestamp.nullish(),
  }),
  foodEntry: z.strictObject({
    foodID: uuid,
    foodName: text,
    meal,
    timestamp,
    servings: positive,
    nutrients,
    isPackaged: z.boolean().nullish(),
    labels,
  }),
  waterEntry: z.strictObject({ timestamp, millilitres: z.number().int().nonnegative() }),
  weightEntry: z.strictObject({ date: timestamp, kilograms: positive }),
  routine: z.strictObject({
    name: text,
    period: z.enum(['Morning', 'Evening', 'Either']),
    isArchived: z.boolean(),
  }),
  checkIn: z.strictObject({ routineID: uuid, date: timestamp }),
  goalCycle: z.strictObject({
    kind: z.enum(['cut', 'gain', 'recomposition']),
    goal: text,
    startOn: date,
    endOn: date.nullish(),
    calorieRange: range.nullish(),
    proteinRange: range.nullish(),
    createdAt: timestamp,
    updatedAt: timestamp,
  }),
  profile: z.strictObject({
    name: z.string().max(200),
    units: text.nullish(),
    genderIdentity: text.nullish(),
    age: z.number().int().positive().nullish(),
    heightCentimetres: positive.nullish(),
    weightKilograms: positive.nullish(),
    goal: z.enum(['Maintain', 'Gradual loss', 'Gradual gain']),
    activity: z.enum(['Light', 'Moderate', 'High']),
    equationProfile: z
      .enum(['Mifflin–St Jeor (−161 constant)', 'Mifflin–St Jeor (+5 constant)'])
      .nullish(),
    manualCalorieTarget: positive.nullish(),
    manualCalorieRange: range.nullish(),
    manualMacroTargets: nutrients.nullish(),
    targetWeightKilograms: positive.nullish(),
    wakeTime: z
      .string()
      .regex(/^([01]\d|2[0-3]):[0-5]\d$/u)
      .nullish(),
    sleepHours: positive.max(24).nullish(),
    fastingThresholdHours: z.number().int().positive().nullish(),
    dailyActionOrder: z.array(text).max(30).nullish(),
    dailyActionHidden: z.array(text).max(30).nullish(),
    onboardingComplete: z.boolean().nullish(),
    waterTargetMillilitres: z.number().int().nonnegative(),
  }),
  cycleContext: z.strictObject({
    enabled: z.boolean(),
    latestPeriodStart: timestamp.nullish(),
    typicalCycleDays: z.number().int().positive().nullish(),
  }),
  theme: z.strictObject({ theme: z.enum(['System', 'Light', 'Dark']) }),
  dailyNote: z.strictObject({ text: z.string().trim().min(1).max(20000) }),
};

export const recordKind = z.enum(
  Object.keys(schemas) as [keyof typeof schemas, ...Array<keyof typeof schemas>]
);
export type RecordKind = z.infer<typeof recordKind>;
const prefix: Record<RecordKind, string> = {
  food: 'food',
  foodEntry: 'entry',
  waterEntry: 'water',
  weightEntry: 'weight',
  routine: 'routine',
  checkIn: 'checkin',
  goalCycle: 'goalcycle',
  profile: 'profile',
  cycleContext: 'cyclecontext',
  theme: 'theme',
  dailyNote: 'note',
};
const singleton: Partial<Record<RecordKind, string>> = {
  profile: '00000000-0000-0000-0000-0000000000a1',
  cycleContext: '00000000-0000-0000-0000-0000000000a2',
  theme: '00000000-0000-0000-0000-0000000000a3',
};
const version = z.string().min(1).max(256);
const id = z.string().min(1).max(50);

export const recordKey = z.strictObject({ kind: recordKind, id: id.optional() });
export const recordList = z.strictObject({
  kind: recordKind,
  cursor: z.string().min(1).max(8192).optional(),
  limit: z.number().int().min(1).max(100).default(50),
});
export const recordCreate = z.strictObject({
  kind: recordKind,
  id: id.optional(),
  data: z.record(z.string(), z.unknown()),
  confirm: z.literal(true),
});
export const recordUpdate = recordCreate.extend({ expectedVersion: version });
export const recordDelete = recordKey.extend({
  expectedVersion: version,
  confirm: z.literal(true),
});
export const savedFoodLog = z.strictObject({
  id: uuid,
  foodId: uuid,
  servings: positive,
  meal,
  timestamp,
  confirm: z.literal(true),
});
export const schemaRequest = z.strictObject({ kind: recordKind });

export function describeJournalSchema(kind: RecordKind) {
  return {
    kind,
    id: singleton[kind] ?? (kind === 'dailyNote' ? 'YYYY-MM-DD' : 'Client-generated UUID'),
    create: z.toJSONSchema(schemas[kind]),
    update: z.toJSONSchema(schemas[kind].partial()),
    deletable: !singleton[kind],
  };
}

export function journalName(kind: RecordKind, supplied?: string) {
  const fixed = singleton[kind];
  if (fixed && supplied && supplied.toLowerCase() !== fixed) throw invalidRecord();
  const resolved =
    fixed ?? (kind === 'dailyNote' ? date.parse(supplied) : uuid.parse(supplied).toLowerCase());
  return { id: resolved, name: `${prefix[kind]}-${resolved}` };
}

function invalidRecord() {
  return new ICloudError(
    'invalid_record',
    'The journal record does not match Calorie’s native format.'
  );
}

function normalizeDate(value: unknown) {
  if (typeof value === 'string' && timestamp.safeParse(value).success) {
    return new Date(value).toISOString().replace(/\.\d{3}Z$/u, 'Z');
  }
  return value;
}

export function validateRecord(kind: RecordKind, recordId: string, input: CloudObject) {
  const data = schemas[kind].parse(input) as CloudObject;
  const normalized = Object.fromEntries(
    Object.entries(data)
      .filter(([, value]) => value !== undefined)
      .map(([key, value]) => {
        if (['foodID', 'routineID'].includes(key)) return [key, String(value).toUpperCase()];
        if (
          [
            'timestamp',
            'date',
            'lastUsedAt',
            'createdAt',
            'updatedAt',
            'latestPeriodStart',
          ].includes(key)
        ) {
          return [key, normalizeDate(value)];
        }
        return [key, value];
      })
  );
  if (kind === 'goalCycle' && typeof data.endOn === 'string' && String(data.startOn) > data.endOn) {
    throw invalidRecord();
  }
  return {
    ...normalized,
    ...(kind === 'dailyNote'
      ? { date: recordId }
      : singleton[kind]
        ? {}
        : { id: recordId.toUpperCase() }),
    recordType: kind,
  };
}

function nutrientFields(value: unknown) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return value;
  return Object.fromEntries(
    Object.entries(value).filter(([key]) => Object.hasOwn(nutrients.shape, key))
  );
}

export function fieldsOnly(kind: RecordKind, raw: CloudObject) {
  return Object.fromEntries(
    Object.keys(schemas[kind].shape)
      .filter((key) => Object.hasOwn(raw, key))
      .map((key) => [
        key,
        key === 'nutrients' || key === 'manualMacroTargets' ? nutrientFields(raw[key]) : raw[key],
      ])
  );
}

export function preserveNativeFields(current: CloudObject | null, validated: CloudObject) {
  const data = { ...current, ...validated };
  for (const key of ['nutrients', 'manualMacroTargets']) {
    const prior = current?.[key];
    const next = validated[key];
    if (
      prior &&
      next &&
      typeof prior === 'object' &&
      typeof next === 'object' &&
      !Array.isArray(prior) &&
      !Array.isArray(next)
    ) {
      data[key] = { ...prior, ...next };
    }
  }
  return data;
}

function encodePayload(record: CloudObject) {
  const bytes = new TextEncoder().encode(
    JSON.stringify(record, (_key, value: unknown) => {
      if (!value || typeof value !== 'object' || Array.isArray(value)) return value;
      return Object.fromEntries(
        Object.entries(value).sort(([left], [right]) => (left < right ? -1 : left > right ? 1 : 0))
      );
    })
  );
  return btoa(Array.from(bytes, (byte) => String.fromCharCode(byte)).join(''));
}

function decodePayload(value: string): CloudObject {
  try {
    const bytes = Uint8Array.from(atob(value), (character) => character.charCodeAt(0));
    return cloudObject(
      JSON.parse(new TextDecoder('utf-8', { fatal: true, ignoreBOM: false }).decode(bytes))
    );
  } catch {
    throw invalidRecord();
  }
}

export type JournalRecord = {
  kind: RecordKind;
  id: string;
  version: string;
  modifiedAt: number;
  data: CloudObject | null;
};

function matchesPayload(kind: RecordKind, recordId: string, data: CloudObject) {
  if (data.recordType !== kind) return false;
  if (kind === 'dailyNote') return data.date === recordId;
  return Boolean(singleton[kind]) || String(data.id).toLowerCase() === recordId;
}

function decodeRecord(kind: RecordKind, recordId: string, row: CloudObject): JournalRecord {
  const name = journalName(kind, recordId).name;
  checkCloudError(row);
  if (
    row.recordName !== name ||
    row.recordType !== 'MirrorRecord' ||
    typeof row.recordChangeTag !== 'string'
  ) {
    throw invalidRecord();
  }
  const fields = cloudObject(row.fields);
  const modifiedAt = cloudObject(fields.modifiedAt).value;
  if (typeof modifiedAt !== 'number' || !Number.isFinite(modifiedAt)) throw invalidRecord();
  const payload = fields.payload == null ? null : cloudObject(fields.payload).value;
  const data =
    payload == null ? null : typeof payload === 'string' ? decodePayload(payload) : undefined;
  if (data === undefined || (data && !matchesPayload(kind, recordId, data))) throw invalidRecord();
  return { kind, id: recordId, version: row.recordChangeTag, modifiedAt, data };
}

export function publicRecord(record: JournalRecord) {
  return { ...record, data: record.data ? fieldsOnly(record.kind, record.data) : null };
}

// The endpoint is the signed-in user's private database. Omitting the optional
// owner uses CloudKit's current-user zone identifier, just like the native app.
const zone = { zoneName: 'Sync' };

function validateJournalZone(value: unknown, owner: string) {
  const actualZone = cloudObject(value);
  if (
    actualZone.zoneName !== zone.zoneName ||
    (actualZone.ownerRecordName && actualZone.ownerRecordName !== owner)
  )
    throw invalidRecord();
}

export async function journalZoneExists(client: ICloudClient, owner: string) {
  const response = await client.request('zones/list');
  let found = false;
  for (const item of cloudArray(response.zones)) {
    const zoneID = cloudObject(item.zoneID);
    if (zoneID.zoneName === zone.zoneName) {
      checkCloudError(item);
      validateJournalZone(item.zoneID, owner);
      found = true;
    }
  }
  return found;
}

async function ensureJournalZone(client: ICloudClient, owner: string) {
  if (await journalZoneExists(client, owner)) return;
  try {
    const response = await client.request('zones/modify', {
      operations: [{ operationType: 'create', zone: { zoneID: zone } }],
    });
    const [created] = cloudArray(response.zones);
    if (!created) throw invalidRecord();
    checkCloudError(created);
    validateJournalZone(created.zoneID, owner);
  } catch (error) {
    // The iPhone can initialize the same zone concurrently. Accept the race
    // only after reading the expected zone from the paired private database.
    if (!(error instanceof ICloudError && error.code === 'conflict')) throw error;
    if (!(await journalZoneExists(client, owner))) throw error;
  }
}

async function lookup(client: ICloudClient, owner: string, kind: RecordKind, recordId: string) {
  const { name } = journalName(kind, recordId);
  const response = await client.request('records/lookup', {
    zoneID: zone,
    records: [{ recordName: name }],
  });
  const [row] = cloudArray(response.records);
  if (!row) throw invalidRecord();
  if (row.serverErrorCode === 'ZONE_NOT_FOUND') checkCloudError(row);
  if (row.recordName !== name) throw invalidRecord();
  if (row.zoneID) validateJournalZone(row.zoneID, owner);
  if (row.serverErrorCode === 'NOT_FOUND' || row.serverErrorCode === 'UNKNOWN_ITEM') return null;
  return decodeRecord(kind, recordId, row);
}

export async function getJournalRecord(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof recordKey>
) {
  const key = journalName(input.kind, input.id);
  const record = await lookup(client, owner, input.kind, key.id);
  if (!record) throw new ICloudError('not_found', 'The journal record was not found.');
  return publicRecord(record);
}

function recordIdentity(row: CloudObject) {
  if (typeof row.recordName !== 'string') return null;
  const separator = row.recordName.indexOf('-');
  const kind = recordKind.options.find(
    (candidate) => prefix[candidate] === row.recordName?.toString().slice(0, separator)
  );
  if (!kind) return null;
  return { kind, id: row.recordName.slice(separator + 1) };
}

export async function journalPage(
  client: ICloudClient,
  owner: string,
  cursor?: string,
  limit = 100
) {
  let page: CloudObject;
  try {
    const response = await client.request('changes/zone', {
      zones: [{ zoneID: zone, ...(cursor ? { syncToken: cursor } : {}) }],
      resultsLimit: limit,
      desiredRecordTypes: ['MirrorRecord'],
    });
    [page] = cloudArray(response.zones);
    if (!page) throw invalidRecord();
    checkCloudError(page);
  } catch (error) {
    if (!(error instanceof ICloudError && error.code === 'zone_not_found')) throw error;
    const exists = await journalZoneExists(client, owner);
    throw new ICloudError(
      exists ? 'upstream_error' : 'zone_not_found',
      exists
        ? 'The private Sync zone exists, but iCloud could not return its changes.'
        : 'No Calorie Sync zone exists in this private iCloud account. The first confirmed record creation or native iCloud sync initializes it.'
    );
  }
  validateJournalZone(page.zoneID, owner);
  const removedKeys: string[] = [];
  const records = cloudArray(page.records).flatMap((row) => {
    checkCloudError(row);
    const identity = recordIdentity(row);
    if (!identity) return [];
    if (row.deleted === true) {
      removedKeys.push(`${identity.kind}:${identity.id}`);
      return [];
    }
    const record = decodeRecord(identity.kind, identity.id, row);
    if (!record.data) removedKeys.push(`${identity.kind}:${identity.id}`);
    return record.data ? [publicRecord(record)] : [];
  });
  if (
    typeof page.moreComing !== 'boolean' ||
    (page.moreComing && typeof page.syncToken !== 'string')
  )
    throw invalidRecord();
  return { records, removedKeys, nextCursor: page.moreComing ? String(page.syncToken) : null };
}

export async function listJournalRecords(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof recordList>
) {
  const page = await journalPage(client, owner, input.cursor, input.limit);
  return {
    items: page.records.filter((item) => item.kind === input.kind),
    nextCursor: page.nextCursor,
  };
}

function changeOperation(
  kind: RecordKind,
  recordId: string,
  data: CloudObject | null,
  current?: JournalRecord
) {
  const change = {
    recordName: journalName(kind, recordId).name,
    recordType: 'MirrorRecord',
    ...(current ? { recordChangeTag: current.version } : {}),
    fields: {
      modifiedAt: {
        value: Math.max(Date.now(), (current?.modifiedAt ?? 0) + 1),
        type: 'TIMESTAMP',
      },
      appendOnly: { value: 0, type: 'INT64' },
      ...(data ? { payload: { value: encodePayload(data), type: 'BYTES' } } : {}),
    },
  };
  // Replacing without payload creates the same persistent tombstone as iOS.
  return { operationType: current ? 'replace' : 'create', record: change };
}

async function writeOperations(
  client: ICloudClient,
  owner: string,
  operations: ReturnType<typeof changeOperation>[]
) {
  const response = await client.request('records/modify', {
    zoneID: zone,
    atomic: true,
    operations,
  });
  const results = cloudArray(response.records);
  if (results.length !== operations.length) throw invalidRecord();
  return results.map((row, index) => {
    checkCloudError(row);
    if (row.zoneID) validateJournalZone(row.zoneID, owner);
    const identity = recordIdentity(row);
    if (!identity || row.recordName !== operations[index].record.recordName) throw invalidRecord();
    const decoded = decodeRecord(identity.kind, identity.id, row);
    return publicRecord(decoded);
  });
}

export function sameData(a: CloudObject, b: CloudObject) {
  const canonical = (value: unknown): string => {
    if (Array.isArray(value)) return JSON.stringify(value.map(canonical));
    if (value && typeof value === 'object') {
      return JSON.stringify(
        Object.entries(value)
          .sort(([left], [right]) => left.localeCompare(right))
          .map(([key, item]) => [key, canonical(item)])
      );
    }
    return JSON.stringify(value);
  };
  return canonical(a) === canonical(b);
}

export function requireVersion(current: JournalRecord | null, expected: string) {
  if (!current || current.version !== expected) {
    throw new ICloudError(
      'conflict',
      'The record changed. Read it again before updating or deleting.'
    );
  }
  return current;
}

export async function createJournalRecord(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof recordCreate>
) {
  const key = journalName(input.kind, input.id);
  const data = validateRecord(input.kind, key.id, input.data);
  let current: JournalRecord | null;
  try {
    current = await lookup(client, owner, input.kind, key.id);
  } catch (error) {
    if (!(error instanceof ICloudError && error.code === 'zone_not_found')) throw error;
    await ensureJournalZone(client, owner);
    current = await lookup(client, owner, input.kind, key.id);
  }
  if (current) {
    if (current.data && sameData(current.data, data)) return publicRecord(current);
    throw new ICloudError('conflict', 'This record ID already exists. Read it before updating.');
  }
  const [record] = await writeOperations(client, owner, [
    changeOperation(input.kind, key.id, data),
  ]);
  return record;
}

function scaleNutrition(value: z.infer<typeof nutrients>, servings: number) {
  return Object.fromEntries(Object.entries(value).map(([key, amount]) => [key, amount * servings]));
}

export async function foodEntryPatch(
  current: CloudObject,
  patch: CloudObject,
  lookupFood: (id: string) => Promise<JournalRecord | null>
) {
  if (patch.nutrients || (patch.servings === undefined && patch.foodID === undefined)) return patch;
  const entry = schemas.foodEntry.parse(fieldsOnly('foodEntry', current));
  const servings = typeof patch.servings === 'number' ? patch.servings : entry.servings;
  const foodId = String(patch.foodID ?? entry.foodID).toLowerCase();
  const food = await lookupFood(foodId);
  if (food?.data) {
    const saved = schemas.food.parse(fieldsOnly('food', food.data));
    return { ...patch, foodName: saved.name, nutrients: scaleNutrition(saved.nutrients, servings) };
  }
  if (foodId !== entry.foodID.toLowerCase())
    throw new ICloudError('invalid_input', 'Supply nutrition for the new one-off food.');
  return {
    ...patch,
    nutrients: scaleNutrition(entry.nutrients, servings / Math.max(entry.servings, 0.0001)),
  };
}

export function validateRecordPatch(kind: RecordKind, data: CloudObject) {
  return schemas[kind].partial().parse(data) as CloudObject;
}

export async function updateJournalRecord(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof recordUpdate>
) {
  const key = journalName(input.kind, input.id);
  const patch = validateRecordPatch(input.kind, input.data);
  const current = requireVersion(
    await lookup(client, owner, input.kind, key.id),
    input.expectedVersion
  );
  const validated = validateRecord(input.kind, key.id, {
    ...(current.data ? fieldsOnly(input.kind, current.data) : {}),
    ...(input.kind === 'foodEntry' && current.data
      ? await foodEntryPatch(current.data, patch, (id) => lookup(client, owner, 'food', id))
      : patch),
  });
  // Preserve native fields added by later versions while accepting only known fields from MCP.
  const data = preserveNativeFields(current.data, validated);
  const [record] = await writeOperations(client, owner, [
    changeOperation(input.kind, key.id, data, current),
  ]);
  return record;
}

export async function deleteJournalRecord(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof recordDelete>
) {
  if (singleton[input.kind])
    throw new ICloudError('invalid_input', 'Update singleton settings instead of deleting them.');
  const key = journalName(input.kind, input.id);
  const current = requireVersion(
    await lookup(client, owner, input.kind, key.id),
    input.expectedVersion
  );
  if (!current.data) return publicRecord(current);
  const [record] = await writeOperations(client, owner, [
    changeOperation(input.kind, key.id, null, current),
  ]);
  return record;
}

export async function logSavedFood(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof savedFoodLog>
) {
  const entryId = input.id.toLowerCase();
  const existing = await lookup(client, owner, 'foodEntry', entryId);
  if (existing) {
    if (matchesSavedFoodLog(existing.data, input)) return publicRecord(existing);
    throw new ICloudError('conflict', 'This entry ID already exists. Read it before updating.');
  }
  const food = await lookup(client, owner, 'food', input.foodId.toLowerCase());
  if (!food?.data || food.data.isArchived)
    throw new ICloudError('not_found', 'Choose an active saved food.');
  const { data, updatedFood } = savedFoodLogData(food, input);
  const [entry] = await writeOperations(client, owner, [
    changeOperation('foodEntry', entryId, data),
    changeOperation('food', food.id, updatedFood, food),
  ]);
  return entry;
}

export function matchesSavedFoodLog(
  entry: JournalRecord['data'],
  input: z.infer<typeof savedFoodLog>
) {
  return (
    !!entry &&
    String(entry.foodID).toLowerCase() === input.foodId.toLowerCase() &&
    entry.servings === input.servings &&
    entry.meal === input.meal &&
    entry.timestamp === normalizeDate(input.timestamp)
  );
}

export function savedFoodLogData(food: JournalRecord, input: z.infer<typeof savedFoodLog>) {
  if (!food.data || food.data.isArchived)
    throw new ICloudError('not_found', 'Choose an active saved food.');
  const entryId = input.id.toLowerCase();
  const item = schemas.food.parse(fieldsOnly('food', food.data));
  const nutrition = scaleNutrition(item.nutrients, input.servings);
  const data = validateRecord('foodEntry', entryId, {
    foodID: food.id.toUpperCase(),
    foodName: item.name,
    meal: input.meal,
    timestamp: input.timestamp,
    servings: input.servings,
    nutrients: nutrition,
    isPackaged: item.isPackaged,
    labels: item.labels,
  });
  const updatedFood = { ...food.data, lastUsedAt: normalizeDate(input.timestamp) };
  return { data, updatedFood };
}
