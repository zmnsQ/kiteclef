// All tabs share one rotating HttpOnly cookie. Serialize cookie-changing
// requests through the response (including Set-Cookie), not just dispatch.
let database;
function openLocks() {
  return (database ??= new Promise((resolve, reject) => {
    const req = indexedDB.open("kiteclef-session-locks", 1);
    req.onupgradeneeded = () => req.result.createObjectStore("leases");
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  }));
}

async function lease(owner, release) {
  const db = await openLocks();
  return new Promise((resolve, reject) => {
    const tx = db.transaction("leases", "readwrite");
    const table = tx.objectStore("leases");
    const read = table.get("session");
    let acquired = false;
    read.onsuccess = () => {
      const current = read.result;
      if (release) {
        if (current?.owner === owner) table.delete("session");
      } else if (!current || current.until <= Date.now()) {
        // Cookie requests time out well before a crashed tab's lease expires.
        table.put({ owner, until: Date.now() + 60000 }, "session");
        acquired = true;
      }
    };
    tx.oncomplete = () => resolve(acquired);
    tx.onabort = () => reject(tx.error);
  });
}

export async function withSessionLock(signal, run) {
  if (navigator.locks)
    return navigator.locks.request("kiteclef-session", { signal }, run);
  const owner = Array.from(crypto.getRandomValues(new Uint32Array(4))).join(
    "-",
  );
  while (!signal.aborted && !(await lease(owner, false)))
    await new Promise((resolve) => setTimeout(resolve, 100));
  try {
    if (signal.aborted) throw new DOMException("Aborted", "AbortError");
    return await run();
  } finally {
    await lease(owner, true);
  }
}

// Only record the user's sign-out decision. A reload between clicking logout
// and its network acknowledgement must never restore the old cookie session.
const signoutKey = "kiteclef-pending-signout";
let volatileSignout = null;
export function rememberSignout(forget) {
  const intent =
    (forget ? "forget" : "keep") +
    ":" +
    Array.from(crypto.getRandomValues(new Uint32Array(4))).join("-");
  try {
    localStorage.setItem(signoutKey, intent);
    volatileSignout = null;
  } catch {
    volatileSignout = intent;
  }
}
export function pendingSignout() {
  if (volatileSignout) return volatileSignout;
  try {
    return localStorage.getItem(signoutKey);
  } catch {
    return null;
  }
}
export function acknowledgeSignout(intent) {
  if (pendingSignout() !== intent) return;
  volatileSignout = null;
  try {
    localStorage.removeItem(signoutKey);
  } catch {}
}
