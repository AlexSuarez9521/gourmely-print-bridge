// Check a Tauri signature with the public key that is inside the program.
// The same check that the shop's computer makes, before anything is published.
import { createHash, createPublicKey, verify as verifySignature } from 'node:crypto';

const lines = text => Buffer.from(text.trim(), 'base64').toString('utf8').trim().split(/\r?\n/);
const need = (ok, why) => { if (!ok) throw new Error(why); };

// The name of a key, written as minisign writes it.
export const keyId = publicKey =>
  Buffer.from(Buffer.from(lines(publicKey)[1], 'base64').subarray(2, 10)).reverse().toString('hex').toUpperCase();

export function verify(bytes, signature, publicKey) {
  const key = Buffer.from(lines(publicKey)[1] ?? '', 'base64');
  need(key.length === 42 && key.subarray(0, 2).toString() === 'Ed', 'invalid public key');
  const text = lines(signature);
  const packed = Buffer.from(text[1] ?? '', 'base64');
  const trusted = text[2]?.match(/^trusted comment: (.*)$/)?.[1];
  const whole = Buffer.from(text[3] ?? '', 'base64');
  need(text.length === 4 && packed.length === 74 && whole.length === 64 && trusted !== undefined, 'invalid signature');
  need(packed.subarray(0, 2).toString() === 'ED', 'only prehashed signatures');
  need(packed.subarray(2, 10).equals(key.subarray(2, 10)), 'signed with another key');
  const pub = createPublicKey({
    key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), key.subarray(10)]), format: 'der', type: 'spki',
  });
  const mark = packed.subarray(10);
  need(verifySignature(null, createHash('blake2b512').update(bytes).digest(), pub, mark), 'the signature does not match');
  need(verifySignature(null, Buffer.concat([mark, Buffer.from(trusted)]), pub, whole), 'the comment does not match');
}
