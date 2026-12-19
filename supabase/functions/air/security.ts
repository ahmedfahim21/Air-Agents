import { verifyAttestation } from "node-app-attest";
import { createPublicKey } from "node:crypto";
import {
  SignatureFormatError,
  signedMessage,
  verifyDeviceSignature,
} from "../_shared/deviceSignature.ts";
import {
  bytes,
  type Config,
  type Data,
  HttpError,
  object,
  requireValid,
  type Row,
  string,
  uuid,
} from "./common.ts";

async function verify(
  data: Data,
  id: unknown,
  signature: unknown,
  message: Uint8Array,
) {
  requireValid(uuid(id));
  const devices = await data("devices");
  if (!Array.isArray(devices)) throw new Error("Device lookup failed");
  const device = devices.find((d) => d.id === id && d.revokedAt === null);
  if (device) {
    try {
      if (
        await verifyDeviceSignature(
          bytes(device.publicKey),
          bytes(signature),
          message,
        )
      ) return;
    } catch (error) {
      if (!(error instanceof SignatureFormatError)) throw error;
    }
  }
  throw new HttpError(
    403,
    "invalidSignature",
    "A signature from a trusted device is required.",
  );
}

export async function answer(data: Data, id: string, body: Row) {
  const { answer, surface, argsHash, deviceId, signature } = body;
  requireValid(uuid(id) && string(argsHash) && /^[a-f0-9]{64}$/.test(argsHash));
  requireValid(answer === "denied" || answer === "approved");
  requireValid(
    string(surface) &&
      (answer === "approved"
        ? ["button", "nod", "lockScreen"]
        : ["button", "shake", "lockScreen", "voice"]).includes(surface),
  );
  const action = await data("action", { id });
  if (
    !object(action) || !string(action.expiresAt) ||
    typeof action.tier !== "number" || ![1, 2, 3].includes(action.tier)
  ) throw new Error("Invalid stored action");
  if (action.argsHash !== argsHash) {
    throw new HttpError(409, "hashMismatch", "Review the updated action.");
  }
  const fields = { id, argsHash, answer, surface };
  if (answer === "approved" && action.tier === 3) {
    requireValid(surface === "button");
    await verify(
      data,
      deviceId,
      signature,
      signedMessage({
        actionId: id,
        argsHash,
        answer,
        expiresAt: action.expiresAt,
      }),
    );
    return data("answer", { ...fields, deviceId, signature });
  }
  return data("answer", fields);
}

export async function enroll(data: Data, body: Row, config: Config) {
  const { name, challenge, publicKey, keyId, voucherId, voucherSignature } =
    body;
  requireValid(
    string(name, 60) && uuid(challenge) && string(keyId) && string(publicKey),
  );
  const point = bytes(publicKey);
  requireValid(point.length === 65 && point[0] === 4);
  const message = ["airAgents.enroll.v1", challenge, publicKey].join("\n");
  if (voucherId !== undefined) {
    await verify(
      data,
      voucherId,
      voucherSignature,
      new TextEncoder().encode(message),
    );
  }
  if (!config.team) {
    throw new HttpError(
      503,
      "attestationUnavailable",
      "App Attest is not configured.",
    );
  }
  const attestation = bytes(body.attestation, 64000);
  try {
    createPublicKey({
      format: "jwk",
      key: {
        kty: "EC",
        crv: "P-256",
        x: point.subarray(1, 33).toString("base64url"),
        y: point.subarray(33).toString("base64url"),
      },
    });
    await verifyAttestation({
      attestation,
      challenge: message,
      keyId,
      bundleIdentifier: config.bundle,
      teamIdentifier: config.team,
      allowDevelopmentEnvironment: config.development,
    });
  } catch (error) {
    console.error(
      "AppAttestRejected",
      error instanceof Error ? error.name : "unknown",
    );
    throw new HttpError(
      403,
      "invalidAttestation",
      "Device attestation failed.",
    );
  }
  return data("enroll", { name, challenge, publicKey, keyId, voucherId });
}
