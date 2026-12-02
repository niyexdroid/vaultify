// Browser extension bridge: everything the extension knows about talking to
// Vaultify. It holds no vault, no key and no crypto: it asks the native
// messaging host about one domain and gets back one answer. See
// EXTENSION-SECURITY.md.

/// Must match the native messaging manifest the installer writes and the
/// registry keys under NativeMessagingHosts.
export const hostName = 'app.vaultify.host';

/// Protocol version from lib/core/extension/bridge_protocol.dart. Both sides
/// refuse a frame carrying anything else.
export const bridgeVersion = 1;

export type BridgeReply = {
  v?: number;
  ok?: boolean;
  error?: string;
  username?: string;
  password?: string;
  code?: string;
  secondsLeft?: number;
  copied?: boolean;
};

/// Browser extension bridge: the ops the app answers. The two copy ops send
/// no secret back — the app puts the value on the clipboard itself, through
/// its own clearing timer, so the extension never touches it.
export type BridgeOp = 'lookup' | 'totp' | 'copy_password' | 'copy_code';

// Browser extension bridge: multi-part public suffixes.
// shortcut: a short list instead of the full Public Suffix List, so a site
// under a rarer multi-part suffix reduces to one label too few and finds no
// entry; embed the generated list when the extension ships to a store.
const multiPartSuffixes = new Set([
  'co.uk', 'org.uk', 'me.uk', 'ac.uk', 'gov.uk', 'co.jp', 'or.jp', 'ne.jp',
  'com.au', 'net.au', 'org.au', 'co.nz', 'com.br', 'com.mx', 'com.ar',
  'co.in', 'com.cn', 'com.tr', 'co.za', 'com.sg', 'com.hk', 'com.ng',
  'co.ke', 'com.gh', 'com.tw', 'co.kr', 'com.pl', 'com.ua', 'co.il',
]);

/// Browser extension bridge: the registrable domain of a page URL, which is
/// the only thing about the user's browsing that ever leaves the browser —
/// no path, no query, no full URL. Returns null for anything that is not an
/// ordinary http(s) page (new tab, extension page, file, IP address).
export function registrableDomain(url: string): string | null {
  let host: string;
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') {
      return null;
    }
    host = parsed.hostname.toLowerCase();
  } catch {
    return null;
  }
  // An IP address has no registrable domain and no entry can match it.
  if (/^[0-9.]+$/.test(host) || host.includes(':')) return null;
  const labels = host.split('.');
  if (labels.length < 2) return null;
  const lastTwo = labels.slice(-2).join('.');
  const keep = multiPartSuffixes.has(lastTwo) ? 3 : 2;
  if (labels.length < keep) return null;
  return labels.slice(-keep).join('.');
}

/// Browser extension bridge: one request, one reply. Chrome spawns the host
/// per message and does the length prefixing, so there is no connection to
/// keep and nothing cached between asks.
export async function ask(op: BridgeOp, domain: string): Promise<BridgeReply> {
  let reply: unknown;
  try {
    reply = await chrome.runtime.sendNativeMessage(hostName, {
      v: bridgeVersion,
      op,
      domain,
    });
  } catch {
    // Host missing (Vaultify not installed) or it died before replying.
    return { ok: false, error: 'not_installed' };
  }
  if (!reply || typeof reply !== 'object') {
    return { ok: false, error: 'bad_reply' };
  }
  const message = reply as BridgeReply;
  if (message.v !== bridgeVersion) return { ok: false, error: 'bad_reply' };
  return message;
}

/// Browser extension bridge: what the user is told. "No match" covers both
/// "no entry for that site" and "you declined", deliberately, because the
/// extension is not allowed to tell those apart.
export function errorText(error: string | undefined): string {
  switch (error) {
    case 'locked':
      return 'Vaultify is locked — unlock it to continue.';
    case 'unavailable':
      return 'Vaultify is not running.';
    case 'not_installed':
      return 'Vaultify is not installed, or its browser connection is missing.';
    case 'no_match':
      return 'No entry for this site, or the request was declined.';
    case 'busy':
      return 'Vaultify is busy. Try again in a moment.';
    default:
      return 'Vaultify could not answer that request.';
  }
}
