import { ICloudError } from '../../server/icloud-client';
import type { AppContext } from '../types';

/** The exact connected Google identity can no longer open the retired
 * product iCloud session after its hosted migration begins. */
export async function requireUnfencedICloudSubject(db: D1Database, subject: string) {
  const fence = await db
    .prepare('SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject=?')
    .bind(subject)
    .first();
  if (fence)
    throw new ICloudError(
      'hosted_authority',
      'Use the selected journal authority in Calorie and its connected MCP.'
    );
}

/** Historical D1 journal routes are separate from the live hosted journal.
 * Allow account deletion only after the hosted authority is retired. */
export async function historicalJournalResponse(
  c: AppContext,
  userId: string,
  accountDelete = false
) {
  const fences = await c.env.DB.prepare(`SELECT f.hosted_retired_at FROM mcp_icloud_hosted_fences f
    JOIN account a ON a.providerId='google' AND a.accountId=f.subject WHERE a.userId=?`)
    .bind(userId)
    .all<{ hosted_retired_at: number | null }>();
  if (!fences.results.length) return null;
  if (accountDelete && fences.results.every((fence) => fence.hosted_retired_at !== null))
    return null;
  const active = fences.results.some((fence) => fence.hosted_retired_at === null);
  return c.json(
    {
      code: accountDelete && active ? 'HOSTED_JOURNAL_ERASE_REQUIRED' : 'HOSTED_JOURNAL_AUTHORITY',
      message:
        accountDelete && active
          ? 'Export and erase the hosted journal in Calorie before deleting the linked account.'
          : 'Use the selected journal authority in Calorie and its connected MCP.',
    },
    409
  );
}
