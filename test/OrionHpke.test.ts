import { expect } from "chai";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import {
  ORION_INTENT_V1,
  bytesToHex,
  deriveRecipientKeyPair,
  encodeIntentPlaintext,
  encodePortfolioPlaintext,
  hexToBytes,
  isPortfolioV2,
  openPortfolioV2,
  orionDecrypt,
  orionEncrypt,
  orionEncryptDeterministic,
  parseOrionCiphertext,
  sealPortfolioV2,
} from "./helpers/orionHpke";

const __dirname = dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(readFileSync(join(__dirname, "vectors/hpke-orion-v1.json"), "utf8")) as {
  recipient: { ikm_r: string; skR: string; pkR: string };
  client_ephemeral: { ikm_e: string; enc: string };
  portfolio_v2: {
    skR: string;
    vault: string;
    tokens: string[];
    shares: string[];
    salt: string;
    portfolio_blob: string;
  };
  intent: {
    tokens: string[];
    weights: number[];
    pt: string;
    intent_blob: string;
  };
  guest_enc_seed_check: {
    epoch_state_commit: string;
    enc_seed: string;
    skE: string;
    pkE: string;
  };
  guest_seals: {
    enc_seed_intent: string;
    intent_blob: string;
  };
};

describe("Orion HPKE (ORION_HPKE_V1)", function () {
  const skR = hexToBytes(vectors.recipient.skR);
  const pkR = hexToBytes(vectors.recipient.pkR);
  const ikmE = hexToBytes(vectors.client_ephemeral.ikm_e);
  const intentPt = hexToBytes(vectors.intent.pt);
  const intentBlob = hexToBytes(vectors.intent.intent_blob);

  it("§17.1 DeriveKeyPair(ikm_r) yields fixture skR/pkR", async function () {
    const derived = await deriveRecipientKeyPair(hexToBytes(vectors.recipient.ikm_r));
    expect(bytesToHex(derived.skR)).to.equal(vectors.recipient.skR);
    expect(bytesToHex(derived.pkR)).to.equal(vectors.recipient.pkR);
  });

  it("encodeIntentPlaintext matches §17.4 pt", function () {
    const pt = encodeIntentPlaintext(vectors.intent.tokens, vectors.intent.weights);
    expect(bytesToHex(pt)).to.equal(vectors.intent.pt);
    expect(pt.length).to.equal(256);
  });

  it("OpenBase recovers §17.4 intent plaintext", async function () {
    const pt = await orionDecrypt(skR, intentBlob, ORION_INTENT_V1);
    expect(bytesToHex(pt)).to.equal(vectors.intent.pt);
  });

  it("deterministic SealBase matches §17.4 intent_blob", async function () {
    const blob = await orionEncryptDeterministic(pkR, intentPt, ORION_INTENT_V1, ikmE);
    expect(bytesToHex(blob)).to.equal(vectors.intent.intent_blob);
    expect(blob.length).to.equal(304);
  });

  async function expectReject(p: Promise<unknown>): Promise<void> {
    let rejected = false;
    try {
      await p;
    } catch {
      rejected = true;
    }
    expect(rejected).to.equal(true);
  }

  describe("§17.6 negatives", function () {
    it("rejects truncated blob before open", function () {
      expect(() => parseOrionCiphertext(intentBlob.subarray(0, 47))).to.throw(/too short/);
    });

    it("fails open on bitflip after offset 32", async function () {
      const flipped = new Uint8Array(intentBlob);
      flipped[40] ^= 0x01;
      await expectReject(orionDecrypt(skR, flipped, ORION_INTENT_V1));
    });

    it("fails open with wrong info", async function () {
      await expectReject(orionDecrypt(skR, intentBlob, "ORION_INTENT_V2" as "ORION_INTENT_V1"));
    });

    it("fails open with non-empty aad", async function () {
      await expectReject(orionDecrypt(skR, intentBlob, ORION_INTENT_V1, new Uint8Array([1])));
    });
  });

  describe("CSPRNG production path", function () {
    it("round-trips intent", async function () {
      const blob = await orionEncrypt(pkR, intentPt, ORION_INTENT_V1);
      expect(blob.length).to.equal(48 + intentPt.length);
      expect(bytesToHex(await orionDecrypt(skR, blob, ORION_INTENT_V1))).to.equal(vectors.intent.pt);
    });

    it("rejects zero pkR", async function () {
      let msg = "";
      try {
        await orionEncrypt(new Uint8Array(32), intentPt, ORION_INTENT_V1);
      } catch (e) {
        msg = e instanceof Error ? e.message : String(e);
      }
      expect(msg).to.match(/zero key/);
    });
  });

  it("§17.5 enc_seed DeriveKeyPair intermediates (derivation check)", async function () {
    const { skR: skE, pkR: pkE } = await deriveRecipientKeyPair(hexToBytes(vectors.guest_enc_seed_check.enc_seed));
    expect(bytesToHex(skE)).to.equal(vectors.guest_enc_seed_check.skE);
    expect(bytesToHex(pkE)).to.equal(vectors.guest_enc_seed_check.pkE);
  });

  it("§17.5 OpenBase recovers Rust guest intent seal", async function () {
    const blob = hexToBytes(vectors.guest_seals.intent_blob);
    expect(blob.length).to.equal(304);
    const pt = await orionDecrypt(skR, blob, ORION_INTENT_V1);
    expect(bytesToHex(pt)).to.equal(vectors.intent.pt);
  });

  describe("portfolio V2", function () {
    const v = vectors.portfolio_v2;
    const key = hexToBytes(v.skR);
    const blob = hexToBytes(v.portfolio_blob);
    const salt = hexToBytes(v.salt);
    const pt = encodePortfolioPlaintext(
      v.tokens,
      v.shares.map((share) => BigInt(share)),
    );

    it("opens the vector for its vault", function () {
      expect(isPortfolioV2(blob)).to.equal(true);
      expect(bytesToHex(openPortfolioV2(key, v.vault, blob))).to.equal(bytesToHex(pt));
    });

    it("sealing with the vector salt reproduces the blob", function () {
      expect(bytesToHex(sealPortfolioV2(key, v.vault, pt, salt))).to.equal(v.portfolio_blob);
    });

    it("round-trips with a fresh random salt", function () {
      const first = sealPortfolioV2(key, v.vault, pt);
      const second = sealPortfolioV2(key, v.vault, pt);
      expect(bytesToHex(first)).to.not.equal(bytesToHex(second));
      expect(bytesToHex(openPortfolioV2(key, v.vault, first))).to.equal(bytesToHex(pt));
    });

    it("rejects a wrong vault", function () {
      const otherVault = `0x${"22".repeat(20)}`;
      expect(() => openPortfolioV2(key, otherVault, blob)).to.throw(/unable to authenticate/);
    });

    it("rejects a tampered salt, ciphertext or tag", function () {
      for (const offset of [4, 20, blob.length - 1]) {
        const tampered = new Uint8Array(blob);
        tampered[offset] ^= 0x01;
        expect(() => openPortfolioV2(key, v.vault, tampered)).to.throw(/unable to authenticate/);
      }
    });

    it("rejects a blob without the V2 magic or length", function () {
      const wrongMagic = new Uint8Array(blob);
      wrongMagic[0] ^= 0x01;
      for (const bad of [wrongMagic, blob.subarray(0, blob.length - 1), intentBlob]) {
        expect(isPortfolioV2(bad)).to.equal(false);
        expect(() => openPortfolioV2(key, v.vault, bad)).to.throw(/not a V2 portfolio blob/);
      }
    });

    it("does not open as an HPKE intent", async function () {
      await expectReject(orionDecrypt(key, blob, ORION_INTENT_V1));
    });
  });
});
