// The watcher's rule, with no I/O, so it can be tested on its own.

/** The fixed rule, as it is logged. */
export const RULE = 'held payment to an address not on the owner\'s trusted list';

/**
 * The only calls the watcher ever sends (invariant 19). Each one sends money back to its owner, or leaves an unwrap's
 * tokens settled where they were. The contracts enforce this too: a watcher key cannot call anything else.
 */
export const CALLS = ['cancel', 'cancelTo', 'cancelUnwrap'];

/**
 * The held payments the rule flags: still in hold, to a receiver the owner does not trust.
 * @param {{id: bigint, token: string, sender: string, receiver: string, endsAt: bigint, trusted: boolean, held: boolean}[]} payments
 * @param {bigint} now Seconds, from the latest block.
 */
export function flag(payments, now) {
  return payments.filter((p) => p.held && !p.trusted && p.endsAt > now);
}

/**
 * Turns flagged payments into cancels. When `batchAt` or more go from one owner to one receiver in the same token,
 * a single `cancelTo` covers all of them. That is safe because the rule is per receiver: every held payment to that
 * receiver breaks it.
 */
export function plan(flagged, batchAt) {
  const groups = new Map();
  for (const p of flagged) {
    const key = `${p.token}|${p.sender}|${p.receiver}`.toLowerCase();
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(p);
  }
  const actions = [];
  for (const ps of groups.values()) {
    const { token, sender, receiver } = ps[0];
    const ids = ps.map((p) => p.id);
    if (ps.length >= batchAt) {
      actions.push({ call: 'cancelTo', token, args: [sender, receiver], ids, receiver });
    } else {
      for (const p of ps) actions.push({ call: 'cancel', token, args: [p.id], ids: [p.id], receiver });
    }
  }
  return actions;
}

/**
 * A pending unwrap is cancelled unless the owner told this watcher to expect it. The watcher cannot tell a stolen
 * passkey from the owner, so the owner allows unwraps before making one.
 * @param {{token: string, account: string, pending: boolean}} u
 * @param {Set<string>} allowed Lower-case owner addresses that may unwrap.
 */
export function unwrapAction(u, allowed) {
  if (!u.pending || allowed.has(u.account.toLowerCase())) return null;
  return { call: 'cancelUnwrap', token: u.token, args: [u.account], ids: [], receiver: null };
}
