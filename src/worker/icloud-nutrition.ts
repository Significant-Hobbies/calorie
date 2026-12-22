import { z } from 'zod';
import { type ICloudClient, ICloudError } from '../server/icloud-client';
import { calculateCompletedFasts, round } from '../lib/recommendations';
import { addUtcDays, localMidnight } from './mcp';
import { dateKey } from './http';
import { type JournalRecord, journalPage } from './icloud-records';

const date = z.iso.date();
const timezone = z.string().min(1).max(80).default('UTC');
const pagination = {
  limit: z.number().int().min(1).max(50).default(10),
  offset: z.number().int().min(0).default(0),
};
export const dailyInput = z.strictObject({ date, timezone });
export const historyInput = z.strictObject({ start: date, end: date, timezone, ...pagination });
export const foodsInput = z.strictObject({
  q: z.string().trim().max(200).optional(),
  status: z.enum(['active', 'archived']).default('active'),
  ...pagination,
});
export const cycleInput = z.strictObject(pagination);

async function allRecords(client: ICloudClient, owner: string) {
  const records = new Map<string, JournalRecord>();
  let cursor: string | undefined;
  for (let index = 0; index < 20; index += 1) {
    const page = await journalPage(client, owner, cursor, 300);
    for (const key of page.removedKeys) records.delete(key);
    for (const record of page.records) records.set(`${record.kind}:${record.id}`, record);
    if (!page.nextCursor) return Array.from(records.values());
    cursor = page.nextCursor;
  }
  throw new ICloudError(
    'too_many_records',
    'The journal exceeds this summary window. Use list_journal_records with pagination.'
  );
}

function select(records: JournalRecord[], kind: JournalRecord['kind']) {
  return records.filter((item) => item.kind === kind && item.data);
}

const nutrients = z.object({
  calories: z.number(),
  carbohydrates: z.number(),
  protein: z.number(),
  fibre: z.number(),
});
const entrySchema = z.object({
  timestamp: z.string(),
  nutrients,
  foodName: z.string(),
  servings: z.number(),
});
const waterSchema = z.object({ timestamp: z.string(), millilitres: z.number() });
const totalsSchema = { calories: 0, carbsG: 0, proteinG: 0, fibreG: 0, waterMl: 0 };

function nutritionData(records: JournalRecord[]) {
  const entries = select(records, 'foodEntry').map((record) => ({
    ...entrySchema.parse(record.data),
    id: record.id,
    version: record.version,
  }));
  const waterEntries = select(records, 'waterEntry').map((record) => ({
    ...waterSchema.parse(record.data),
    id: record.id,
    version: record.version,
  }));
  return { entries, waterEntries };
}

function dailyTotals(
  entries: ReturnType<typeof nutritionData>['entries'],
  waterEntries: ReturnType<typeof nutritionData>['waterEntries']
) {
  const totals = entries.reduce(
    (sum, entry) => ({
      calories: sum.calories + entry.nutrients.calories,
      carbsG: sum.carbsG + entry.nutrients.carbohydrates,
      proteinG: sum.proteinG + entry.nutrients.protein,
      fibreG: sum.fibreG + entry.nutrients.fibre,
      waterMl: sum.waterMl,
    }),
    { ...totalsSchema }
  );
  return {
    calories: round(totals.calories),
    carbsG: round(totals.carbsG, 1),
    proteinG: round(totals.proteinG, 1),
    fibreG: round(totals.fibreG, 1),
    waterMl: waterEntries.reduce((sum, entry) => sum + entry.millilitres, 0),
  };
}

export async function dailyNutrition(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof dailyInput>
) {
  dayBounds(input);
  return dailyNutritionForRecords(await allRecords(client, owner), input, 'private-icloud');
}

export function dayBounds(input: z.infer<typeof dailyInput>) {
  const start = localMidnight(input.date, input.timezone);
  const end = localMidnight(addUtcDays(input.date, 1), input.timezone);
  if (start === null || end === null)
    throw new ICloudError('invalid_input', 'Choose a valid IANA timezone.');
  return { start, end };
}

export function dailyNutritionForRecords(
  records: JournalRecord[],
  input: z.infer<typeof dailyInput>,
  source: 'private-icloud' | 'hosted-journal'
) {
  const { start, end } = dayBounds(input);
  const all = nutritionData(records);
  const inDay = (entry: { timestamp: string }) =>
    dateKey(Date.parse(entry.timestamp), input.timezone) === input.date;
  const entries = all.entries.filter(inDay).sort((a, b) => a.timestamp.localeCompare(b.timestamp));
  const waterEntries = all.waterEntries.filter(inDay);
  const profile = select(records, 'profile')[0]?.data;
  const threshold =
    typeof profile?.fastingThresholdHours === 'number' ? profile.fastingThresholdHours : 12;
  const fasts = calculateCompletedFasts(
    all.entries.map((entry) => ({ eatenAt: Date.parse(entry.timestamp) })),
    input.timezone
  ).filter((fast) => fast.endAt >= start && fast.endAt < end && fast.durationHours >= threshold);
  return {
    date: input.date,
    timezone: input.timezone,
    source,
    entries,
    waterEntries,
    totals: dailyTotals(entries, waterEntries),
    targets: {
      calorieRange: profile?.manualCalorieRange ?? null,
      manualCalorieTarget: profile?.manualCalorieTarget ?? null,
      waterMl: profile?.waterTargetMillilitres ?? null,
    },
    fasting: { thresholdHours: threshold, completed: fasts },
  };
}

export function historyDays(input: z.infer<typeof historyInput>) {
  const start = localMidnight(input.start, input.timezone);
  const end = localMidnight(addUtcDays(input.end, 1), input.timezone);
  const days = Math.round((Date.parse(input.end) - Date.parse(input.start)) / 86400000) + 1;
  if (start === null || end === null || days < 1 || days > 366) {
    throw new ICloudError(
      'invalid_input',
      'Choose a valid range of at most 366 days and an IANA timezone.'
    );
  }
  return days;
}

export async function nutritionHistory(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof historyInput>
) {
  historyDays(input);
  return nutritionHistoryFromRecords(await allRecords(client, owner), input, 'private-icloud');
}

export function nutritionHistoryFromRecords(
  records: JournalRecord[],
  input: z.infer<typeof historyInput>,
  source: 'private-icloud' | 'hosted-journal'
) {
  const days = historyDays(input);
  const all = nutritionData(records);
  const count = Math.max(0, Math.min(input.limit, days - input.offset));
  const items = Array.from({ length: count }, (_, index) => {
    const day = addUtcDays(input.start, input.offset + index);
    const inDay = (entry: { timestamp: string }) =>
      dateKey(Date.parse(entry.timestamp), input.timezone) === day;
    const entries = all.entries.filter(inDay);
    const water = all.waterEntries.filter(inDay);
    return {
      date: day,
      ...dailyTotals(entries, water),
      recorded: Boolean(entries.length || water.length),
    };
  });
  return {
    items,
    total: days,
    nextOffset: input.offset + count < days ? input.offset + count : null,
    source,
  };
}

function page(
  records: JournalRecord[],
  input: { offset: number; limit: number },
  source = 'private-icloud'
) {
  return {
    items: records.slice(input.offset, input.offset + input.limit),
    total: records.length,
    nextOffset: input.offset + input.limit < records.length ? input.offset + input.limit : null,
    source,
  };
}

export async function searchSavedFoods(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof foodsInput>
) {
  return searchSavedFoodsFromRecords(await allRecords(client, owner), input, 'private-icloud');
}

export function searchSavedFoodsFromRecords(
  records: JournalRecord[],
  input: z.infer<typeof foodsInput>,
  source: 'private-icloud' | 'hosted-journal'
) {
  const query = input.q?.toLowerCase() ?? '';
  const foods = select(records, 'food')
    .filter(
      (item) =>
        item.data?.isArchived === (input.status === 'archived') &&
        String(item.data?.name).toLowerCase().includes(query)
    )
    .sort(
      (a, b) =>
        String(b.data?.lastUsedAt ?? '').localeCompare(String(a.data?.lastUsedAt ?? '')) ||
        String(a.data?.name).localeCompare(String(b.data?.name))
    );
  return page(foods, input, source);
}

export async function listGoalCycles(
  client: ICloudClient,
  owner: string,
  input: z.infer<typeof cycleInput>
) {
  return listGoalCyclesFromRecords(await allRecords(client, owner), input, 'private-icloud');
}

export function listGoalCyclesFromRecords(
  records: JournalRecord[],
  input: z.infer<typeof cycleInput>,
  source: 'private-icloud' | 'hosted-journal'
) {
  const cycles = select(records, 'goalCycle').sort((a, b) =>
    String(b.data?.startOn).localeCompare(String(a.data?.startOn))
  );
  return page(cycles, input, source);
}
