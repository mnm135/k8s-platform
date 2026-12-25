SET lock_timeout = '5s';

CREATE TABLE outbox (
    id         BIGSERIAL PRIMARY KEY,
    order_id   BIGINT      NOT NULL UNIQUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Temporary: up to 0.8.0 the API stores an order without an event, during a rollout and
-- after a rollback. Checked at commit, so newer versions have already added the event.
CREATE FUNCTION orders_outbox_compat() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO outbox (order_id) VALUES (NEW.id) ON CONFLICT (order_id) DO NOTHING;
    RETURN NULL;
END $$;

-- Blocks writes to orders until the end of this file, so the backfill is a separate one.
CREATE CONSTRAINT TRIGGER orders_outbox_compat AFTER INSERT ON orders
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION orders_outbox_compat();
