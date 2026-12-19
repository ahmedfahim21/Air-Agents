import { Buffer } from "node:buffer";
export type Row = Record<string, unknown>;
export type Rpc = (name: string, args: Row) => Promise<unknown>;
export type Data = (operation: string, data?: Row) => Promise<unknown>;
export type Config = {
  project: string;
  publishableKey: string;
  secretKey: string;
  origin: string;
  hookSecret: string;
  team?: string;
  bundle: string;
  development: boolean;
  pushKey?: string;
  pushId?: string;
  sentry?: string;
};
export class HttpError extends Error {
  constructor(public status: number, public code: string, message: string) {
    super(message);
  }
}
export function requireValid(condition: unknown): asserts condition {
  if (!condition) {
    throw new HttpError(400, "invalidRequest", "Check the request fields.");
  }
}
export function object(value: unknown): value is Row {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
export function string(value: unknown, limit = 256): value is string {
  return typeof value === "string" && value.trim().length > 0 &&
    value.length <= limit && !value.includes("\0");
}
export function uuid(value: unknown): value is string {
  return string(value, 36) &&
    /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(value);
}
export function bytes(value: unknown, limit = 512) {
  requireValid(string(value, limit));
  const buffer = Buffer.from(value, "base64");
  requireValid(buffer.toString("base64") === value);
  return buffer;
}
export async function readBody(req: Request): Promise<Row> {
  const raw = await req.text();
  requireValid(raw.length <= 128 * 1024);
  let value;
  try {
    value = JSON.parse(raw);
  } catch (error) {
    if (error instanceof SyntaxError) {
      throw new HttpError(400, "invalidJson", "Expected a JSON object.");
    }
    throw error;
  }
  requireValid(object(value));
  return value;
}
export function checked(value: unknown) {
  if (object(value) && string(value.error)) {
    const code = value.error;
    throw new HttpError(
      code === "notFound" ? 404 : 409,
      code,
      code === "voucherRequired"
        ? "A trusted device must approve enrollment."
        : "Request unavailable or changed. Refresh and try again.",
    );
  }
  return value;
}
