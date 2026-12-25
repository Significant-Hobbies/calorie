import { dailyMetrics, listEvents } from './timeline';
import * as health from './health';
import { healthInputs } from './health-input';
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
} from '../icloud-records';
import { cycleInput, dailyInput, foodsInput, historyInput } from '../icloud-nutrition';
import {
  byteLength,
  HostedJournalError,
  type HostedPrincipal,
  type HostedToolRequest,
} from './contract';
import { authorityResult, type HostedStore, type MutationPlan, type Owner } from './store';

import {
  dailyContextInput,
  routineCheckInInput,
  setDailyContext,
  setRoutineCheckIn,
} from './actions';
import { asJournal, type Context, lookup, recordWrite } from './records';

import { hostedDailyNutrition, hostedNutritionHistory } from './summaries';
import { listHostedGoalCycles, MAX_PAGE_ITEM_BYTES, searchHostedFoods } from './catalog';

const MAX_TOOL_RESPONSE_BYTES = 300_000;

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
        async (owner) => {
          requireMcp(owner, request, true);
          await health.authorizeHealth({ store, owner }, request.tool);
        },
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
  get_daily_metrics: readTool(historyInput, dailyMetrics),
  list_events: readTool(historyInput, listEvents),
  list_workouts: readTool(healthInputs.list_workouts, health.workouts),
  get_workout: readTool(healthInputs.get_workout, health.getWorkout),
  save_workout: writeTool(healthInputs.save_workout, (i) => i.requestId, health.saveWorkout),
  delete_workout: writeTool(healthInputs.delete_workout, (i) => i.requestId, health.deleteWorkout),
  list_reports: readTool(healthInputs.list_reports, health.visits),
  get_report: readTool(healthInputs.get_report, health.getReport),
  list_markers: readTool(healthInputs.list_markers, health.markers),
  get_history: readTool(healthInputs.get_history, health.history),
  compare_reports: readTool(healthInputs.compare_reports, health.compare),
  stage_report_import: readTool(healthInputs.stage_report_import, health.stage),
  confirm_report_import: writeTool(
    healthInputs.confirm_report_import,
    (i) => i.requestId,
    health.confirm
  ),
  delete_report: writeTool(healthInputs.delete_report, (i) => i.requestId, health.deleteReport),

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
  set_daily_context: writeTool(dailyContextInput, (input) => input.requestId, setDailyContext),
  set_routine_check_in: writeTool(
    routineCheckInInput,
    (input) => input.requestId,
    setRoutineCheckIn
  ),
  search_saved_foods: readTool(foodsInput, searchHostedFoods),
  get_daily_nutrition: readTool(dailyInput, hostedDailyNutrition),
  get_nutrition_history: readTool(historyInput, hostedNutritionHistory),
  list_goal_cycles: readTool(cycleInput, listHostedGoalCycles),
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
    await health.authorizeHealth({ store: this.store, owner }, request.tool);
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
