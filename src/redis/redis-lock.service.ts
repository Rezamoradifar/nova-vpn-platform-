import { Inject, Injectable } from '@nestjs/common';
import { randomUUID } from 'crypto';
import type Redis from 'ioredis';
import { REDIS_CLIENT } from './redis.constants';

@Injectable()
export class RedisLockService {
  constructor(@Inject(REDIS_CLIENT) private readonly redis: Redis) {}

  /**
   * Runs `fn` while holding an exclusive lock on `key`. Returns null without
   * running `fn` if the lock is already held (i.e. this call is a concurrent
   * duplicate), so callers can distinguish "I did the work" from "someone
   * else is already doing it."
   */
  async withLock<T>(key: string, ttlMs: number, fn: () => Promise<T>): Promise<T | null> {
    const token = randomUUID();
    const acquired = await this.redis.set(key, token, 'PX', ttlMs, 'NX');
    if (acquired !== 'OK') {
      return null;
    }

    try {
      return await fn();
    } finally {
      // Only release if we still hold it — the TTL is the real safety net
      // if this process dies mid-critical-section.
      const current = await this.redis.get(key);
      if (current === token) {
        await this.redis.del(key);
      }
    }
  }
}
