import { bodyLimit } from 'hono/body-limit';
import { z } from 'zod';
import { createAuth } from '../server/auth';
import { verifyCalorieAuth0Grant } from '../server/auth0-mcp';
import { ICloudError, type ICloudClient } from '../server/icloud-client';
import {
  authorizeICloudPairing,
  beginICloudPairing,
  browserICloudConnections,
  disconnectBrowserICloud,
  disconnectICloud,
  finishICloudPairing,
  iCloudConnectionStatus,
  openICloudPairing,
  stageICloudPairing,
  withICloudSession,
} from '../server/icloud-session';
import {
  createJournalRecord,
  deleteJournalRecord,
  describeJournalSchema,
  getJournalRecord,
  journalZoneExists,
  listJournalRecords,
  logSavedFood,
  recordCreate,
  recordDelete,
  recordKey,
  recordList,
  recordUpdate,
  savedFoodLog,
  schemaRequest,
  updateJournalRecord,
} from './icloud-records';
import {
  cycleInput,
  dailyInput,
  dailyNutrition,
  foodsInput,
  historyInput,
  listGoalCycles,
  nutritionHistory,
  searchSavedFoods,
} from './icloud-nutrition';
import type { App, AppContext } from './types';
import { requireUnfencedICloudSubject } from './hosted-journal/legacy-access';

const empty = z.strictObject({});
const confirmed = z.strictObject({ confirm: z.literal(true) });
const PROTOCOLS = ['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'];
const ORIGIN = 'https://calorie.significanthobbies.com';
const COOKIE = '__Host-calorie-icloud-pairing';

type Tool = {
  description: string;
  inputSchema: object;
  write: boolean;
  destructive: boolean;
  run: (c: AppContext, subject: string, input: unknown) => Promise<object> | object;
};

function defineTool<T>(
  description: string,
  schema: z.ZodType<T>,
  run: (c: AppContext, subject: string, input: T) => Promise<object> | object,
  write = false,
  destructive = false
): Tool {
  return {
    description,
    inputSchema: z.toJSONSchema(schema),
    write,
    destructive,
    run: (c, subject, input) => run(c, subject, schema.parse(input)),
  };
}

function journalTool<T>(
  description: string,
  schema: z.ZodType<T>,
  run: (client: ICloudClient, owner: string, input: T) => Promise<object>,
  write = false,
  destructive = false
) {
  return defineTool(
    description,
    schema,
    (c, subject, input) =>
      withICloudSession(c.env, subject, (client, owner) => run(client, owner, input)),
    write,
    destructive
  );
}

const tools: Record<string, Tool> = {
  connect_icloud: defineTool(
    'Get a short-lived link to authorize Calorie’s private iCloud journal. Open the link yourself and use the Apple Account configured in the app.',
    empty,
    (c, subject) => beginICloudPairing(c.env, subject)
  ),
  get_icloud_connection: defineTool(
    'Check whether an Apple iCloud session has been paired. Optionally checkJournal=true to verify its private Calorie journal zone with a live Apple request.',
    z.strictObject({ checkJournal: z.boolean().optional() }),
    async (c, subject, input) => {
      const status = await iCloudConnectionStatus(c.env, subject);
      const disconnectUrl = `${ORIGIN}/api/icloud/connect/disconnect`;
      if (!input.checkJournal || !status.connected || status.busy)
        return { ...status, disconnectUrl };
      try {
        const journalReady = await withICloudSession(c.env, subject, journalZoneExists);
        return { ...status, journalReady, disconnectUrl };
      } catch (error) {
        return {
          ...(await iCloudConnectionStatus(c.env, subject)),
          journalReady: null,
          journalError: safeError(error),
          disconnectUrl,
        };
      }
    }
  ),
  disconnect_icloud: defineTool(
    'Disconnect the stored Apple session and cancel pending pairing links. Requires confirmation.',
    confirmed,
    (c, subject) => disconnectICloud(c.env, subject),
    true,
    true
  ),
  get_daily_nutrition: journalTool(
    'Read a nutrition day from the current private iCloud journal.',
    dailyInput,
    dailyNutrition
  ),
  get_nutrition_history: journalTool(
    'Read up to 366 inclusive days of nutrition history. Follow nextOffset for additional pages.',
    historyInput,
    nutritionHistory
  ),
  search_saved_foods: journalTool(
    'Search saved foods in private iCloud, optionally including archived foods.',
    foodsInput,
    searchSavedFoods
  ),
  list_goal_cycles: journalTool(
    'List recorded goal cycles from your private journal.',
    cycleInput,
    listGoalCycles
  ),
  get_journal_record_schema: defineTool(
    'Get the allowed create and update fields for each native journal record type, with exact units and enum values.',
    schemaRequest,
    (_c, _subject, input) => describeJournalSchema(input.kind)
  ),
  list_journal_records: journalTool(
    'List a page of food, foodEntry, waterEntry, weightEntry, routine, checkIn, goalCycle, profile, cycleContext, theme, or dailyNote records. Continue with nextCursor even if a page has no matching records. Routines are user-named reminders only.',
    recordList,
    listJournalRecords
  ),
  get_journal_record: journalTool(
    'Read a record and its version. UUIDs identify entries, foods, routines and cycles; daily notes use YYYY-MM-DD; singleton settings omit id.',
    recordKey,
    getJournalRecord
  ),
  create_journal_record: journalTool(
    'Create a journal record using its schema, user-confirmed values, and a stable client-generated UUID (or a date for daily notes). Supply confirm=true only after the user has authorized the change.',
    recordCreate,
    createJournalRecord,
    true
  ),
  update_journal_record: journalTool(
    'Patch journal fields using the version returned by a read. Supports food, nutrition entries, water, weight, routine/check-in logs, goals, profile, cycle context, theme and daily notes. Supply confirm=true only after user authorization.',
    recordUpdate,
    updateJournalRecord,
    true,
    true
  ),
  delete_journal_record: journalTool(
    'Delete a journal record by ID and exact version. Creates a sync tombstone. Singleton settings must be updated instead. Supply confirm=true only after the user requests the deletion.',
    recordDelete,
    deleteJournalRecord,
    true,
    true
  ),
  log_saved_food: journalTool(
    'Log a serving quantity of a saved food at the specified timestamp, calculate nutrients from the saved food, and update last-used time atomically. Use a stable UUID to safely retry. Requires user confirmation.',
    savedFoodLog,
    logSavedFood,
    true
  ),
};

function safeError(error: unknown) {
  if (error instanceof ICloudError) return { code: error.code, message: error.message };
  if (error instanceof z.ZodError)
    return { code: 'invalid_input', message: 'Check the record schema and required inputs.' };
  return { code: 'unavailable', message: 'Calorie could not complete the iCloud operation.' };
}

function rpc(id: string | number | null, result: unknown) {
  return Response.json(
    { jsonrpc: '2.0', id, result },
    { headers: { 'Cache-Control': 'no-store' } }
  );
}

function rpcError(id: string | number | null, code: number, message: string) {
  return Response.json(
    { jsonrpc: '2.0', id, error: { code, message } },
    { headers: { 'Cache-Control': 'no-store' } }
  );
}

function toolResult(name: string, data: object, isError = false) {
  const fields = data as Record<string, unknown>;
  const paginated = Array.isArray(fields.items);
  const hasMore = Boolean(fields.nextCursor || fields.nextOffset != null);
  const structuredContent = {
    schemaVersion: '1',
    ok: !isError,
    app: 'calorie',
    tool: name,
    generatedAt: new Date().toISOString(),
    retrievalMode: 'private-icloud',
    hasMore,
    truncated: hasMore,
    provenance: [{ label: 'Calorie private iCloud journal', url: ORIGIN }],
    ...(isError
      ? { error: { ...fields, retryable: false } }
      : paginated
        ? fields
        : { item: fields }),
  };
  return {
    isError,
    structuredContent,
    content: [{ type: 'text', text: JSON.stringify(structuredContent) }],
  };
}

const messageSchema = z.object({
  jsonrpc: z.literal('2.0'),
  id: z.union([z.string(), z.number().int()]).optional(),
  method: z.string(),
  params: z
    .object({
      name: z.string().optional(),
      arguments: z.unknown().optional(),
      protocolVersion: z.string().optional(),
    })
    .optional(),
});

type Grant = NonNullable<Awaited<ReturnType<typeof verifyCalorieAuth0Grant>>>;
type MessageParams = z.infer<typeof messageSchema>['params'];

async function callJournalTool(
  c: AppContext,
  grant: Grant,
  id: string | number,
  params: MessageParams
) {
  const name = params?.name ?? '';
  const tool = Object.hasOwn(tools, name) ? tools[name] : undefined;
  if (!tool) return rpcError(id, -32602, 'Unknown tool.');
  if (tool.write && !grant.delegatedWrite)
    return rpc(
      id,
      toolResult(
        name,
        {
          code: 'insufficient_scope',
          message: 'Authorize calorie.write before changing the journal.',
        },
        true
      )
    );
  try {
    await requireUnfencedICloudSubject(c.env.DB, grant.googleId);
    return rpc(id, toolResult(name, await tool.run(c, grant.googleId, params?.arguments ?? {})));
  } catch (error) {
    return rpc(id, toolResult(name, safeError(error), true));
  }
}

async function mcpRequest(c: AppContext) {
  const header = c.req.header('Authorization') ?? '';
  const token = /^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/u.exec(header)?.[1];
  const grant = token && (await verifyCalorieAuth0Grant(token, c.env));
  if (!grant || !grant.delegatedRead)
    return c.json({ code: 'UNAUTHORIZED', message: 'Authorize Calorie account access.' }, 401);
  const parsed = messageSchema.safeParse(await c.req.json().catch(() => null));
  if (!parsed.success) return rpcError(null, -32600, 'Invalid JSON-RPC request.');
  return dispatchMessage(c, grant, parsed.data);
}

function dispatchMessage(
  c: AppContext,
  grant: Grant,
  { method, params, id }: z.infer<typeof messageSchema>
) {
  if (method === 'notifications/initialized' && id === undefined)
    return new Response(null, { status: 202 });
  if (id === undefined) return rpcError(null, -32600, 'A request ID is required.');
  if (method === 'initialize') {
    const requested = params?.protocolVersion;
    return rpc(id, {
      protocolVersion: requested && PROTOCOLS.includes(requested) ? requested : PROTOCOLS[0],
      serverInfo: { name: 'calorie-by-significant-hobbies', version: '2.0.0' },
      capabilities: { tools: { listChanged: false } },
      instructions:
        'Private Calorie iCloud journal. Pair your own Apple Account first. Confirm every write with the user. Routines only record user-named reminders or check-offs, never medication dosage or medical advice.',
    });
  }
  if (method === 'ping') return rpc(id, {});
  if (method === 'tools/list')
    return rpc(id, {
      tools: Object.entries(tools).map(([name, tool]) => ({
        name,
        description: tool.description,
        inputSchema: tool.inputSchema,
        annotations: {
          readOnlyHint: !tool.write && !tool.destructive && name !== 'connect_icloud',
          destructiveHint: tool.destructive,
          openWorldHint: false,
        },
      })),
    });
  if (method === 'tools/call') return callJournalTool(c, grant, id, params);
  return rpcError(id, -32601, 'Method unavailable.');
}

function browserPage(
  content: string,
  status = 200,
  cookie?: string,
  permitsGoogleRedirect = false
) {
  return new Response(
    `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Calorie · Connect iCloud</title><style>body{font-family:system-ui,sans-serif;max-width:36rem;margin:4rem auto;padding:0 1.5rem;line-height:1.6;color:#173e31;background:#fbfaf5}button{font:inherit;padding:.7rem 1.2rem;border:0;border-radius:.6rem;color:white;background:#24674c;cursor:pointer}</style><main><h1>Calorie</h1>${content}</main></html>`,
    {
      status,
      headers: {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
        'Referrer-Policy': 'strict-origin',
        'Content-Security-Policy': `default-src 'none'; style-src 'unsafe-inline'; form-action 'self'${permitsGoogleRedirect ? ' https://accounts.google.com' : ''}; frame-ancestors 'none'; base-uri 'none'`,
        ...(cookie ? { 'Set-Cookie': cookie } : {}),
      },
    }
  );
}

function pairingCookie(value: string, maxAge: number, sameSite = 'Lax') {
  return `${COOKIE}=${value}; Path=/; Secure; HttpOnly; SameSite=${sameSite}; Max-Age=${maxAge}`;
}

function browserPairing(c: AppContext) {
  const ticket = c.req.query('ticket') ?? '';
  if (!/^[a-f0-9]{64}$/u.test(ticket))
    return browserPage('<p>Start a new connection from the Calorie MCP.</p>', 400);
  return browserPage(
    `<p>Verify the Google account you connected to the MCP, then authorize the Apple Account you use for iCloud in Calorie. Your MCP account will be able to access your private journal with the permissions you grant.</p><form method="post" action="/api/icloud/connect"><input type="hidden" name="ticket" value="${ticket}"><button type="submit">Verify Google account</button></form>`,
    200,
    undefined,
    true
  );
}

async function startBrowserPairing(c: AppContext) {
  if (c.req.header('Origin') !== ORIGIN)
    return browserPage('<p>Open the connection link from the Calorie MCP.</p>', 403);
  try {
    const form = await c.req.parseBody();
    const ticket = typeof form.ticket === 'string' ? form.ticket : '';
    const browser = await openICloudPairing(c.env, ticket);
    return await googleRedirect(c, '/api/icloud/connect/google', pairingCookie(browser, 600));
  } catch {
    return browserPage(
      '<p>Could not verify your Google account. Start a new connection from the MCP.</p>',
      400
    );
  }
}

async function googleRedirect(c: AppContext, callback: string, pairing?: string) {
  const signIn = await createAuth(c.env, c.req.url).api.signInSocial({
    body: { provider: 'google', callbackURL: `${ORIGIN}${callback}` },
    headers: c.req.raw.headers,
    asResponse: true,
  });
  const data = await signIn.json<{ url?: string }>();
  if (!signIn.ok || !data.url || new URL(data.url).origin !== 'https://accounts.google.com') {
    throw new ICloudError('unavailable', 'Google account verification failed.');
  }
  const destination = new URL(data.url);
  destination.searchParams.set('prompt', 'select_account');
  const headers = new Headers({
    Location: destination.href,
    'Cache-Control': 'no-store',
    'Referrer-Policy': 'strict-origin',
  });
  for (const cookie of signIn.headers.getSetCookie()) headers.append('Set-Cookie', cookie);
  if (pairing) headers.append('Set-Cookie', pairing);
  return new Response(null, { status: 303, headers });
}

function browserTicket(c: AppContext) {
  const cookie = (c.req.header('Cookie') ?? '')
    .split(';')
    .map((part) => part.trim())
    .find((part) => part.startsWith(`${COOKIE}=`));
  return cookie?.slice(COOKIE.length + 1) ?? '';
}

async function verifyBrowserGoogle(c: AppContext) {
  try {
    const session = await createAuth(c.env, c.req.url).api.getSession({
      headers: c.req.raw.headers,
    });
    if (!session?.user.id) throw new ICloudError('invalid_pairing', 'Sign in with Google first.');
    const browser = browserTicket(c);
    const redirect = await authorizeICloudPairing(c.env, browser, session.user.id);
    return new Response(null, {
      status: 303,
      headers: {
        Location: redirect,
        'Set-Cookie': pairingCookie(browser, 600, 'Strict'),
        'Cache-Control': 'no-store',
        'Referrer-Policy': 'strict-origin',
      },
    });
  } catch (error) {
    if (error instanceof ICloudError && error.code === 'apple_sign_in_unavailable') {
      return browserPage(
        `<p>Google account verified. ${escapeHtml(error.message)} Start a new connection from the MCP to retry.</p>`,
        502,
        pairingCookie('', 0)
      );
    }
    return browserPage(
      '<p>Use the same Google account as your connected Calorie MCP. Start a new connection.</p>',
      403,
      pairingCookie('', 0)
    );
  }
}

function escapeHtml(value: string) {
  return value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
}

function appleCallback(c: AppContext) {
  const token = c.req.query('ckWebAuthToken') ?? '';
  if (!token || token.length > 8192)
    return browserPage('<p>Apple sign-in did not finish. Start a new connection.</p>', 400);
  // Apple uses a fixed callback URL. Never attach a credential from a GET URL
  // to a user's pairing: the user must submit the same-origin verification form.
  return browserPage(
    `<p>Apple returned an authorization. Continue only if you just signed in to the Apple Account you use with Calorie.</p><form method="post" action="/api/icloud/connect/apple"><input type="hidden" name="token" value="${escapeHtml(token)}"><button type="submit">Review Apple Account</button></form>`
  );
}

async function browserUserId(c: AppContext) {
  const session = await createAuth(c.env, c.req.url).api.getSession({ headers: c.req.raw.headers });
  if (!session?.user.id)
    throw new ICloudError('invalid_pairing', 'Verify your Google account first.');
  return session.user.id;
}

async function reviewApplePairing(c: AppContext) {
  if (c.req.header('Origin') !== ORIGIN)
    return browserPage('<p>Open the connection link from Calorie MCP.</p>', 403);
  try {
    const form = await c.req.parseBody();
    const token = typeof form.token === 'string' ? form.token : '';
    const account = await stageICloudPairing(
      c.env,
      browserTicket(c),
      token,
      await browserUserId(c)
    );
    const identity = account.displayName
      ? escapeHtml(account.displayName)
      : 'The Apple Account selected during sign-in';
    return browserPage(
      `<p><strong>${identity}</strong> (iCloud identifier ending ${escapeHtml(account.ownerHint)})</p><p>The display name is set on the Apple Account. Confirm only if you personally completed Apple sign-in from your Calorie connection link and this is your intended iCloud account. If someone sent you an Apple callback link, start a new connection.</p><form method="post" action="/api/icloud/connect/confirm"><input type="hidden" name="confirmation" value="${escapeHtml(account.confirmation)}"><button type="submit">Confirm this Apple Account</button></form>`
    );
  } catch {
    return browserPage(
      '<p>Could not verify this Apple Account. If a confirmation page already opened, return to it. Otherwise start a new connection from the MCP.</p>',
      400
    );
  }
}

async function finishBrowserPairing(c: AppContext) {
  if (c.req.header('Origin') !== ORIGIN)
    return browserPage('<p>Open the connection link from Calorie MCP.</p>', 403);
  try {
    const form = await c.req.parseBody();
    const confirmation = typeof form.confirmation === 'string' ? form.confirmation : '';
    await finishICloudPairing(c.env, browserTicket(c), confirmation, await browserUserId(c));
    return new Response(null, {
      status: 303,
      headers: {
        Location: `${ORIGIN}/api/icloud/connect/done`,
        'Set-Cookie': pairingCookie('', 0),
        'Cache-Control': 'no-store',
        'Referrer-Policy': 'strict-origin',
      },
    });
  } catch {
    return browserPage(
      '<p>Could not connect this Apple Account. Use your previously paired iCloud account or start a new connection.</p>',
      400,
      pairingCookie('', 0)
    );
  }
}

async function browserDisconnectPage(c: AppContext) {
  const verifyForm =
    '<form method="post" action="/api/icloud/connect/disconnect/google"><button type="submit">Verify Google account</button></form>';
  try {
    const connections = await browserICloudConnections(c.env, await browserUserId(c));
    const forms = connections
      .map(
        (subject) =>
          `<form method="post" action="/api/icloud/connect/disconnect"><input type="hidden" name="subject" value="${escapeHtml(subject)}"><p>Google identity ending ${escapeHtml(subject.slice(-6))}</p><button type="submit">Disconnect iCloud</button></form>`
      )
      .join('');
    return browserPage(
      `<p>Remove the stored Apple session and cancel pending connections for the Google account you select. Your journal stays in iCloud.</p>${forms || '<p>No active connection for this Google account.</p>'}<p>To use a different Google account, verify again.</p>${verifyForm}`,
      200,
      undefined,
      true
    );
  } catch {
    return browserPage(
      `<p>Verify your connected Google account to disconnect iCloud.</p>${verifyForm}`,
      200,
      undefined,
      true
    );
  }
}

async function browserDisconnectGoogle(c: AppContext) {
  if (c.req.header('Origin') !== ORIGIN)
    return browserPage('<p>Open the Calorie disconnect page directly.</p>', 403);
  try {
    return await googleRedirect(c, '/api/icloud/connect/disconnect');
  } catch {
    return browserPage('<p>Google verification could not start. Try again.</p>', 400);
  }
}

async function browserDisconnect(c: AppContext) {
  if (c.req.header('Origin') !== ORIGIN)
    return browserPage('<p>Open the Calorie disconnect page directly.</p>', 403);
  try {
    const form = await c.req.parseBody();
    const subject = typeof form.subject === 'string' ? form.subject : '';
    if (!subject || subject.length > 256)
      return browserPage('<p>Choose a valid connection.</p>', 400);
    await disconnectBrowserICloud(c.env, await browserUserId(c), subject);
    return browserPage('<p>iCloud was disconnected. Your journal remains in iCloud.</p>');
  } catch (error) {
    if (error instanceof ICloudError && error.code === 'busy') {
      return browserPage(
        '<p>An iCloud operation is running. Wait a moment, then <a href="/api/icloud/connect/disconnect">try disconnecting again</a>.</p>',
        409
      );
    }
    return browserPage(
      '<p>Could not disconnect this account. <a href="/api/icloud/connect/disconnect">Verify your Google account and try again.</a></p>',
      400
    );
  }
}

export function registerICloudMcpRoutes(app: App) {
  app.post('/api/icloud/mcp', bodyLimit({ maxSize: 100_000 }), mcpRequest);
  app.use('/api/icloud/connect*', async (c, next) => {
    if (new URL(c.req.url).origin !== ORIGIN) return c.text('Not found', 404);
    await next();
  });
  app.get('/api/icloud/connect', browserPairing);
  app.post('/api/icloud/connect', bodyLimit({ maxSize: 2048 }), startBrowserPairing);
  app.get('/api/icloud/connect/google', verifyBrowserGoogle);
  app.get('/api/icloud/connect/callback', appleCallback);
  app.post('/api/icloud/connect/apple', bodyLimit({ maxSize: 30_000 }), reviewApplePairing);
  app.post('/api/icloud/connect/confirm', bodyLimit({ maxSize: 2048 }), finishBrowserPairing);
  app.get('/api/icloud/connect/disconnect', browserDisconnectPage);
  app.post('/api/icloud/connect/disconnect/google', browserDisconnectGoogle);
  app.post('/api/icloud/connect/disconnect', bodyLimit({ maxSize: 2048 }), browserDisconnect);
  app.get('/api/icloud/connect/done', () =>
    browserPage('<p>Return to your Calorie MCP conversation to check your iCloud connection.</p>')
  );
}
