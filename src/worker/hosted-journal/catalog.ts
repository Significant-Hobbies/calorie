import type { z } from 'zod';
import { publicRecord, type RecordKind } from '../icloud-records';
import type { cycleInput, foodsInput } from '../icloud-nutrition';
import { byteLength, HostedJournalError } from './contract';
import { type Context, lookup, scanRecords } from './records';

export const MAX_PAGE_ITEM_BYTES = 250_000;
const MAX_ORDER_KEY_BYTES = 8_000_000;
type OrderKey = { id: string; recent: string; name: string };
const compare = (left: OrderKey, right: OrderKey) =>
  right.recent.localeCompare(left.recent) ||
  left.name.localeCompare(right.name) ||
  left.id.localeCompare(right.id);

/** Keep only order keys during catalog scans, then fetch the requested page by
 * exact indexed IDs. This bounds memory independently of encrypted native fields. */
async function orderedPage(
  context: Context,
  kind: RecordKind,
  input: { offset: number; limit: number },
  key: (record: NonNullable<Awaited<ReturnType<typeof lookup>>>) => OrderKey | null
) {
  const matches: OrderKey[] = [];
  let orderBytes = 0;
  for await (const record of scanRecords(context, [kind])) {
    const item = key(record);
    if (!item) continue;
    orderBytes += byteLength(JSON.stringify(item));
    if (orderBytes > MAX_ORDER_KEY_BYTES)
      throw new HostedJournalError(
        'too_many_records',
        'The catalog order keys exceed the supported memory limit. Use a narrower query or paginated record reads.'
      );
    matches.push(item);
  }
  const page = matches.sort(compare).slice(input.offset, input.offset + input.limit);
  const items = [];
  let bytes = 0;
  const records = await Promise.all(page.map(({ id }) => lookup(context, kind, id)));
  for (const record of records) {
    if (!record?.data)
      throw new HostedJournalError('conflict', 'The catalog changed while reading its page.');
    const item = publicRecord(record);
    bytes += byteLength(JSON.stringify(item));
    if (bytes > MAX_PAGE_ITEM_BYTES) break;
    items.push(item);
  }
  const total = matches.length;
  return {
    items,
    total,
    nextOffset: input.offset + items.length < total ? input.offset + items.length : null,
    source: 'hosted-journal',
  };
}

export function searchHostedFoods(context: Context, input: z.infer<typeof foodsInput>) {
  const query = input.q?.toLowerCase() ?? '';
  return orderedPage(context, 'food', input, (record) => {
    const name = String(record.data?.name);
    if (
      record.data?.isArchived !== (input.status === 'archived') ||
      !name.toLowerCase().includes(query)
    )
      return null;
    return { id: record.id, recent: String(record.data?.lastUsedAt ?? ''), name };
  });
}

export function listHostedGoalCycles(context: Context, input: z.infer<typeof cycleInput>) {
  return orderedPage(context, 'goalCycle', input, (record) => ({
    id: record.id,
    recent: String(record.data?.startOn),
    name: '',
  }));
}
