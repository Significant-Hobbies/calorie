import { Hono } from 'hono';
import {
  endpointHealthMiddleware,
  isolateColdMiddleware,
  stageTimingMiddleware,
} from './worker/endpoint-health';
import { handleAgentEdge } from './agent-edge.mjs';
import { advertisePublic } from './public-readability.mjs';
import { registerAccountRoutes } from './worker/account';
import { registerAuthRoutes, registerSessionMiddleware } from './worker/auth';
import { SECURITY_HEADERS } from './worker/http';
import { registerICloudMcpRoutes } from './worker/icloud-mcp';
import { registerJournalRoutes } from './worker/journal';
import { registerMcpRoutes } from './worker/mcp';
import { registerPersonalPlatformRoutes } from './worker/personal-platform';
import { registerReadRoutes } from './worker/reads';
import type { AppBindings, AppVariables } from './worker/types';

const app = new Hono<{ Bindings: AppBindings; Variables: AppVariables }>();

app.use('*', isolateColdMiddleware);

app.use('*', async (c, next) => {
  const agentResponse = await handleAgentEdge(c.req.raw, c.env);
  if (agentResponse) return agentResponse;
  await next();
  c.res = await advertisePublic(c.req.raw, c.res, c.env?.ASSETS);
});

for (const retiredPath of ['/app', '/app/', '/app/*']) {
  app.get(retiredPath, (c) => c.redirect('/', 308));
}

app.use('*', async (c, next) => {
  await next();
  const path = new URL(c.req.url).pathname;
  if (!path.startsWith('/api/') && !path.startsWith('/v1/')) return;
  for (const [name, value] of Object.entries(SECURITY_HEADERS)) c.header(name, value);
  // The Apple callback contains a short-lived credential in its query string.
  // Send only the origin in referrers while preserving the Origin header on form POSTs.
  if (path === '/api/icloud/connect' || path.startsWith('/api/icloud/connect/')) {
    c.header('Referrer-Policy', 'strict-origin');
  }
  // Read-only GETs set their own Cache-Control via conditionalJson; everything
  // else stays no-store.
  if (!c.res.headers.has('Cache-Control')) c.header('Cache-Control', 'no-store');
});

// Optional aggregate service metrics only; the official adapter reads Hono's
// matched route template and never receives concrete path or query values.
app.use('/api/*', endpointHealthMiddleware);
app.use('/api/*', stageTimingMiddleware);
app.use('/v1/personal/*', endpointHealthMiddleware);
app.use('/v1/personal/*', stageTimingMiddleware);

registerAuthRoutes(app);
registerSessionMiddleware(app);
registerAccountRoutes(app);
registerJournalRoutes(app);
registerReadRoutes(app);
registerMcpRoutes(app);
registerICloudMcpRoutes(app);
registerPersonalPlatformRoutes(app);

app.notFound((c) => {
  const path = new URL(c.req.url).pathname;
  if (path.startsWith('/api/')) {
    return c.json(
      { error: { code: 'not_found', message: `Unknown API path: ${path}`, path } },
      404
    );
  }
  // For non-API paths, fall through to static assets so the landing page,
  // marketing pages, and other static files are served correctly.
  return c.env.ASSETS.fetch(c.req.raw);
});

app.onError((error, c) => {
  console.error(
    JSON.stringify({
      event: 'request_failed',
      path: new URL(c.req.url).pathname,
      message: error instanceof Error ? error.message : String(error),
    })
  );
  return c.json(
    { code: 'SERVER_ERROR', message: 'Calorie could not finish that request. Try again.' },
    500
  );
});

export default app;
