import { createCipheriv, createDecipheriv, hkdfSync, randomBytes } from "node:crypto";
import { Aes128Gcm, CipherSuite, HkdfSha256, DhkemX25519HkdfSha256 } from "@hpke/core";
import { AbiCoder, getBytes, hexlify } from "ethers";

export type OrionHpkeInfo = "ORION_INTENT_V1";

export const ORION_INTENT_V1 = "ORION_INTENT_V1" as const;

/** Minimum OrionCiphertext length: enc(32) + tag(16). */
export const MIN_ORION_CIPHERTEXT_LENGTH = 48;

/** Portfolio V2 blob: magic(4) || salt(16) || AES-256-GCM ciphertext || tag(16). */
const PORTFOLIO_V2_MAGIC = Buffer.from("ORP2");
const PORTFOLIO_V2_KEY_INFO = "ORION_PORTFOLIO_V2/key";
const PORTFOLIO_V2_SALT_LENGTH = 16;
const PORTFOLIO_V2_HEADER_LENGTH = PORTFOLIO_V2_MAGIC.length + PORTFOLIO_V2_SALT_LENGTH;
const PORTFOLIO_V2_TAG_LENGTH = 16;
// A zero nonce is safe only because every salt yields a new key.
const PORTFOLIO_V2_NONCE = Buffer.alloc(12);

const EMPTY_AAD = new Uint8Array(0);
const utf8 = new TextEncoder();

let suiteSingleton: CipherSuite | undefined;

function suite(): CipherSuite {
  if (!suiteSingleton) {
    suiteSingleton = new CipherSuite({
      kem: new DhkemX25519HkdfSha256(),
      kdf: new HkdfSha256(),
      aead: new Aes128Gcm(),
    });
  }
  return suiteSingleton;
}

function assertKeyLength(key: Uint8Array, label: string): void {
  if (key.length !== 32) {
    throw new Error(`${label} must be exactly 32 bytes, got ${key.length}`);
  }
}

function isZeroKey(key: Uint8Array): boolean {
  return key.every((b) => b === 0);
}

function toArrayBuffer(u8: Uint8Array): ArrayBuffer {
  return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength) as ArrayBuffer;
}

function concatBytes(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

/** Parse lowercase hex (optional 0x) into bytes. */
export function hexToBytes(hex: string): Uint8Array {
  const trimmed = hex.replace(/\s+/g, "");
  const h = trimmed.startsWith("0x") || trimmed.startsWith("0X") ? trimmed.slice(2) : trimmed;
  if (h.length % 2 !== 0) throw new Error(`hex length must be even (got ${h.length})`);
  return getBytes(`0x${h}`);
}

/** Lowercase hex without 0x (fixture encoding). */
export function bytesToHex(bytes: Uint8Array): string {
  return hexlify(bytes).slice(2);
}

/** Lowercase hex with 0x (SDK / ethers). */
export function bytesToHex0x(bytes: Uint8Array): string {
  return hexlify(bytes);
}

export function parseOrionCiphertext(blob: Uint8Array): { enc: Uint8Array; ct: Uint8Array } {
  if (blob.length < MIN_ORION_CIPHERTEXT_LENGTH) {
    throw new Error(`OrionCiphertext too short: ${blob.length} < ${MIN_ORION_CIPHERTEXT_LENGTH}`);
  }
  return { enc: blob.subarray(0, 32), ct: blob.subarray(32) };
}

export function encodePortfolioPlaintext(tokens: string[], shares: bigint[]): Uint8Array {
  if (tokens.length !== shares.length) {
    throw new Error("tokens and shares length mismatch");
  }
  const encoded = AbiCoder.defaultAbiCoder().encode(["address[]", "uint256[]"], [tokens, shares]);
  return getBytes(encoded);
}

export function encodeIntentPlaintext(tokens: string[], weights: number[] | bigint[]): Uint8Array {
  if (tokens.length !== weights.length) {
    throw new Error("tokens and weights length mismatch");
  }
  const encoded = AbiCoder.defaultAbiCoder().encode(["address[]", "uint32[]"], [tokens, weights]);
  return getBytes(encoded);
}

/**
 * Seal plaintext to pkR (CSPRNG ephemeral). Production client path.
 */
export async function orionEncrypt(pkR: Uint8Array, plaintext: Uint8Array, info: OrionHpkeInfo): Promise<Uint8Array> {
  assertKeyLength(pkR, "pkR");
  if (isZeroKey(pkR)) throw new Error("pkR must not be the zero key");

  const s = suite();
  const recipientPublicKey = await s.kem.importKey("raw", toArrayBuffer(pkR), true);
  const { enc, ct } = await s.seal(
    { recipientPublicKey, info: utf8.encode(info) },
    toArrayBuffer(plaintext),
    EMPTY_AAD,
  );
  return concatBytes(new Uint8Array(enc), new Uint8Array(ct));
}

/**
 * Test-only SealBase with fixed ephemeral IKM (`ekm` / DeriveKeyPair).
 * Required for ORION_HPKE_SPEC §17.3 / §17.4 byte-for-byte conformance.
 */
export async function orionEncryptDeterministic(
  pkR: Uint8Array,
  plaintext: Uint8Array,
  info: OrionHpkeInfo,
  ikmE: Uint8Array,
): Promise<Uint8Array> {
  assertKeyLength(pkR, "pkR");
  assertKeyLength(ikmE, "ikmE");
  if (isZeroKey(pkR)) throw new Error("pkR must not be the zero key");

  const s = suite();
  const recipientPublicKey = await s.kem.importKey("raw", toArrayBuffer(pkR), true);
  const { enc, ct } = await s.seal(
    { recipientPublicKey, info: utf8.encode(info), ekm: toArrayBuffer(ikmE) },
    toArrayBuffer(plaintext),
    EMPTY_AAD,
  );
  return concatBytes(new Uint8Array(enc), new Uint8Array(ct));
}

/**
 * Open OrionCiphertext with skR.
 * @param aad Override AAD (default empty). Non-empty used only for §17.6 negatives.
 */
export async function orionDecrypt(
  skR: Uint8Array,
  blob: Uint8Array,
  info: OrionHpkeInfo,
  aad: Uint8Array = EMPTY_AAD,
): Promise<Uint8Array> {
  assertKeyLength(skR, "skR");
  const { enc, ct } = parseOrionCiphertext(blob);

  const s = suite();
  const recipientKey = await s.kem.importKey("raw", toArrayBuffer(skR), false);
  const pt = await s.open({ recipientKey, enc: toArrayBuffer(enc), info: utf8.encode(info) }, toArrayBuffer(ct), aad);
  return new Uint8Array(pt);
}

/** Derive recipient keypair from IKM (RFC 9180 DeriveKeyPair). */
export async function deriveRecipientKeyPair(ikm: Uint8Array): Promise<{ skR: Uint8Array; pkR: Uint8Array }> {
  assertKeyLength(ikm, "ikm");
  const s = suite();
  const kp = await s.kem.deriveKeyPair(toArrayBuffer(ikm));
  const skR = new Uint8Array(await s.kem.serializePrivateKey(kp.privateKey));
  const pkR = new Uint8Array(await s.kem.serializePublicKey(kp.publicKey));
  return { skR, pkR };
}

function portfolioV2Key(skR: Uint8Array, salt: Uint8Array): Buffer {
  assertKeyLength(skR, "skR");
  return Buffer.from(hkdfSync("sha256", skR, salt, PORTFOLIO_V2_KEY_INFO, 32));
}

function portfolioV2Aad(vault: string): Buffer {
  return Buffer.concat([PORTFOLIO_V2_MAGIC, getBytes(vault, "vault")]);
}

export function isPortfolioV2(blob: Uint8Array): boolean {
  return blob.length % 32 === 4 && PORTFOLIO_V2_MAGIC.equals(blob.subarray(0, PORTFOLIO_V2_MAGIC.length));
}

/**
 * Seal a portfolio plaintext for `vault`.
 * @param salt Override the random salt. Only for reproducing test vectors.
 */
export function sealPortfolioV2(
  skR: Uint8Array,
  vault: string,
  plaintext: Uint8Array,
  salt: Uint8Array = randomBytes(PORTFOLIO_V2_SALT_LENGTH),
): Uint8Array {
  if (salt.length !== PORTFOLIO_V2_SALT_LENGTH) {
    throw new Error(`salt must be exactly ${PORTFOLIO_V2_SALT_LENGTH} bytes, got ${salt.length}`);
  }
  const cipher = createCipheriv("aes-256-gcm", portfolioV2Key(skR, salt), PORTFOLIO_V2_NONCE, {
    authTagLength: PORTFOLIO_V2_TAG_LENGTH,
  });
  cipher.setAAD(portfolioV2Aad(vault));
  const ct = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  return new Uint8Array(Buffer.concat([PORTFOLIO_V2_MAGIC, salt, ct, cipher.getAuthTag()]));
}

/** Open a V2 portfolio blob sealed for `vault`. */
export function openPortfolioV2(skR: Uint8Array, vault: string, blob: Uint8Array): Uint8Array {
  if (!isPortfolioV2(blob) || blob.length < PORTFOLIO_V2_HEADER_LENGTH + PORTFOLIO_V2_TAG_LENGTH) {
    throw new Error("not a V2 portfolio blob");
  }
  const salt = blob.subarray(PORTFOLIO_V2_MAGIC.length, PORTFOLIO_V2_HEADER_LENGTH);
  const decipher = createDecipheriv("aes-256-gcm", portfolioV2Key(skR, salt), PORTFOLIO_V2_NONCE, {
    authTagLength: PORTFOLIO_V2_TAG_LENGTH,
  });
  decipher.setAAD(portfolioV2Aad(vault));
  decipher.setAuthTag(blob.subarray(blob.length - PORTFOLIO_V2_TAG_LENGTH));
  const ct = blob.subarray(PORTFOLIO_V2_HEADER_LENGTH, blob.length - PORTFOLIO_V2_TAG_LENGTH);
  return new Uint8Array(Buffer.concat([decipher.update(ct), decipher.final()]));
}
