// The guardian agent's judgement, with no I/O, so it can be tested on its own. It sees numbers and addresses only:
// amounts, receivers and times taken from on-chain events. Nothing an attacker can write as text reaches it.
//
// Three layers, strictest first:
// 1. The floor: fixed limits the owner sets. A payment over them is cancelled whatever the agent thinks.
// 2. The scorer: how far a payment sits from the spending agent's usual behaviour, as a number from 0 to 1.
// 3. The model: Claude reads the same numbers and the score and decides. Without a model the score decides.
// The agent decides only what the floor lets through, so a fooled agent cannot let past what the floor stops.

const HOUR = 3600;

/** Median of a sorted copy. */
const median = (xs) => {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};

/**
 * What the spending agent normally does, from its past payments in one token.
 * @param {{receiver: string, amount: number, time: number}[]} history Amounts in whole tokens, times in seconds.
 */
export function profile(history) {
  const amounts = history.map((p) => p.amount);
  const med = median(amounts);
  const mad = median(amounts.map((a) => Math.abs(a - med)));
  const hours = new Array(24).fill(0);
  for (const p of history) hours[new Date(p.time * 1000).getUTCHours()]++;
  return { n: history.length, median: med, mad, receivers: new Set(history.map((p) => p.receiver.toLowerCase())), hours };
}

/**
 * The numbers the scorer and the model see for one payment.
 * @param {{receiver: string, amount: number, time: number}} p
 * @param {ReturnType<typeof profile>} prof
 * @param {{receiver: string, amount: number, time: number}[]} recent The owner's payments in the hour before `p`.
 */
export function features(p, prof, recent) {
  // A robust z-score: how many typical deviations from the usual amount. The floor of 5% of the median keeps a
  // history of identical amounts from making every small difference look extreme.
  const spread = Math.max(1.4826 * prof.mad, 0.05 * prof.median, 1e-9);
  const hourShare = prof.n ? prof.hours[new Date(p.time * 1000).getUTCHours()] / prof.n : 0;
  const toSame = recent.filter((r) => r.receiver.toLowerCase() === p.receiver.toLowerCase());
  return {
    amount: p.amount,
    usualAmount: prof.median,
    amountZ: Number(((p.amount - prof.median) / spread).toFixed(2)),
    amountTimesUsual: prof.median ? Number((p.amount / prof.median).toFixed(2)) : null,
    newReceiver: !prof.receivers.has(p.receiver.toLowerCase()),
    paymentsLastHour: recent.length,
    toThisReceiverLastHour: toSame.length,
    hourOfDayShare: Number(hourShare.toFixed(3)),
    historySize: prof.n,
  };
}

/** How abnormal a payment looks, from 0 (usual) to 1, with the reasons that added to it. */
export function score(f) {
  const parts = [];
  if (f.amountZ > 3) parts.push([Math.min(0.5, 0.1 * f.amountZ), `amount ${f.amountTimesUsual}x the usual`]);
  if (f.newReceiver) parts.push([0.25, 'receiver never paid before']);
  if (f.paymentsLastHour >= 3) parts.push([0.2, `${f.paymentsLastHour} payments in the last hour`]);
  if (f.historySize >= 10 && f.hourOfDayShare < 0.02) parts.push([0.1, 'an hour of day the agent rarely pays']);
  const total = Math.min(1, parts.reduce((s, [w]) => s + w, 0));
  return { score: Number(total.toFixed(2)), reasons: parts.map(([, r]) => r) };
}

/**
 * The floor: limits that cancel whatever the agent decides.
 * @param {{maxAmount: number, maxToNewReceiverPerHour: number}} limits
 */
export function floor(f, limits) {
  if (f.amount > limits.maxAmount) return `over the owner's cap of ${limits.maxAmount}`;
  if (f.newReceiver && f.toThisReceiverLastHour + 1 > limits.maxToNewReceiverPerHour) {
    return `more than ${limits.maxToNewReceiverPerHour} payments to a new receiver in an hour`;
  }
  return null;
}

/**
 * The decision for one held payment. `model` is the model's answer, or null when there is none (no key, an error,
 * a refusal): then the score decides against `threshold`.
 * @returns {{action: 'cancel' | 'allow', by: 'floor' | 'model' | 'score', reason: string}}
 */
export function decide(f, limits, threshold, model) {
  const hit = floor(f, limits);
  if (hit) return { action: 'cancel', by: 'floor', reason: hit };
  const s = score(f);
  if (model) return { action: model.cancel ? 'cancel' : 'allow', by: 'model', reason: model.reason };
  const why = s.reasons.length ? s.reasons.join('; ') : 'fits the usual pattern';
  return { action: s.score >= threshold ? 'cancel' : 'allow', by: 'score', reason: `score ${s.score}: ${why}` };
}

/**
 * A short synthetic history to warm the profile before there is real history: payments of about `usual` to a few
 * regular receivers during working hours, spread over the last week.
 * @param {string[]} receivers
 * @param {number} now Seconds.
 * @param {number} usual The usual amount, in whole tokens.
 */
export function warmup(receivers, now, usual, n = 30) {
  const out = [];
  for (let i = 0; i < n; i++) {
    const day = Math.floor((i * 7) / n);
    const hour = 9 + ((i * 5) % 9); // 09:00 to 17:00 UTC
    const t = Math.floor(now / 86400 - 7 + day) * 86400 + hour * HOUR;
    out.push({ receiver: receivers[i % receivers.length], amount: usual * (0.7 + ((i * 7) % 5) * 0.15), time: t });
  }
  return out;
}
