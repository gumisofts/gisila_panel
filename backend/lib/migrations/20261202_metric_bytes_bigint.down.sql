-- Rows above the int4 range cannot be narrowed, so clamp them first.

UPDATE "metric_samples" SET "mem_bytes" = 2147483647 WHERE "mem_bytes" > 2147483647;
UPDATE "metric_samples" SET "rss_bytes" = 2147483647 WHERE "rss_bytes" > 2147483647;

ALTER TABLE "metric_samples"
  ALTER COLUMN "mem_bytes" TYPE INTEGER,
  ALTER COLUMN "rss_bytes" TYPE INTEGER;
