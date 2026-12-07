import { createHash } from "node:crypto";
import { createClient } from "redis";

const consume = `
local count = redis.call('INCR', KEYS[1])
if count == 1 then redis.call('PEXPIRE', KEYS[1], ARGV[1]) end
return {count, redis.call('PTTL', KEYS[1])}
`;

export function createLimiter(url, namespace) {
  const client = createClient({
    url, disableOfflineQueue: true, commandsQueueMaxLength: 256,
    socket: { connectTimeout: 1000 }
  });
  return {
    client,
    async ready() {
      if (!client.isReady) return false;
      try {
        return await client.withCommandOptions({ abortSignal: AbortSignal.timeout(250) }).ping() === "PONG";
      } catch {
        return false;
      }
    },
    async take(ip, windowMs) {
      const identity = createHash("sha256").update(ip).digest("hex");
      const result = await client.withCommandOptions({ abortSignal: AbortSignal.timeout(250) })
        .eval(consume, { keys: [namespace + ":public:" + identity], arguments: [String(windowMs)] });
      if (!Array.isArray(result) || result.length !== 2 ||
          !Number.isSafeInteger(result[0]) || result[0] < 1 ||
          !Number.isSafeInteger(result[1]) || result[1] < 0) throw new Error("Invalid rate limit counters");
      return { count: result[0], retryAfter: Math.max(1, Math.ceil(result[1] / 1000)) };
    }
  };
}
