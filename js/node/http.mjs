// WasmHost's downloads on Node: one request of protocol "wasm-fetch 1" performed with `fetch`,
// the body streamed to or from files of the host.
import fs from 'node:fs';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { curlCode } from '../common/fetch.mjs';

// A request's timeout in milliseconds: the whole number that Julia's side made its seconds from
// (as libcurl gets them; 0 is none, Infinity too)
// (Rounded: a thousand times the seconds is not always that whole number, 8.124 * 1000, and
// `AbortSignal.timeout` refuses a fraction. An adapter from before this rounding fails such a
// request of a module built with this version: the adapter goes with the module.)
export const timeoutMs = (req) => Math.round(req.timeout * 1000);

// Perform one request (`req` of parseRequest, with `outputHost`/`inputHost` mapped): the result
// for formatResult.
export async function perform(req, { fetchImpl = globalThis.fetch } = {}) {
  try {
    const init = { method: req.method, headers: req.headers, redirect: 'follow' };
    // (beyond a timer's range, 2^31 - 1 ms, there is no timeout either: a timer would fire after
    // 1 ms instead)
    const ms = timeoutMs(req);
    if (ms > 0 && ms <= 0x7fffffff) init.signal = AbortSignal.timeout(ms);
    if (req.inputHost) { init.body = fs.readFileSync(req.inputHost); }
    const r = await fetchImpl(req.url, init);
    if (req.outputHost && r.body) {
      // (not `fs.createWriteStream(path)`, which in Bun makes a regular file of `name/`)
      const out = (await fs.promises.open(req.outputHost, 'w')).createWriteStream();
      await pipeline(Readable.fromWeb(r.body), out);
    } else if (req.outputHost) {
      fs.writeFileSync(req.outputHost, new Uint8Array());
    } else if (r.body) {
      await r.body.cancel();
    }
    // (fetch joins repeated headers with ", "; set-cookie kept apart, as libcurl gives them)
    const headers = [];
    for (const [k, v] of r.headers) if (k !== 'set-cookie') headers.push([k, v]);
    for (const c of r.headers.getSetCookie?.() ?? []) headers.push(['set-cookie', c]);
    // (fetch has no HTTP version: libcurl's status line for an HTTP/1.1 response)
    return { code: 0, message: '', url: r.url, status: r.status,
             statusLine: `HTTP/1.1 ${r.status}${r.statusText ? ' ' + r.statusText : ''}`, headers };
  } catch (err) {
    const msg = err?.cause?.message ? `${err.message}: ${err.cause.message}` : String(err?.message ?? err);
    return { code: curlCode(err), message: msg, url: req.url, status: 0, statusLine: '', headers: [] };
  }
}

// The host paths of a request's files (`map` of makeMapper): `outputHost`, `inputHost`. Before
// the request is sent, and so one whose path can't be mapped is not sent: as Downloads natively,
// which opens its output before libcurl gets the request. (An output that maps and then can't be
// opened, a directory, fails in `perform`, after the request.) Throws: a path outside the preopens
// refuses the request; any other error is the file's, and carries the request's `url`.
export function mapFiles(req, map) {
  const file = (g) => {
    try { return g ? map.toHost(g) : ''; } catch (err) { throw err?.outside ? err : Object.assign(err, { url: req.url }); }
  };
  req.outputHost = file(req.output);
  req.inputHost = file(req.input);
}

// The result of a request that failed before it was sent. With a `url` (a file inside the
// preopens that the file system refuses, e.g. under a regular file) as `perform`'s when it
// can't open the file; else a refused request: code 2, no URL.
export function failed(err) {
  const message = String(err?.message ?? err);
  return err?.url === undefined ? { code: 2, message, url: '', status: 0, headers: [] }
                                : { code: curlCode(err), message, url: err.url, status: 0, statusLine: '', headers: [] };
}
