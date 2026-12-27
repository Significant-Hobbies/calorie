import exercises from '../../../ios/Sources/Calorie/Resources/Exercises.json';
import { canonicalJson, sha256 } from 'significant-hobbies-hub/hosted-journal';
import type { z } from 'zod';
import {
  byteLength,
  HostedJournalError,
  type HostedRecord,
  nativeSchemas,
  calorieRecordPolicy,
} from './contract';
import { healthInputs as inputs, healthAccess, labReport } from './health-input';
import type { Context } from './records';
import { newRecord } from './store';

type Report = z.infer<typeof labReport>;
type Row = Report['rows'][number];
type Kind = 'workout' | 'labReport';
type Input<K extends keyof typeof inputs> = z.infer<(typeof inputs)[K]>;
const accessId = healthAccess.shape.id.value;
function conflict(): never {
  throw new HostedJournalError('conflict', 'Refresh the record or preview.');
}

export async function authorizeHealth(c: Context, name: string) {
  const timeline = name === 'get_daily_metrics' || name === 'list_events';
  if (!timeline && !Object.hasOwn(inputs, name)) return;
  const record = await c.store.read(c.owner, 'healthAccess', accessId);
  const access = record?.payload && healthAccess.parse(JSON.parse(record.payload));
  const domain = timeline || name.includes('workout') ? 'workouts' : 'reports';
  if (!access || access.consentRevision !== c.owner.consent_revision || !access[domain])
    throw new HostedJournalError('consent_changed', 'Enable sharing in Health.');
}

export async function* scan(c: Context, kind: Kind) {
  let after = { kind: '', id: '' };
  for (;;) {
    const records = await c.store.scanPage(c.owner, after, [kind]);
    const last = records.at(-1);
    if (!last) return;
    for (const record of records) if (record.payload) yield { ...record, payload: record.payload };
    after = { kind, id: last.id };
  }
}

function page(c: Context, input: Input<'list_reports'>, items: unknown[]) {
  const [sequence, start] = input.cursor?.split(':').map(Number) ?? [c.owner.sequence, 0];
  if (sequence !== c.owner.sequence || start > items.length) conflict();
  const end = start + input.limit;
  return {
    items: items.slice(start, end),
    nextCursor: end >= items.length ? null : sequence + ':' + end,
    sequence,
  };
}
function identity(r: HostedRecord) {
  return { id: r.id, version: r.version, modifiedAt: r.modifiedAt };
}
async function get(c: Context, kind: Kind, id: string) {
  const r = await c.store.read(c.owner, kind, id.toLowerCase());
  if (!r?.payload) throw new HostedJournalError('not_found', 'Record not found.');
  return { ...identity(r), data: nativeSchemas[kind].parse(JSON.parse(r.payload)) };
}
export const getWorkout = (c: Context, i: Input<'get_workout'>) => get(c, 'workout', i.id);
export const getReport = (c: Context, i: Input<'get_report'>) => get(c, 'labReport', i.id);

async function catalogue(c: Context, i: Input<'list_workouts'>) {
  const entries = new Map(
    Object.entries(exercises).map(([name, terms]) => [
      name.toLowerCase(),
      { name, terms, demoID: null as string | null },
    ])
  );
  const latest = new Map<string, number>();
  for await (const r of scan(c, 'workout')) {
    const w = nativeSchemas.workout.parse(JSON.parse(r.payload));
    for (const move of w.exercises) {
      const key = move.name.trim().toLowerCase();
      const item = entries.get(key) ?? { name: move.name, terms: '', demoID: null };
      if (move.demoID && Date.parse(w.started) > (latest.get(key) ?? -Infinity)) {
        item.demoID = move.demoID;
        latest.set(key, Date.parse(w.started));
      }
      entries.set(key, item);
    }
  }
  const query = i.exercise?.toLowerCase() ?? '';
  return page(
    c,
    i,
    [...entries.values()]
      .filter((e) => e.name.toLowerCase().includes(query) || e.terms.includes(query))
      .sort((a, b) => a.name.localeCompare(b.name))
  );
}

export async function workouts(c: Context, i: Input<'list_workouts'>) {
  if (i.catalogue) return catalogue(c, i);
  const items = [];
  for await (const r of scan(c, 'workout')) {
    const w = nativeSchemas.workout.parse(JSON.parse(r.payload));
    if (i.from && Date.parse(w.started) < Date.parse(i.from)) continue;
    if (i.through && Date.parse(w.started) > Date.parse(i.through)) continue;
    const names = w.exercises.map((e) => e.name);
    if (i.exercise && !names.some((n) => n.toLowerCase().includes(i.exercise?.toLowerCase() ?? '')))
      continue;
    items.push({
      ...identity(r),
      name: w.name,
      started: w.started,
      ended: w.ended ?? null,
      template: w.template,
      exercises: names,
    });
  }
  return page(
    c,
    i,
    items.sort((a, b) => Date.parse(b.started) - Date.parse(a.started))
  );
}
function marker(name: string) {
  const key = name
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim();
  const aliases: Record<string, string> = {
    'serum ferritin': 'Ferritin',
    'ferritin serum': 'Ferritin',
    ferritin: 'Ferritin',
    hba1c: 'HbA1c',
    'hb a1c': 'HbA1c',
    'glycated hemoglobin': 'HbA1c',
    'glycosylated haemoglobin': 'HbA1c',
    'glycosylated hemoglobin hba1c': 'HbA1c',
    'glycosylated haemoglobin hba1c': 'HbA1c',
    'lp a': 'Lp(a)',
    'lipoprotein a': 'Lp(a)',
    't4 free': 'Free T4',
    'free t4': 'Free T4',
    ft4: 'Free T4',
    't3 free': 'Free T3',
    'free t3': 'Free T3',
    ft3: 'Free T3',
  };
  return Object.hasOwn(aliases, key) ? aliases[key] : name.trim();
}
function comparable(row: Row) {
  return JSON.stringify([
    marker(row.label).toLowerCase(),
    row.unit.trim(),
    row.specimen.toLowerCase(),
    row.method.toLowerCase(),
  ]);
}
function summary(r: HostedRecord, d: Report) {
  return {
    ...identity(r),
    lab: d.lab,
    patient: d.patient,
    collected: d.collected,
    zone: d.zone,
    timed: d.timed,
    count: d.rows.length,
  };
}
async function* reports(c: Context) {
  for await (const r of scan(c, 'labReport')) {
    const report = labReport.parse(JSON.parse(r.payload));
    yield { report, visit: summary(r, report) };
  }
}
export async function visits(c: Context, i: Input<'list_reports'>) {
  const items = [];
  for await (const { visit } of reports(c)) items.push(visit);
  return page(
    c,
    i,
    items.sort((a, b) => Date.parse(b.collected) - Date.parse(a.collected))
  );
}
export async function markers(c: Context, i: Input<'list_markers'>) {
  const names = new Set<string>();
  for await (const { report } of reports(c))
    for (const row of report.rows) names.add(marker(row.label));
  return page(c, i, [...names].sort());
}
export async function history(c: Context, i: Input<'get_history'>) {
  const items = [];
  for await (const { report, visit } of reports(c)) {
    for (const row of report.rows)
      if (marker(row.label).toLowerCase() === marker(i.marker).toLowerCase())
        items.push({ visit, row });
  }
  return page(
    c,
    i,
    items.sort(
      (a, b) =>
        Date.parse(b.row.sourceCollection ?? b.visit.collected) -
        Date.parse(a.row.sourceCollection ?? a.visit.collected)
    )
  );
}
function group(rows: Row[]) {
  const map = new Map<string, Row[]>();
  for (const row of rows) {
    const key = comparable(row);
    map.set(key, [...(map.get(key) ?? []), row]);
  }
  return map;
}
function delta(a: Row[], b: Row[]) {
  if (a.length !== 1 || b.length !== 1 || !a[0].unit.trim()) return null;
  if (![a[0], b[0]].every((r) => /^[+-]?\d+(?:\.\d+)?$/u.test(r.result))) return null;
  const change = Number(b[0].result) - Number(a[0].result);
  return Number.isFinite(change) ? Number(change.toPrecision(12)) : null;
}
export async function compare(c: Context, i: Input<'compare_reports'>) {
  const a = labReport.parse((await getReport(c, { id: i.earlier })).data);
  const b = labReport.parse((await getReport(c, { id: i.later })).data);
  if (
    a.patient.toLowerCase() !== b.patient.toLowerCase() ||
    a.id === b.id ||
    Date.parse(a.collected) > Date.parse(b.collected)
  )
    conflict();
  const left = group(a.rows),
    right = group(b.rows);
  return {
    earlier: a.id,
    later: b.id,
    items: [...new Set([...left.keys(), ...right.keys()])].map((key) => {
      const earlier = left.get(key) ?? [],
        later = right.get(key) ?? [];
      return { earlier, later, delta: delta(earlier, later) };
    }),
  };
}

async function current(c: Context, kind: Kind, id: string, expected: string | null) {
  const prior = await c.store.read(c.owner, kind, id.toLowerCase());
  if ((prior?.version ?? null) !== expected || prior?.payload === null) conflict();
  return prior;
}
async function change(c: Context, kind: Kind, id: string, expected: string | null, data: unknown) {
  const prior = await current(c, kind, id, expected);
  const raw = { kind, id: id.toLowerCase(), payload: data === null ? null : JSON.stringify(data) };
  calorieRecordPolicy.validate(raw);
  const write = newRecord(raw, prior);
  return { writes: [write], result: { ...identity(write.record), deleted: data === null } };
}
export async function saveWorkout(c: Context, i: Input<'save_workout'>) {
  const w = i.workout;
  if (!w.template && !w.ended) {
    for await (const r of scan(c, 'workout')) {
      const other = nativeSchemas.workout.parse(JSON.parse(r.payload));
      if (!other.template && !other.ended && r.id !== w.id.toLowerCase()) conflict();
    }
  }
  return change(c, 'workout', w.id, i.expectedVersion, w);
}
export const deleteWorkout = (c: Context, i: Input<'delete_workout'>) =>
  change(c, 'workout', i.id, i.expectedVersion, null);
export const deleteReport = (c: Context, i: Input<'delete_report'>) =>
  change(c, 'labReport', i.id, i.expectedVersion, null);

function overlaps(a: Report, b: Report) {
  if (
    a.patient.toLowerCase() !== b.patient.toLowerCase() ||
    a.lab.toLowerCase() !== b.lab.toLowerCase()
  )
    return false;
  if (a.accession && b.accession) return a.accession === b.accession;
  if (a.timed && b.timed)
    return Math.abs(Date.parse(a.collected) - Date.parse(b.collected)) < 60000;
  const date = new Intl.DateTimeFormat('en', { timeZone: a.zone });
  return date.format(Date.parse(a.collected)) === date.format(Date.parse(b.collected));
}
export async function stage(c: Context, i: Input<'stage_report_import'>) {
  const { report, expectedVersion } = i;
  if (byteLength(JSON.stringify(report)) > 100000)
    throw new HostedJournalError('too_many_records', 'Report too large.');
  const prior = await current(c, 'labReport', report.id, expectedVersion);
  const original = prior?.payload ? labReport.parse(JSON.parse(prior.payload)) : null;
  if (
    original &&
    (original.sourceHash !== report.sourceHash || original.patient !== report.patient)
  )
    conflict();
  const duplicates = [];
  for await (const other of reports(c)) {
    if (other.visit.id === report.id.toLowerCase()) continue;
    if (report.sourceHash && report.sourceHash === other.report.sourceHash) conflict();
    if (overlaps(report, other.report)) duplicates.push(other.visit.id);
  }
  const repeated = [...group(report.rows).values()].some((rows) => rows.length > 1);
  const preview = await sha256(
    canonicalJson([c.owner.epoch, c.owner.consent_revision, report, expectedVersion, duplicates])
  );
  return { preview, report, duplicates, repeated, expectedVersion };
}
export async function confirm(c: Context, i: Input<'confirm_report_import'>) {
  const checked = await stage(c, i);
  if (
    i.preview !== checked.preview ||
    ((checked.repeated || checked.duplicates.length > 0) && !i.keepSeparate)
  )
    conflict();
  return change(c, 'labReport', i.report.id, i.expectedVersion, i.report);
}
