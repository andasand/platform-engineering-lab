# Platform Engineering Lab retirement handoff

## Status

The project was archived on 2026-11-10 so its owner can focus on AWS Solutions
Architect Associate study. This repository preserves the source code, Terraform
configuration, tests, and project documentation as a learning record.

The AWS infrastructure was **not** modified while this handoff was prepared. A
reviewed Terraform destroy plan exists only as a local, ignored artifact. It was
not applied, and this repository does not prove that the AWS account has since
been cleaned up. Confirm live account state independently before assuming that
recurring charges have ended.

## Preservation boundary

Preserved in Git:

- application, database, collector, and observability source;
- Kubernetes, Docker Compose, and Elasticsearch deployment definitions;
- Terraform configuration and tests;
- lifecycle scripts and supporting documentation.

Deliberately excluded from Git:

- `.env` files and runtime credentials;
- `terraform.tfvars` and other local variable files;
- Terraform state, state backups, and lock metadata;
- saved Terraform plans;
- local retirement backups and generated caches;
- certificates, private keys, and runtime data.

The final local state backup is stored outside Git at
`backups/retirement-2026-11-10/terraform.tfstate`, protected by mode `0600`
inside a mode-`0700` directory. Its SHA-256 digest at handoff was:

```text
5e131dd7c80f295fe7b12257024e8e13646058c2847b36fd2f7ff6bd847be821
```

That backup is sensitive infrastructure metadata. Keep it encrypted at rest,
restrict access, and never commit or share it through an unapproved channel.

## Terraform retirement posture

The configuration intentionally allows a separately approved destroy operation:

- the standalone Elasticsearch EBS volume no longer has destruction prevention;
- the S3 data-lake bucket no longer has destruction prevention;
- the bucket retains `force_destroy = false`, so unexpected objects block its
  removal rather than being silently erased;
- the Elasticsearch data volume is configured without a final snapshot.

These settings reflect the decision not to preserve EC2, EBS, PostgreSQL,
Elasticsearch, Grafana, Prometheus, Docker-volume, S3, or snapshot data. They do
not themselves change AWS. Never run `terraform apply` or `terraform destroy`
from this archived checkout without reconfirming the account, region, state,
plan, and authorization.

At handoff, the reviewed local destroy plan targeted AWS account `598387452073`
in `us-east-2` and contained 34 delete actions with no additions or updates. The
saved plan was excluded from Git. Any later operation must generate and review a
fresh plan if the configuration, state, provider, credentials, or live AWS state
has changed.

Two project-tagged EBS snapshots and an operator-managed SSM SecureString were
outside Terraform ownership during the retirement review. A Terraform destroy
would not remove them. Their deletion requires a separate, explicit cleanup and
verification step; no deletion command is embedded or automated here.

## Archived operational tooling

The lifecycle and Elasticsearch deployment scripts remain for study and audit,
but they are no longer routine operating instructions. In particular,
`scripts/lab-start.sh` can start billable EC2 resources and create Scheduler
actions. Do not execute it against the retired account without a newly approved
restoration or redeployment plan.

Concrete account, instance, volume, bucket, and role identifiers in the source
are historical infrastructure identifiers, not credentials. They should still
be reviewed and replaced before using this configuration in another account.

## Final validation

The final source review included:

- shell syntax checks for the new deployment and lifecycle scripts;
- Elasticsearch bootstrap, Compose, and lifecycle regression tests;
- Terraform recursive formatting and configuration validation;
- Terraform tests using mocked AWS provider data;
- scans for common AWS, GitHub, Slack, and private-key credential patterns;
- verification that ignored state, plan, variable, environment, and backup
  artifacts were absent from the Git commit candidate set.

No AWS resource operation is part of repository finalization. The repository is
safe to clone as source history, but it is not a restorable data backup of the
retired lab.
