import type { z } from 'zod';
import {
  describeJournalSchema,
  fieldsOnly,
  foodEntryPatch,
  type JournalRecord,
  journalName,
  matchesSavedFoodLog,
  publicRecord,
  preserveNativeFields,
  recordCreate,
  recordDelete,
  recordKey,
  recordList,
  recordUpdate,
  requireVersion,
  sameData,
  savedFoodLog,
  savedFoodLogData,
  schemaRequest,
  validateRecord,
  validateRecordPatch,
  type RecordKind,
} from '../icloud-records';
import {
  cycleInput,
  dailyInput,
  dayBounds,
  dailyNutritionForRecords,
  foodsInput,
  historyInput,
  historyDays,
  listGoalCyclesFromRecords,
  nutritionHistoryFromRecords,
  searchSavedFoodsFromRecords,
} from '../icloud-nutrition';
import {
  byteLength,
  HostedJournalError,
  type HostedPrincipal,
  type HostedRecord,
  type HostedToolRequest,
} from './contract';
import {
  authorityResult,
  type HostedStore,
  type MutationPlan,
  newRecord,
  type Owner,
} from './store';

const MAX_SCAN_RECORDS = 6_000;
const MAX_SCAN_BYTES = 8_000_000;
const MAX_TOOL_RESPONSE_BYTES = 300_000;
const MAX_PAGE_ITEM_BYTES = 250_000;

function asJournal(record: HostedRecord): JournalRecord {
  return {
    kind: record.kind,
    id: record.id,
    version: record.version,
    modifiedAt: record.modifiedAt,
    data: record.payload === null ? null : JSON.parse(record.payload),
  };
}

function requireMcp(
  owner: Owner,
  request: Pick<HostedToolRequest, 'epoch' | 'consentRevision' | 'scopes'>,
  writable: boolean
) {
  if (
    !request.scopes.includes('calorie.read') ||
    (writable && !request.scopes.includes('calorie.write'))
  )
    throw new HostedJournalError(
      'insufficient_scope',
      'Authorize the required Calorie journal scope.'
    );
  if (
    owner.state !== 'active' ||
    owner.epoch !== request.epoch ||
    !owner.mcp_allowed ||
    owner.consent_revision !== request.consentRevision
  )
    throw new HostedJournalError(
      'consent_changed',
      'The hosted journal is unavailable or access has changed.'
    );
}

type Context = { store: HostedStore; owner: Owner };
async function lookup(context: Context, kind: RecordKind, id: string) {
  const record = await context.store.read(context.owner, kind, id);
  return record ? asJournal(record) : null;
}

function recordWrite(
  kind: RecordKind,
  id: string,
  data: JournalRecord['data'],
  prior: JournalRecord | null
) {
  return newRecord(
    { kind, id, payload: data === null ? null : JSON.stringify(data) },
    prior && { ...prior, payload: prior.data === null ? null : JSON.stringify(prior.data) }
  );
}

async function getRecord(context: Context, input: z.infer<typeof recordKey>) {
  const current = await lookup(context, input.kind, journalName(input.kind, input.id).id);
  if (!current) throw new HostedJournalError('not_found', 'The journal record was not found.');
  return publicRecord(current);
}

async function createRecord(context: Context, input: z.infer<typeof recordCreate>) {
  const { id } = journalName(input.kind, input.id);
  const data = validateRecord(input.kind, id, input.data);
  const prior = await lookup(context, input.kind, id);
  if (prior) {
    if (prior.data && sameData(prior.data, data))
      return { writes: [], result: publicRecord(prior) };
    throw new HostedJournalError(
      'conflict',
      'This record ID already exists. Read it before updating.'
    );
  }
  const write = recordWrite(input.kind, id, data, null);
  return { writes: [write], result: publicRecord(asJournal(write.record)) };
}

async function updateRecord(context: Context, input: z.infer<typeof recordUpdate>) {
  const { id } = journalName(input.kind, input.id);
  const patch = validateRecordPatch(input.kind, input.data);
  const current = requireVersion(await lookup(context, input.kind, id), input.expectedVersion);
  const resolved =
    input.kind === 'foodEntry' && current.data
      ? await foodEntryPatch(current.data, patch, (foodId) => lookup(context, 'food', foodId))
      : patch;
  const data = validateRecord(input.kind, id, {
    ...(current.data ? fieldsOnly(input.kind, current.data) : {}),
    ...resolved,
  });
  const write = recordWrite(input.kind, id, preserveNativeFields(current.data, data), current);
  return { writes: [write], result: publicRecord(asJournal(write.record)) };
}

async function deleteRecord(context: Context, input: z.infer<typeof recordDelete>) {
  if (!describeJournalSchema(input.kind).deletable)
    throw new HostedJournalError(
      'invalid_input',
      'Update singleton settings instead of deleting them.'
    );
  const { id } = journalName(input.kind, input.id);
  const current = requireVersion(await lookup(context, input.kind, id), input.expectedVersion);
  if (!current.data) return { writes: [], result: publicRecord(current) };
  const write = recordWrite(input.kind, id, null, current);
  return { writes: [write], result: publicRecord(asJournal(write.record)) };
}

async function logFood(context: Context, input: z.infer<typeof savedFoodLog>) {
  const id = input.id.toLowerCase();
  const existing = await lookup(context, 'foodEntry', id);
  if (existing) {
    if (matchesSavedFoodLog(existing.data, input))
      return { writes: [], result: publicRecord(existing) };
    throw new HostedJournalError(
      'conflict',
      'This entry ID already exists. Read it before updating.'
    );
  }
  const food = await lookup(context, 'food', input.foodId.toLowerCase());
  if (!food?.data || food.data.isArchived)
    throw new HostedJournalError('not_found', 'Choose an active saved food.');
  const { data, updatedFood } = savedFoodLogData(food, input);
  const entry = recordWrite('foodEntry', id, data, null);
  const foodWrite = recordWrite('food', food.id, updatedFood, food);
  return { writes: [entry, foodWrite], result: publicRecord(asJournal(entry.record)) };
}

async function listRecords(context: Context, input: z.infer<typeof recordList>) {
  const { owner } = context;
  const cursorPrefix = `${owner.epoch}:${input.kind}:`;
  if (input.cursor && !input.cursor.startsWith(cursorPrefix))
    throw new HostedJournalError('invalid_input', 'Choose a cursor from this hosted record list.');
  const after = input.cursor?.slice(cursorPrefix.length) ?? '';
  if (after && journalName(input.kind, after).id !== after)
    throw new HostedJournalError('invalid_input', 'The record cursor is invalid.');
  const limit = Math.min(input.limit, 20);
  const records = await context.store.recordPage(
    owner,
    { kind: input.kind, id: after },
    [input.kind],
    limit
  );
  let consumed = 0;
  let bytes = 0;
  const items: JournalRecord[] = [];
  for (const record of records) {
    if (record.payload !== null) {
      const item = publicRecord(asJournal(record));
      const size = byteLength(JSON.stringify(item));
      if (bytes + size > MAX_PAGE_ITEM_BYTES) break;
      bytes += size;
      items.push(item);
    }
    consumed += 1;
  }
  const last = records[consumed - 1];
  return {
    items,
    nextCursor:
      last && (consumed < records.length || records.length === limit)
        ? `${cursorPrefix}${last.id}`
        : null,
  };
}

function boundOffsetPage<
  T extends { items: JournalRecord[]; total: number; nextOffset: number | null },
>(page: T, offset: number) {
  let bytes = 0;
  const items = [];
  for (const item of page.items) {
    bytes += byteLength(JSON.stringify(item));
    if (bytes > MAX_PAGE_ITEM_BYTES) break;
    items.push(item);
  }
  return {
    ...page,
    items,
    nextOffset: offset + items.length < page.total ? offset + items.length : null,
  };
}

async function scan(context: Context, kinds: readonly RecordKind[]) {
  const records: JournalRecord[] = [];
  let scanned = 0;
  let bytes = 0;
  let after = { kind: '', id: '' };
  while (scanned <= MAX_SCAN_RECORDS) {
    const page = await context.store.scanPage(context.owner, after, kinds);
    scanned += page.length;
    for (const record of page) {
      bytes += byteLength(record.payload ?? '');
      if (scanned > MAX_SCAN_RECORDS || bytes > MAX_SCAN_BYTES)
        throw new HostedJournalError(
          'too_many_records',
          'The journal exceeds this summary window. Use paginated record reads.'
        );
      if (record.payload !== null) records.push(publicRecord(asJournal(record)));
    }
    const last = page.at(-1);
    if (!last) return records;
    after = { kind: last.kind, id: last.id };
  }
  throw new HostedJournalError(
    'too_many_records',
    'The journal exceeds this summary window. Use paginated record reads.'
  );
}

function readTool<T>(
  schema: z.ZodType<T>,
  run: (context: Context, input: T) => Promise<object> | object
) {
  return {
    write: false as const,
    run: (context: Context, args: unknown) => run(context, schema.parse(args)),
  };
}

function writeTool<T>(
  schema: z.ZodType<T>,
  key: (input: T) => string,
  plan: (context: Context, input: T) => Promise<MutationPlan<object>>
) {
  return {
    write: true as const,
    run: async (store: HostedStore, principal: HostedPrincipal, request: HostedToolRequest) => {
      requireMcp(await store.authority(principal), request, true);
      const input = schema.parse(request.args);
      return store.mutate(
        principal,
        (owner) => requireMcp(owner, request, true),
        `mcp:${request.tool}:${key(input)}`,
        input,
        (owner) => plan({ store, owner }, input)
      );
    },
  };
}

function keyOf(input: z.infer<typeof recordKey>) {
  return `${input.kind}:${journalName(input.kind, input.id).id}`;
}
const tools = {
  get_journal_record: readTool(recordKey, getRecord),
  list_journal_records: readTool(recordList, listRecords),
  get_journal_record_schema: readTool(schemaRequest, (_context, input) =>
    describeJournalSchema(input.kind)
  ),
  create_journal_record: writeTool(recordCreate, keyOf, createRecord),
  update_journal_record: writeTool(
    recordUpdate,
    (input) => `${keyOf(input)}:${input.expectedVersion}`,
    updateRecord
  ),
  delete_journal_record: writeTool(
    recordDelete,
    (input) => `${keyOf(input)}:${input.expectedVersion}`,
    deleteRecord
  ),
  log_saved_food: writeTool(savedFoodLog, (input) => input.id.toLowerCase(), logFood),
  search_saved_foods: readTool(foodsInput, async (context, input) =>
    boundOffsetPage(
      searchSavedFoodsFromRecords(await scan(context, ['food']), input, 'hosted-journal'),
      input.offset
    )
  ),
  get_daily_nutrition: readTool(dailyInput, async (context, input) => {
    dayBounds(input);
    return dailyNutritionForRecords(
      await scan(context, ['foodEntry', 'waterEntry', 'profile']),
      input,
      'hosted-journal'
    );
  }),
  get_nutrition_history: readTool(historyInput, async (context, input) => {
    historyDays(input);
    return nutritionHistoryFromRecords(
      await scan(context, ['foodEntry', 'waterEntry']),
      input,
      'hosted-journal'
    );
  }),
  list_goal_cycles: readTool(cycleInput, async (context, input) =>
    boundOffsetPage(
      listGoalCyclesFromRecords(await scan(context, ['goalCycle']), input, 'hosted-journal'),
      input.offset
    )
  ),
};

export class HostedJournalTools {
  constructor(private readonly store: HostedStore) {}

  async tool(principal: HostedPrincipal, request: HostedToolRequest) {
    const tool = Object.hasOwn(tools, request.tool)
      ? tools[request.tool as keyof typeof tools]
      : undefined;
    if (!tool) throw new HostedJournalError('invalid_input', 'This journal tool is unavailable.');
    if (tool.write)
      return { state: 'applied' as const, data: await tool.run(this.store, principal, request) };
    const owner = await this.store.authority(principal);
    requireMcp(owner, request, false);
    const data = await tool.run({ store: this.store, owner }, request.args);
    if (byteLength(JSON.stringify(data)) > MAX_TOOL_RESPONSE_BYTES)
      throw new HostedJournalError(
        'too_many_records',
        'The journal response exceeds the supported limit.'
      );
    await this.store.assertUnchanged(owner);
    return { state: 'read' as const, data };
  }

  async revokeMcp(
    principal: HostedPrincipal,
    request: Pick<HostedToolRequest, 'epoch' | 'consentRevision' | 'scopes'>
  ) {
    const owner = await this.store.authority(principal);
    if (
      owner.epoch === request.epoch &&
      owner.state === 'active' &&
      !owner.mcp_allowed &&
      owner.consent_revision === request.consentRevision + 1 &&
      request.scopes.includes('calorie.read') &&
      request.scopes.includes('calorie.write')
    )
      return authorityResult(owner);
    requireMcp(owner, request, true);
    await this.store.revoke(owner, 'mcp');
    return authorityResult(await this.store.authority(principal));
  }
}
