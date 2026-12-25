import type { z } from 'zod';
import { dateKeyFormatter } from '../http';
import { historyDays, type historyInput } from '../icloud-nutrition';
import { scanRecords, type Context } from './records';
import { recordedNutritionHistory } from './summaries';
import { nativeSchemas } from './contract';
import { scan } from './health';

type Range = z.infer<typeof historyInput>;
type Event = {
  id: string;
  date: string;
  at: string;
  kind: string;
  name?: string;
  sets?: number;
  kilograms?: number;
  routineID?: string;
};
async function events(c: Context, input: Range) {
  historyDays(input);
  const formatter = dateKeyFormatter(input.timezone);
  const items: Event[] = [];
  function add(event: Omit<Event, 'date'>) {
    const date = formatter.format(Date.parse(event.at));
    if (date >= input.start && date <= input.end) items.push({ ...event, date });
  }
  const names = new Map<string, string>();
  for await (const r of scanRecords(c, ['routine'])) {
    names.set(r.id, nativeSchemas.routine.parse(r.data).name);
  }
  for await (const r of scanRecords(c, ['checkIn', 'weightEntry'])) {
    if (r.kind === 'checkIn') {
      const data = nativeSchemas.checkIn.parse(r.data);
      const routineID = data.routineID.toLowerCase();
      add({ id: r.id, kind: r.kind, at: data.date, routineID, name: names.get(routineID) });
    } else {
      const data = nativeSchemas.weightEntry.parse(r.data);
      add({ id: r.id, kind: r.kind, at: data.date, kilograms: data.kilograms });
    }
  }
  for await (const r of scan(c, 'workout')) {
    const w = nativeSchemas.workout.parse(JSON.parse(r.payload));
    if (w.template || !w.ended) continue;
    const sets = w.exercises.flatMap((e) => e.sets).filter((s) => s.completed).length;
    add({ id: r.id, kind: 'workout', at: w.started, name: w.name, sets });
  }
  return items.sort((a, b) => Date.parse(a.at) - Date.parse(b.at));
}
export async function listEvents(c: Context, i: Range) {
  const all = await events(c, i);
  const end = i.offset + i.limit;
  return {
    items: all.slice(i.offset, end),
    total: all.length,
    nextOffset: end >= all.length ? null : end,
    sequence: c.owner.sequence,
  };
}
export async function dailyMetrics(c: Context, i: Range) {
  const nutrition = await recordedNutritionHistory(c, i);
  const timeline = await events(c, i);
  return {
    ...nutrition,
    sequence: c.owner.sequence,
    items: nutrition.items.map(
      ({ date, recorded, foodLogged, waterLogged, waterMl, ...totals }) => {
        const logged = timeline.filter((e) => e.date === date);
        return {
          date,
          nutrition: foodLogged ? totals : null,
          waterMl: waterLogged ? waterMl : null,
          events: logged,
          coverage: recorded || logged.length ? 'recorded' : 'unknown',
        };
      }
    ),
  };
}
