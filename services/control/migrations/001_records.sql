CREATE TABLE IF NOT EXISTS control_records (
    bucket text NOT NULL,
    id text NOT NULL,
    value jsonb NOT NULL,
    expires bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (bucket, id)
);
CREATE INDEX IF NOT EXISTS control_records_expiry ON control_records(expires) WHERE expires > 0;
