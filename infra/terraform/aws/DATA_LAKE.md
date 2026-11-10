# Phase 1 S3 data lake

Phase 1 provisions one private, versioned S3 general purpose bucket with four
logical key prefixes. Prefixes are created only by writing real data objects;
Terraform does not create zero-byte folder objects.

Objects must use this layout:

```text
zone/service/year=YYYY/month=MM/day=DD/batch-id
```

`zone` must be `raw`, `processed`, `failed`, or `curated`. Services must create
collision-resistant batch IDs and validate the calendar fields before upload.
Payloads must be synthetic and sanitized. Credentials, authentication tokens,
session cookies, connection strings, and unsanitized sensitive payloads are
prohibited in every zone.

## Retention and recovery

| Zone | Current-object expiration | Noncurrent-version expiration |
| --- | ---: | ---: |
| `raw/` | 30 days | 30 days after becoming noncurrent |
| `processed/` | 30 days | 30 days after becoming noncurrent |
| `failed/` | 14 days | 14 days after becoming noncurrent |
| `curated/` | 90 days | 90 days after becoming noncurrent |

Versioning protects against accidental overwrite and deletion only until the
applicable noncurrent-version rule expires. Lifecycle expiration is permanent;
expired noncurrent versions cannot be recovered from this bucket. Current-version
expiration in a versioned bucket creates a delete marker, and the hygiene rule
removes expired delete markers and aborts incomplete multipart uploads after
seven days.

Normal PostgreSQL rebuilds that enumerate `raw/` are limited to the 30-day raw
retention window. Older noncurrent versions may temporarily remain recoverable,
but they are not a dependable rebuild source and are permanently deleted when
their noncurrent retention expires. Increase raw retention or add a separately
reviewed archive/backup design before accepting a longer rebuild objective.

## Security and access

- S3 Block Public Access is enabled at the bucket, ACLs are disabled with
  bucket-owner-enforced ownership, and a bucket policy denies non-TLS requests.
- Default encryption uses SSE-S3 (`AES256`) to avoid per-request KMS charges.
- The application instance role can locate/list the four prefixes and read/write
  objects below them. It cannot delete objects or administer the bucket.
- An S3 Gateway VPC Endpoint is associated with the existing application route
  table. Its default endpoint policy does not grant S3 access; IAM and bucket
  policies remain authoritative. Keeping the default avoids breaking operating
  system and tool downloads from other S3 buckets routed through the endpoint.
- The EC2 metadata hop limit is intentionally `1`, so bridged containers cannot
  retrieve instance-role credentials. Host-based collectors can use the role.
  Containerized Dagster or collectors require a separately reviewed credential
  delivery design; static access keys are prohibited.

S3 data events are not enabled in this low-cost phase because they incur
CloudTrail charges. Before production or sensitive use, review an encrypted,
separately retained CloudTrail data-event destination and associated alarms.
S3 server access logging also requires a separate destination bucket and is not
added to this one-bucket design.
