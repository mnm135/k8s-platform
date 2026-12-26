SET lock_timeout = '5s';

ALTER TABLE orders ADD COLUMN idempotency_key TEXT;
