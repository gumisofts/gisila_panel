-- metric_samples.mem_bytes and rss_bytes were INTEGER, so an app using more
-- than 2 GiB made every sample insert fail (SQLSTATE 22003) and the app had
-- no metrics at all. Widening int4 to int8 keeps every existing value.

ALTER TABLE "metric_samples"
  ALTER COLUMN "mem_bytes" TYPE BIGINT,
  ALTER COLUMN "rss_bytes" TYPE BIGINT;
