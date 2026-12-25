import { isExtended } from './contract';
import { MAX_RECORDS } from 'significant-hobbies-hub/hosted-journal';
import type { JournalRecord, RecordKind } from '../icloud-records';
import { HostedJournalError, type HostedRecord } from './contract';
import { type HostedStore, newRecord, type Owner } from './store';

export type Context = { store: HostedStore; owner: Owner };

export function asJournal(record: HostedRecord): JournalRecord {
  if (isExtended(record.kind))
    throw new HostedJournalError('invalid_record', 'Native-only record.');
  return {
    kind: record.kind,
    id: record.id,
    version: record.version,
    modifiedAt: record.modifiedAt,
    data: record.payload === null ? null : JSON.parse(record.payload),
  };
}

export async function lookup(context: Context, kind: RecordKind, id: string) {
  const record = await context.store.read(context.owner, kind, id);
  return record ? asJournal(record) : null;
}

export function recordWrite(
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

/** The shared store uses the owner's kind/key index and bounded encrypted pages.
 * Stream raw payloads one page at a time; callers retain only required projections.
 * The caller must check the owner guard after a read or commit through store.mutate. */
export async function* scanRecords(context: Context, kinds: readonly RecordKind[]) {
  let scanned = 0;
  let after = { kind: '', id: '' };
  for (;;) {
    const page = await context.store.scanPage(context.owner, after, kinds);
    scanned += page.length;
    if (scanned > MAX_RECORDS)
      throw new HostedJournalError(
        'too_many_records',
        'The journal exceeds the supported record limit.'
      );
    for (const record of page) {
      if (record.payload !== null) yield asJournal(record);
    }
    const last = page.at(-1);
    if (!last) return;
    after = { kind: last.kind, id: last.id };
  }
}
