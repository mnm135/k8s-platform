-- Orders whose event was lost before the outbox existed. Some may still be in the queue;
-- the worker tolerates the repeated message.
INSERT INTO outbox (order_id)
SELECT id FROM orders WHERE status = 'pending' ORDER BY id
ON CONFLICT (order_id) DO NOTHING;
