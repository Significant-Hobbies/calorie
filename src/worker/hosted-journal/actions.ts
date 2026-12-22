import { MAX_BATCH_RECORDS } from 'significant-hobbies-hub/hosted-journal';
import { z } from 'zod';
import {
  type JournalRecord,
  journalName,
  preserveNativeFields,
  publicRecord,
  sameData,
  validateRecord,
} from '../icloud-records';
import { dailyInput, dayBounds } from '../icloud-nutrition';
import { HostedJournalError } from './contract';
import { dateKeyFormatter } from '../http';
import { asJournal, type Context, lookup, recordWrite, scanRecords } from './records';

const uuid = z
  .string()
  .regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu)
  .transform((value) => value.toLowerCase());
const confirmedDay = dailyInput.extend({ requestId: uuid, confirm: z.literal(true) });
export const dailyContextInput = confirmedDay.extend({
  weightKilograms: z.number().positive().nullable(),
  note: z.string().max(20000),
  cycle: z.strictObject({
    enabled: z.boolean(),
    latestPeriodStart: z.iso.datetime({ offset: true }).nullish(),
    typicalCycleDays: z.number().int().positive().nullish(),
  }),
});
export const routineCheckInInput = confirmedDay.extend({ routineId: uuid, completed: z.boolean() });

async function recordsOnDay(
  context: Context,
  kind: 'weightEntry' | 'checkIn',
  day: { date: string; timezone: string },
  routineId?: string
) {
  const matches: JournalRecord[] = [];
  const formatter = dateKeyFormatter(day.timezone);
  for await (const record of scanRecords(context, [kind])) {
    const timestamp = Date.parse(String(record.data?.date));
    if (!Number.isFinite(timestamp))
      throw new HostedJournalError('invalid_record', 'The journal day is invalid.');
    if (formatter.format(timestamp) !== day.date) continue;
    if (routineId && String(record.data?.routineID).toLowerCase() !== routineId) continue;
    matches.push(record);
    if (matches.length > MAX_BATCH_RECORDS)
      throw new HostedJournalError(
        'too_many_records',
        'Too many records on the chosen day for one atomic change.'
      );
  }
  return matches;
}

async function newDayRecord(
  context: Context,
  kind: 'weightEntry' | 'checkIn',
  id: string,
  data: Record<string, unknown>
) {
  if (await lookup(context, kind, id))
    throw new HostedJournalError(
      'conflict',
      'This record ID already exists. Use a fresh request ID.'
    );
  return recordWrite(kind, id, validateRecord(kind, id, data), null);
}

function replaceRecord(
  kind: 'dailyNote' | 'cycleContext',
  id: string,
  input: Record<string, unknown> | null,
  prior: JournalRecord | null
) {
  const data = input && preserveNativeFields(prior?.data ?? null, validateRecord(kind, id, input));
  if (data === null ? !prior?.data : prior?.data && sameData(prior.data, data))
    return { write: null, result: prior?.data ? publicRecord(prior) : null };
  const write = recordWrite(kind, id, data, prior);
  return { write, result: data ? publicRecord(asJournal(write.record)) : null };
}

export async function setDailyContext(context: Context, input: z.infer<typeof dailyContextInput>) {
  const bounds = dayBounds(input);
  const current = await recordsOnDay(context, 'weightEntry', input);
  const weights = current.map((record) => recordWrite('weightEntry', record.id, null, record));
  const weight =
    input.weightKilograms === null
      ? null
      : await newDayRecord(context, 'weightEntry', input.requestId, {
          date: new Date(bounds.start).toISOString(),
          kilograms: input.weightKilograms,
        });
  const text = input.note.trim();
  const note = replaceRecord(
    'dailyNote',
    input.date,
    text ? { text } : null,
    await lookup(context, 'dailyNote', input.date)
  );
  const cycleId = journalName('cycleContext').id;
  const cycle = replaceRecord(
    'cycleContext',
    cycleId,
    {
      enabled: input.cycle.enabled,
      latestPeriodStart: input.cycle.latestPeriodStart ?? null,
      typicalCycleDays: input.cycle.typicalCycleDays ?? null,
    },
    await lookup(context, 'cycleContext', cycleId)
  );
  return {
    writes: [...weights, ...[weight, note.write, cycle.write].filter((write) => write !== null)],
    result: {
      date: input.date,
      timezone: input.timezone,
      weight: weight ? publicRecord(asJournal(weight.record)) : null,
      note: note.result,
      cycle: cycle.result,
    },
  };
}

export async function setRoutineCheckIn(
  context: Context,
  input: z.infer<typeof routineCheckInInput>
) {
  const bounds = dayBounds(input);
  const routine = await lookup(context, 'routine', input.routineId);
  if (!routine?.data || (input.completed && routine.data.isArchived))
    throw new HostedJournalError('not_found', 'Choose an active routine.');
  const matches = await recordsOnDay(context, 'checkIn', input, input.routineId);
  const result = {
    routineId: input.routineId,
    date: input.date,
    timezone: input.timezone,
    completed: input.completed,
  };
  if (!input.completed) {
    return {
      writes: matches.map((record) => recordWrite('checkIn', record.id, null, record)),
      result: { ...result, checkIn: null },
    };
  }
  if (matches[0]) return { writes: [], result: { ...result, checkIn: publicRecord(matches[0]) } };
  const write = await newDayRecord(context, 'checkIn', input.requestId, {
    routineID: input.routineId,
    date: new Date(bounds.start).toISOString(),
  });
  return { writes: [write], result: { ...result, checkIn: publicRecord(asJournal(write.record)) } };
}
