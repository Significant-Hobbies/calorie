import { z } from 'zod';
import type { AuthBindings } from '../../server/auth';
import { verifyCalorieAuth0Grant } from '../../server/auth0-mcp';
import { ICloudError } from '../../server/icloud-client';
import {
  type ChangesInput,
  HostedJournalError,
  type HostedPrincipal,
  type ManifestInput,
  type NativeCommitInput,
  type StageInput,
} from './contract';
import type { JournalCipher } from './crypto';
import { type AuthorizeMcpInput, type EraseInput, NativeHostedJournal } from './native';
import { HostedStore } from './store';
import { HostedJournalTools } from './tools';

const safeMessages: Record<string, string> = {
  invalid_input: 'Check the record schema and required inputs.',
  invalid_record: 'The native journal record is invalid.',
  not_found: 'The requested journal record or authority was not found.',
  conflict: 'The journal changed or the request ID was reused. Read the latest version.',
  insufficient_scope: 'Authorize the required Calorie journal access.',
  account_mismatch: 'Verify the linked Calorie account.',
  consent_changed: 'Hosted journal access is unavailable or was revoked.',
  too_many_records: 'The journal exceeds the supported scan or record limit.',
  unavailable: 'The hosted journal is unavailable.',
  execution_unconfirmed: 'The commit could not be confirmed. Retry the exact same request.',
};

function safeError(error: unknown, uncertain: boolean) {
  const code =
    error instanceof HostedJournalError || error instanceof ICloudError
      ? error.code
      : error instanceof z.ZodError || error instanceof SyntaxError
        ? 'invalid_input'
        : uncertain
          ? 'execution_unconfirmed'
          : 'unavailable';
  return Object.hasOwn(safeMessages, code)
    ? { code, message: safeMessages[code] }
    : { code: 'unavailable', message: safeMessages.unavailable };
}

async function result<T>(action: () => Promise<T>, uncertain = false) {
  try {
    return { ok: true as const, data: await action() };
  } catch (error) {
    return { ok: false as const, error: safeError(error, uncertain) };
  }
}

const principalSchema = z.strictObject({
  issuer: z.string(),
  subject: z.string(),
  appleOwnerFingerprint: z.string(),
});
const delegatedSchema = z.strictObject({
  authorization: z.string().max(16_384),
  epoch: z.uuid(),
  consentRevision: z.number().int().positive().safe(),
});
const toolSchema = delegatedSchema.extend({ tool: z.string().min(1).max(100), args: z.unknown() });

type NativeGrant = { epoch: string; nativeRevision: number };
type DelegatedGrant = { authorization: string; epoch: string; consentRevision: number };
type AuthEnvironment = Pick<AuthBindings, 'AUTH0_ISSUER' | 'AUTH0_MCP_AUDIENCE'>;

/** Dedicated private service implementation. Synthetic only in PR1; no HTTP route or binding registration.
 * Native callers must be authenticated by the pinned-owner challenge/consent boundary before using this service.
 * MCP calls independently verify the original Auth0 bearer and exact Google subject. */
export class HostedJournalRpc {
  private readonly native: NativeHostedJournal;
  private readonly tools: HostedJournalTools;

  constructor(
    db: D1Database,
    cipher: JournalCipher,
    private readonly auth: AuthEnvironment,
    private readonly testKeys?: Parameters<typeof verifyCalorieAuth0Grant>[2]
  ) {
    const store = new HostedStore(db, cipher);
    this.native = new NativeHostedJournal(store);
    this.tools = new HostedJournalTools(store);
  }

  private verifiedNative(principal: HostedPrincipal) {
    principalSchema.parse(principal);
    if (principal.issuer !== this.auth.AUTH0_ISSUER)
      throw new HostedJournalError('account_mismatch', 'The linked issuer is not authorized.');
    return principal;
  }

  private async scopes(principal: HostedPrincipal, authorization: string) {
    this.verifiedNative(principal);
    const token = /^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/u.exec(
      authorization
    )?.[1];
    const grant = token && (await verifyCalorieAuth0Grant(token, this.auth, this.testKeys));
    if (
      !grant ||
      !grant.delegatedRead ||
      principal.issuer !== this.auth.AUTH0_ISSUER ||
      `google-oauth2|${grant.googleId}` !== principal.subject
    )
      throw new HostedJournalError(
        'insufficient_scope',
        'Verify the linked Calorie account and scope.'
      );
    return grant.delegatedWrite ? ['calorie.read', 'calorie.write'] : ['calorie.read'];
  }

  prepare(principal: HostedPrincipal, input: { migrationId: string }) {
    return result(() => this.native.prepare(this.verifiedNative(principal), input), true);
  }
  authority(principal: HostedPrincipal) {
    return result(() => this.native.authority(this.verifiedNative(principal)));
  }
  stage(principal: HostedPrincipal, input: StageInput & { nativeRevision: number }) {
    return result(() => this.native.stage(this.verifiedNative(principal), input), true);
  }
  activate(principal: HostedPrincipal, input: ManifestInput & { nativeRevision: number }) {
    return result(() => this.native.activate(this.verifiedNative(principal), input), true);
  }
  nativeCommit(principal: HostedPrincipal, input: NativeCommitInput & { nativeRevision: number }) {
    return result(() => this.native.nativeCommit(this.verifiedNative(principal), input), true);
  }
  changes(principal: HostedPrincipal, input: ChangesInput & { nativeRevision: number }) {
    return result(() => this.native.changes(this.verifiedNative(principal), input));
  }
  abort(principal: HostedPrincipal, input: NativeGrant) {
    return result(() => this.native.abort(this.verifiedNative(principal), input), true);
  }
  authorizeMcp(principal: HostedPrincipal, input: AuthorizeMcpInput) {
    return result(() => this.native.authorizeMcp(this.verifiedNative(principal), input), true);
  }
  erase(principal: HostedPrincipal, input: EraseInput) {
    return result(() => this.native.erase(this.verifiedNative(principal), input), true);
  }
  revokeNative(principal: HostedPrincipal, input: NativeGrant) {
    return result(() => this.native.revokeNative(this.verifiedNative(principal), input), true);
  }
  reauthorizeNative(
    principal: HostedPrincipal,
    input: { epoch: string; expectedNativeRevision: number; recoveryId: string }
  ) {
    return result(() => this.native.reauthorizeNative(this.verifiedNative(principal), input), true);
  }

  async tool(principal: HostedPrincipal, input: DelegatedGrant & { tool: string; args: unknown }) {
    try {
      const { authorization, ...request } = toolSchema.parse(input);
      const scopes = await this.scopes(principal, authorization);
      const response = await this.tools.tool(principal, { ...request, scopes });
      return { ok: true as const, ...response };
    } catch (error) {
      const uncertain = [
        'create_journal_record',
        'update_journal_record',
        'delete_journal_record',
        'log_saved_food',
        'set_daily_context',
        'save_workout',
        'delete_workout',
        'confirm_report_import',
        'delete_report',
        'set_routine_check_in',
      ].includes(input?.tool ?? '');
      const safe = safeError(error, uncertain);
      return {
        ok: false as const,
        state:
          safe.code === 'execution_unconfirmed'
            ? ('indeterminate' as const)
            : ('rejected' as const),
        error: safe,
      };
    }
  }

  revokeMcp(principal: HostedPrincipal, input: DelegatedGrant) {
    return result(async () => {
      const { authorization, ...request } = delegatedSchema.parse(input);
      return this.tools.revokeMcp(principal, {
        ...request,
        scopes: await this.scopes(principal, authorization),
      });
    }, true);
  }
}
