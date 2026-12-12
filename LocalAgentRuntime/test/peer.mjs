import { randomBytes } from 'node:crypto';
import { CipherSuite, KDF_HKDF_SHA256, AEAD_AES_256_GCM } from 'hpke';
import { KEM_DHKEM_X25519_HKDF_SHA256 } from '@panva/hpke-noble';
import { HPKE_REQUEST_INFO, EXPORT_LABEL, EXPORT_LENGTH, deriveResponseKeys, encryptChunk } from 'ehbp';
import { KEY_X25519_HPKE_V1_FORMAT } from '@tinfoilsh/verifier';
import { RouterHTTPClient } from 'tinfoil';
import { createRouterHTTPClient } from '../node_modules/tinfoil/dist/router-client.js';

// This test-only peer and verifier are never staged in the app.
const suite = new CipherSuite(KEM_DHKEM_X25519_HKDF_SHA256, KDF_HKDF_SHA256, AEAD_AES_256_GCM);
const pair = await suite.DeriveKeyPair(new Uint8Array(32));
const publicKey = Buffer.from(await suite.SerializePublicKey(pair.publicKey)).toString('hex');

export function useLocalVerifier(mock) {
  const verifier = {
    checkPinVerifiability() {},
    verifyV3At() {
      return { clone() { return this; }, withHost() { return this; }, verifiedFacts: {
        hpkePublicKey: publicKey, hpkePublicKeyFormat: KEY_X25519_HPKE_V1_FORMAT,
        tlsPublicKeyFP: publicKey, cryptoMaterial: [], freshnessExpiresAt: new Date(Date.now() + 60000),
      } };
    },
  };
  mock.method(RouterHTTPClient, 'create', options => createRouterHTTPClient(options, { verifier }));
}

export async function exchange(key, wire, answer, corrupt = false) {
  const enc = Buffer.from(key, 'hex');
  const ctx = await suite.SetupRecipient(pair, enc, { info: Buffer.from(HPKE_REQUEST_INFO) });
  const clear = await ctx.Open(wire.subarray(4, 4 + wire.readUInt32BE()));
  const nonce = randomBytes(32);
  const secret = await ctx.Export(Buffer.from(EXPORT_LABEL), EXPORT_LENGTH);
  const keys = await deriveResponseKeys(secret, enc, nonce);
  const chunks = [];
  for (const [i, part] of [answer.slice(0, 9), answer.slice(9), ''].entries()) {
    const sealed = Buffer.from(await encryptChunk(keys, i, Buffer.from(part)));
    if (corrupt) sealed[0] ^= 1;
    const length = Buffer.alloc(4);
    length.writeUInt32BE(sealed.length);
    chunks.push(length, sealed);
  }
  return { request: JSON.parse(Buffer.from(clear)), nonce, chunks };
}
