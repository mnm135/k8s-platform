-- Separate from the new column, so that building the index blocks only writes, not reads.
SET lock_timeout = '5s';

CREATE UNIQUE INDEX orders_idempotency_key ON orders (idempotency_key);
