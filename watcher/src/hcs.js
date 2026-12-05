// Writes each guardian decision to a Hedera Consensus Service topic: an ordered, public, timestamped audit trail
// anyone can read from the mirror node. Off unless HCS_TOPIC and HEDERA_KEY are set.
//
//   HEDERA_KEY=0x... node src/hcs.js create   # makes a topic and prints its id
import { Client, PrivateKey, TopicCreateTransaction, TopicMessageSubmitTransaction } from '@hashgraph/sdk';
import { privateKeyToAccount } from 'viem/accounts';

const MIRROR = process.env.HEDERA_MIRROR ?? 'https://testnet.mirrornode.hedera.com';
let client;

/** A testnet client paying from the account that the ECDSA key's EVM address belongs to. */
async function connect() {
  const hex = process.env.HEDERA_KEY;
  const address = privateKeyToAccount(hex).address;
  const res = await fetch(`${MIRROR}/api/v1/accounts/${address}`);
  if (!res.ok) throw new Error(`no Hedera account for ${address}: fund it from the testnet faucet first`);
  const { account } = await res.json();
  return Client.forTestnet().setOperator(account, PrivateKey.fromStringECDSA(hex.replace(/^0x/, '')));
}

const big = (_, v) => (typeof v === 'bigint' ? v.toString() : v);

/** Submits one decision; returns the HCS sequence number, or null when HCS is off or the submit failed. */
export async function record(entry) {
  if (!process.env.HCS_TOPIC || !process.env.HEDERA_KEY) return null;
  try {
    client ??= await connect();
    const message = JSON.stringify(entry, big);
    const tx = await new TopicMessageSubmitTransaction({ topicId: process.env.HCS_TOPIC, message }).execute(client);
    const receipt = await tx.getReceipt(client);
    return { topic: process.env.HCS_TOPIC, sequence: receipt.topicSequenceNumber.toString(), tx: tx.transactionId.toString() };
  } catch (e) {
    console.error('HCS submit failed:', e.message);
    return null;
  }
}

if (process.argv[2] === 'create') {
  client = await connect();
  const tx = await new TopicCreateTransaction().setTopicMemo('Boomerang guardian decisions').execute(client);
  console.log((await tx.getReceipt(client)).topicId.toString());
  process.exit(0);
}
