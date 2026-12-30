// Stand-in for the Workers-only "cloudflare:sockets" module (aliased in vitest.config.ts).
// Tests plug in a connector, usually FakeImapServer.connect from imap-server.ts.

export type Connector = (address: { hostname: string; port: number } | string, options?: unknown) => unknown;

let impl: Connector | null = null;
export const connectCalls: { address: unknown; options: unknown }[] = [];

export function setConnector(fn: Connector | null): void {
  impl = fn;
  connectCalls.length = 0;
}

export function connect(address: { hostname: string; port: number } | string, options?: unknown) {
  connectCalls.push({ address, options });
  if (!impl) throw new Error("no fake connector set");
  return impl(address, options);
}
