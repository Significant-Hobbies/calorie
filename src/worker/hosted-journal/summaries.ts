import type { z } from 'zod';
import { round } from '../../lib/recommendations';
import { type JournalRecord, journalName, publicRecord } from '../icloud-records';
import {
  type dailyInput,
  dailyNutritionForRecords,
  dayBounds,
  type historyInput,
  historyDays,
} from '../icloud-nutrition';
import { addUtcDays } from '../mcp';
import { byteLength, HostedJournalError, nativeSchemas } from './contract';
import { dateKeyFormatter } from '../http';
import { nativeDailySummary, type ScoreFood } from './native-summary';
import { type Context, lookup, scanRecords } from './records';

type Entry = z.infer<typeof nativeSchemas.foodEntry>;
type Cycle = z.infer<typeof nativeSchemas.goalCycle>;
const MAX_DAY_BYTES = 250_000;

function nativeEntry(record: JournalRecord) {
  return nativeSchemas.foodEntry.parse({
    ...publicRecord(record).data,
    id: record.id,
    recordType: 'foodEntry',
  });
}

function recordedAt(record: JournalRecord) {
  const time = Date.parse(String(record.data?.timestamp));
  if (!Number.isFinite(time))
    throw new HostedJournalError('invalid_record', 'The journal entry date is invalid.');
  return time;
}

/** Only the requested day and last prior food are needed for daily totals and
 * completed fasting. Discard history while reading encrypted kind-index pages. */
async function dailyRecords(context: Context, input: z.infer<typeof dailyInput>) {
  const selected: JournalRecord[] = [];
  let bytes = 0;
  let previous: JournalRecord | null = null;
  let previousAt = -Infinity;
  const formatter = dateKeyFormatter(input.timezone);
  for await (const record of scanRecords(context, ['foodEntry', 'waterEntry'])) {
    const time = recordedAt(record);
    const date = formatter.format(time);
    if (date === input.date) {
      const item = publicRecord(record);
      bytes += byteLength(JSON.stringify(item));
      if (bytes > MAX_DAY_BYTES)
        throw new HostedJournalError(
          'too_many_records',
          'The selected day exceeds the response limit. Use paginated record reads.'
        );
      selected.push(item);
    } else if (record.kind === 'foodEntry' && date < input.date && time > previousAt) {
      previous = publicRecord(record);
      previousAt = time;
    }
  }
  return { selected, previous };
}

function scoreFood(record: JournalRecord): ScoreFood {
  const { isArchived, nutrients } = nativeSchemas.food.parse(record.data);
  const { calories, protein, carbohydrates, fat, fibre } = nutrients;
  return { isArchived, nutrients: { calories, protein, carbohydrates, fat, fibre } };
}

async function scoreFoods(context: Context, entries: Entry[]) {
  const ids = [...new Set(entries.map((entry) => entry.foodID.toLowerCase()))];
  const foods = new Map<string, ScoreFood>();
  // Small days use exact indexed key reads. Larger days avoid one D1 operation per food.
  if (ids.length <= 40) {
    const records = await Promise.all(ids.map((id) => lookup(context, 'food', id)));
    for (const record of records) if (record?.data) foods.set(record.id, scoreFood(record));
  } else {
    const wanted = new Set(ids);
    for await (const record of scanRecords(context, ['food'])) {
      if (wanted.has(record.id)) foods.set(record.id, scoreFood(record));
      if (foods.size === wanted.size) break;
    }
  }
  return foods;
}

async function activeCycle(context: Context) {
  let active: Cycle | null = null;
  for await (const record of scanRecords(context, ['goalCycle'])) {
    const cycle = nativeSchemas.goalCycle.parse(record.data);
    if (
      cycle.endOn == null &&
      (!active || Date.parse(cycle.updatedAt) > Date.parse(active.updatedAt))
    )
      active = cycle;
  }
  return active;
}

export async function hostedDailyNutrition(context: Context, input: z.infer<typeof dailyInput>) {
  dayBounds(input);
  const { selected, previous } = await dailyRecords(context, input);
  const entries = selected
    .filter((record) => record.kind === 'foodEntry')
    .map(nativeEntry)
    .sort((a, b) => Date.parse(a.timestamp) - Date.parse(b.timestamp));
  const profileRecord = await lookup(context, 'profile', journalName('profile').id);
  if (!profileRecord?.data)
    throw new HostedJournalError('invalid_record', 'The journal profile is unavailable.');
  const profile = nativeSchemas.profile.parse(profileRecord.data);
  const [foods, cycle] = await Promise.all([scoreFoods(context, entries), activeCycle(context)]);
  const records = [...selected, publicRecord(profileRecord), ...(previous ? [previous] : [])];
  const nutrition = dailyNutritionForRecords(records, input, 'hosted-journal');
  const fatByEntry = new Map(entries.map((entry) => [entry.id.toLowerCase(), entry.nutrients.fat]));
  const fatG = round(
    entries.reduce((sum, entry) => sum + entry.nutrients.fat, 0),
    1
  );
  return {
    ...nutrition,
    entries: nutrition.entries.map((entry) => ({
      ...entry,
      nutrients: { ...entry.nutrients, fat: fatByEntry.get(entry.id) },
    })),
    totals: { ...nutrition.totals, fatG },
    ...nativeDailySummary(entries, foods, profile, cycle, input.date, input.timezone),
  };
}

function emptyTotal(date: string) {
  return {
    date,
    calories: 0,
    carbsG: 0,
    proteinG: 0,
    fibreG: 0,
    fatG: 0,
    waterMl: 0,
    recorded: false,
    foodLogged: false,
    waterLogged: false,
  };
}
function accumulate(total: ReturnType<typeof emptyTotal>, record: JournalRecord) {
  total.recorded = true;
  if (record.kind === 'waterEntry') {
    total.waterLogged = true;
    total.waterMl += nativeSchemas.waterEntry.parse(record.data).millilitres;
    return;
  }
  const { nutrients } = nativeSchemas.foodEntry.parse(record.data);
  total.foodLogged = true;
  total.calories += nutrients.calories;
  total.carbsG += nutrients.carbohydrates;
  total.proteinG += nutrients.protein;
  total.fibreG += nutrients.fibre;
  total.fatG += nutrients.fat;
}
function roundTotal(total: ReturnType<typeof emptyTotal>) {
  return {
    ...total,
    calories: round(total.calories),
    carbsG: round(total.carbsG, 1),
    proteinG: round(total.proteinG, 1),
    fibreG: round(total.fibreG, 1),
    fatG: round(total.fatG, 1),
  };
}

/** History keeps one accumulator per returned day regardless of journal size. */
export async function recordedNutritionHistory(
  context: Context,
  input: z.infer<typeof historyInput>
) {
  const days = historyDays(input);
  const count = Math.max(0, Math.min(input.limit, days - input.offset));
  const totals = new Map(
    Array.from({ length: count }, (_, index) => {
      const date = addUtcDays(input.start, input.offset + index);
      return [date, emptyTotal(date)] as const;
    })
  );
  if (count) {
    const formatter = dateKeyFormatter(input.timezone);
    for await (const record of scanRecords(context, ['foodEntry', 'waterEntry'])) {
      const time = recordedAt(record);
      const total = totals.get(formatter.format(time));
      if (total) accumulate(total, record);
    }
  }
  return {
    items: [...totals.values()].map(roundTotal),
    total: days,
    nextOffset: input.offset + count < days ? input.offset + count : null,
    source: 'hosted-journal',
  };
}

export async function hostedNutritionHistory(
  context: Context,
  input: z.infer<typeof historyInput>
) {
  const result = await recordedNutritionHistory(context, input);
  return {
    ...result,
    items: result.items.map(({ foodLogged: _food, waterLogged: _water, ...total }) => total),
  };
}
