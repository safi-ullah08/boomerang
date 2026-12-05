// The guardian's model: Claude reads one held payment's numbers and decides whether to cancel it. It gets numbers,
// booleans and the scorer's reasons, all computed here from on-chain amounts, addresses and times. No address and no
// text from the chain is passed, so there is nothing an attacker can write that it reads.
import Anthropic from '@anthropic-ai/sdk';

export const MODEL = process.env.GUARDIAN_MODEL ?? 'claude-opus-5-5';

const SYSTEM = `You guard a crypto wallet. A spending agent (an AI with a budget) pays sellers from it. Payments to
sellers the owner has not listed are held for some hours, and you may cancel a held payment, which returns the money
to the owner. A cancelled honest payment costs the seller a retry; a missed theft loses the money. A fixed floor has
already cancelled anything over the owner's hard limits: you see only what it let through.

You get one held payment as numbers, measured against the agent's own history:
- amountZ: robust z-score of the amount against the usual amount (0 is typical, above 3 is unusual).
- amountTimesUsual: the amount divided by the usual amount.
- newReceiver: the agent has never paid this receiver before.
- paymentsLastHour, toThisReceiverLastHour: how busy the agent has been in the last hour.
- hourOfDayShare: the share of past payments made in this hour of the day.
- historySize: how many past payments the profile is built from. Small histories are less certain.
- score and reasons: a simple scorer's view, from 0 (usual) to 1.

A new receiver alone is normal for a shopping agent. Look for combinations that point to a stolen agent key: a large
jump in amount, bursts, unusual hours, especially together with a new receiver. Decide, and give a one-sentence reason
citing the numbers.`;

const FORMAT = {
  type: 'json_schema',
  schema: {
    type: 'object',
    properties: { cancel: { type: 'boolean' }, reason: { type: 'string' } },
    required: ['cancel', 'reason'],
    additionalProperties: false,
  },
};

let client;

/**
 * Claude's decision for one payment, or null when there is no model to ask (no credentials) or it gave no usable
 * answer: then the score decides.
 * @param {ReturnType<import('./guardian.js').features>} f
 * @param {ReturnType<import('./guardian.js').score>} s
 */
export async function ask(f, s) {
  if (!process.env.ANTHROPIC_API_KEY && !process.env.ANTHROPIC_AUTH_TOKEN) return null;
  client ??= new Anthropic();
  try {
    const res = await client.beta.messages.create({
      model: MODEL,
      max_tokens: 2000,
      betas: ['server-side-fallback-2026-07-01'],
      fallbacks: 'default',
      output_config: { effort: 'low', format: FORMAT }, // a short classification: low effort is enough
      system: SYSTEM,
      messages: [{ role: 'user', content: JSON.stringify({ ...f, score: s.score, reasons: s.reasons }) }],
    });
    if (res.stop_reason === 'refusal') return null;
    const text = res.content.find((b) => b.type === 'text')?.text;
    const out = text && JSON.parse(text);
    return typeof out?.cancel === 'boolean' && typeof out?.reason === 'string' ? { ...out, model: res.model } : null;
  } catch (e) {
    console.error('model unavailable, the score decides:', e.message);
    return null;
  }
}
