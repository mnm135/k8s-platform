SET lock_timeout = '5s';

DROP TRIGGER orders_outbox_compat ON orders;
DROP FUNCTION orders_outbox_compat();
