<!-- The story behind the resume, in your own words. The more concrete, the more alive the answers:
     projects, architecture, numbers, conflicts and how you solved them, failures, why you left,
     things you are proud of. Answers reuse your phrasing, so write the way you talk. -->

## Example Payments
- Team of 7, I owned the payments API. Stack: Go, PostgreSQL 15, Redis, Kafka, EKS.
- The latency story: p99 was 900 ms because every request opened a new DB connection and ran an
  N+1 query for fees. Added pgx pooling, rewrote the fee lookup as one join, cached FX rates in
  Redis for 60 s. p99 went to 180 ms; took 3 weeks; the hardest part was proving no money moved twice.
- Conflict: the PM wanted to ship idempotency later; I pushed back with an incident from staging
  where a retry double-charged a test card. We shipped idempotency keys first, a week later.
- Why I'm leaving: the product is in maintenance mode, I want to build something new.

## Example Retail
- Moved order processing from cron jobs to Kafka consumers; at-least-once delivery plus
  idempotent writes keyed by order id.
