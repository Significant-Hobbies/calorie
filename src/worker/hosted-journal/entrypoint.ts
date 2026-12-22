import { WorkerEntrypoint } from 'cloudflare:workers';
import type { HostedPrincipal } from './contract';
import type { HostedJournalRpc } from './index';
import { HostedJournalRuntime, type HostedJournalRuntimeBindings } from './runtime';

type Input<M extends keyof HostedJournalRpc> = Parameters<HostedJournalRpc[M]>[1];

/** Private service binding only. The public HTTP entrypoint exposes no data. */
export class CalorieHostedJournalEntrypoint extends WorkerEntrypoint<HostedJournalRuntimeBindings> {
  #runtime?: HostedJournalRuntime;

  #service() {
    return (this.#runtime ??= new HostedJournalRuntime(this.env));
  }

  prepare(principal: HostedPrincipal, input: Input<'prepare'>) {
    return this.#service().prepare(principal, input);
  }
  authority(principal: HostedPrincipal) {
    return this.#service().terminal(principal, (rpc) => rpc.authority(principal));
  }
  stage(principal: HostedPrincipal, input: Input<'stage'>) {
    return this.#service().run(principal, false, (rpc) => rpc.stage(principal, input));
  }
  activate(principal: HostedPrincipal, input: Input<'activate'>) {
    return this.#service().run(principal, false, (rpc) => rpc.activate(principal, input));
  }
  nativeCommit(principal: HostedPrincipal, input: Input<'nativeCommit'>) {
    return this.#service().run(principal, false, (rpc) => rpc.nativeCommit(principal, input));
  }
  changes(principal: HostedPrincipal, input: Input<'changes'>) {
    return this.#service().run(principal, false, (rpc) => rpc.changes(principal, input));
  }
  abort(principal: HostedPrincipal, input: Input<'abort'>) {
    return this.#service().terminal(principal, (rpc) => rpc.abort(principal, input));
  }
  authorizeMcp(principal: HostedPrincipal, input: Input<'authorizeMcp'>) {
    return this.#service().run(principal, false, (rpc) => rpc.authorizeMcp(principal, input));
  }
  erase(principal: HostedPrincipal, input: Input<'erase'>) {
    return this.#service().terminal(principal, (rpc) => rpc.erase(principal, input));
  }
  revokeNative(principal: HostedPrincipal, input: Input<'revokeNative'>) {
    return this.#service().run(principal, true, (rpc) => rpc.revokeNative(principal, input));
  }
  revokeMcp(principal: HostedPrincipal, input: Input<'revokeMcp'>) {
    return this.#service().run(principal, true, (rpc) => rpc.revokeMcp(principal, input));
  }
  reauthorizeNative(principal: HostedPrincipal, input: Input<'reauthorizeNative'>) {
    return this.#service().run(principal, false, (rpc) => rpc.reauthorizeNative(principal, input));
  }
  tool(principal: HostedPrincipal, input: Input<'tool'>) {
    return this.#service().run(principal, false, (rpc) => rpc.tool(principal, input));
  }
}

export default {
  fetch() {
    return new Response(null, { status: 404, headers: { 'Cache-Control': 'no-store' } });
  },
};
