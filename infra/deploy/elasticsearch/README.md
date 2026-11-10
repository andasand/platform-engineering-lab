# Dedicated Elasticsearch deployment

This standalone Compose project targets only the dedicated Elasticsearch EC2
host. It does not merge with the application Compose stack, and neither
Terraform nor cloud-init invokes it.

## Reviewed target

- EC2: `i-08553843a9e9bf9a3` (`t3.medium`, private IP `10.42.1.50`)
- EBS: `vol-0d9cf11db2f766006`
- XFS UUID: `da5a0d1b-f716-4fce-bacc-1a3e92220f24`
- Mount: `/srv/elasticsearch`
- Image: `docker.elastic.co/elasticsearch/elasticsearch:8.19.24`
- Linux/amd64 digest: `sha256:7a3639ce96811cdc2cf7449c32a0ff7a2784d02642c30123135ff5bde7345e2c`

The steady-state [compose.yaml](compose.yaml) never mounts the `elastic`
administrator password. [compose.first-run.yaml](compose.first-run.yaml) is an
initialization-only override for an empty data directory. Both use the same
bind-mounted data path. Elasticsearch runs as `1000:0`, with a 1.5 GiB heap, a
3 GiB memory limit, 1.5 CPU limit, bounded PIDs, production ulimits, and bounded
Docker JSON logs.

The host publishes only `10.42.1.50:443`. The AWS security group must continue
to allow TCP 443 solely from the application security group. Port 9300 is not
published. The Docker bridge is non-internal because Docker otherwise omits the
runtime published-port mapping; the EC2 security group remains the network
boundary and also limits host/container egress to TCP 443. HTTPS and transport
TLS are enabled. Steady-state health validates
the private CA and requires an unauthenticated request to return HTTP 401,
proving both TLS and authentication without using an administrator credential.

## Local validation

Run without contacting EC2 or starting a container:

```bash
bash -n infra/deploy/elasticsearch/*.sh
docker compose -f infra/deploy/elasticsearch/compose.yaml config --quiet
./scripts/tests/test-elasticsearch-compose.sh
./scripts/tests/test-elasticsearch-bootstrap.sh
./scripts/tests/test-lab-lifecycle.sh
```

## Secure deployment-artifact transfer

Do not copy the working tree's `.env`, `.git`, credentials, private keys, or
Terraform state. From a reviewed source checkout, create a minimal artifact and
SHA-256 manifest:

```bash
artifact=/tmp/platform-lab-elasticsearch-deploy.tgz
checksum=$artifact.sha256
tar --create --gzip --file "$artifact" \
  infra/deploy/elasticsearch \
  infra/terraform/aws/templates/lab-lifecycle.sh \
  scripts/tests/test-elasticsearch-compose.sh
(cd "$(dirname "$artifact")" && \
  sha256sum "$(basename "$artifact")" >"$(basename "$checksum")")
chmod 0600 "$artifact" "$checksum"
```

Transfer both files using an approved encrypted channel, such as a short-lived
SSE-KMS-encrypted S3 object with a narrowly scoped presigned HTTPS download.
Treat the presigned URL as a secret, do not place it in shell history, expire it
quickly, and remove the remote object after transfer. Do not use a public bucket.

On EC2, receive the files into a root-only staging directory, verify the
operator-provided digest before extraction, and reject unexpected archive paths:

```bash
sudo -i
install -d -m 0700 /root/platform-lab-deploy-staging
cd /root/platform-lab-deploy-staging
sha256sum --check platform-lab-elasticsearch-deploy.tgz.sha256
tar --list --file platform-lab-elasticsearch-deploy.tgz
tar --extract --gzip --file platform-lab-elasticsearch-deploy.tgz \
  --directory /opt/platform-engineering-lab
cd /opt/platform-engineering-lab
./scripts/tests/test-elasticsearch-compose.sh
```

The checksum received through the same channel is not independent authentication;
compare it with the digest communicated through the approved change record or a
separate trusted channel before extraction.

## Four-hour shutdown protection

Immediately before transfer or deployment, arm a fresh deadline from the
operator workstation and verify both Elasticsearch schedules are enabled:

```bash
AWS_PROFILE=platform-lab AWS_REGION=us-east-2 \
  ./scripts/lab-start.sh --protect-only
aws scheduler list-schedules --profile platform-lab --region us-east-2 \
  --group-name platform-engineering-lab-lifecycle
```

Then open an SSM session; do not start the application EC2:

```bash
aws ssm start-session --profile platform-lab --region us-east-2 \
  --target i-08553843a9e9bf9a3
```

## Host preparation and credential rules

`prepare-host.sh` verifies the EC2 identity, EBS serial, XFS UUID, mount source,
configuration drift, data ownership, and TLS state. It never traverses data to
change ownership and never overwrites credentials or private keys.

- Empty data plus no password: generate one initial password.
- Non-empty data plus no password: stop; never invent a replacement.
- Existing non-empty password: preserve it.
- Zero TLS files: generate and validate a complete staged bundle, then publish
  with no-overwrite hard links only while data is still empty.
- Non-empty data plus zero TLS files: stop; never generate a replacement CA.
- One to three TLS files: stop and preserve every file for manual recovery.
- Four TLS files: validate chain, key match, expiry, and private-IP SAN.

Prepare the host:

```bash
sudo -i
cd /opt/platform-engineering-lab
./infra/deploy/elasticsearch/prepare-host.sh
```

### Administrator password backup and recovery

The generated file is `/srv/elasticsearch/config/elastic-password`, mode
`0600 root:root`. Never print it, pass it as a command argument, commit it, or copy
it into the application configuration. Back it up immediately to an approved
secret manager over an encrypted channel, preserving a restricted audit trail.
Record only the secret identifier in the change record.

If the host file is missing and the data directory is non-empty, restore the
exact password from that backup using a root-only temporary file and an atomic,
no-overwrite link:

```bash
sudo -i
umask 077
tmp=$(mktemp /srv/elasticsearch/config/.elastic-password.recovery.XXXXXX)
# Write the recovered value to "$tmp" using the approved secret-manager client;
# do not echo it or put it in shell history.
test -s "$tmp"
chown root:root "$tmp"
chmod 0600 "$tmp"
ln -- "$tmp" /srv/elasticsearch/config/elastic-password
rm -f -- "$tmp"
```

If no valid backup exists, do not run `prepare-host.sh`. Start only the
steady-state Compose definition, wait for HTTPS/401 health, and reset the
administrator password interactively inside the existing cluster:

```bash
docker compose -f infra/deploy/elasticsearch/compose.yaml up -d \
  --wait --wait-timeout 300 elasticsearch
docker compose -f infra/deploy/elasticsearch/compose.yaml exec elasticsearch \
  /usr/share/elasticsearch/bin/elasticsearch-reset-password --username elastic --interactive
```

Store the chosen value through the approved secret manager, then restore the
host password file atomically as above. This procedure changes authentication
state only; it does not recreate data. Run `verify.sh` afterward.

### Partial TLS initialization recovery

An incomplete set of `ca.key`, `ca.crt`, `elasticsearch.key`, and
`elasticsearch.crt` is never deleted or overwritten automatically. First stop
and inspect file timestamps, ownership, certificate subjects, and the deployment
audit trail. If any file predates this deployment or might be in use, restore a
complete matching bundle from backup instead of generating a new CA.

Only when all present files are confirmed to be artifacts of an interrupted
first initialization, no Elasticsearch container has ever started, and data is
still empty, preserve them in a root-only quarantine rather than deleting them:

```bash
sudo -i
stamp=$(date -u +%Y%m%dT%H%M%SZ)
recovery=/srv/elasticsearch/tls-recovery-$stamp
install -d -m 0700 "$recovery"
for file in ca.key ca.crt elasticsearch.key elasticsearch.crt; do
  test ! -e "/srv/elasticsearch/certs/$file" || \
    mv -- "/srv/elasticsearch/certs/$file" "$recovery/"
done
./infra/deploy/elasticsearch/prepare-host.sh
```

Keep the quarantine until the new TLS endpoint and backup are verified.

### Complete TLS loss recovery

If the data directory is non-empty and all four TLS files are absent,
`prepare-host.sh` stops without generating a replacement CA. Restore the exact
`ca.key`, `ca.crt`, `elasticsearch.key`, and `elasticsearch.crt` bundle from the
approved backup into a root-only staging directory. Validate the certificate
chain, server-key match, expiry, and the `10.42.1.50` IP SAN before atomically
publishing the four files with the ownership and modes documented above. Do not
create a new CA merely to make an existing cluster start: that silently replaces
its trusted identity and can strand clients. If no complete matching bundle
exists, stop and perform a separately reviewed certificate-rotation recovery;
do not use the first-run deployment path and do not remove index data.

## First-run deployment

Use the override only when `/srv/elasticsearch/data` is empty. It supplies the
bootstrap password for initialization while the base health check independently
expects verified HTTPS/401. Prefer `deploy.sh`, which creates a short-lived
mode-`0600` secret copy beneath root-only `/run/platform-lab-elasticsearch` and
removes it before the steady-state recreation. If executing the steps manually,
stage that runtime copy first:

```bash
install -d -o root -g root -m 0700 /run/platform-lab-elasticsearch
install -o 1000 -g 0 -m 0600 \
  /srv/elasticsearch/config/elastic-password \
  /run/platform-lab-elasticsearch/elastic-password
docker compose \
  -f infra/deploy/elasticsearch/compose.yaml \
  -f infra/deploy/elasticsearch/compose.first-run.yaml \
  config --quiet
docker pull 'docker.elastic.co/elasticsearch/elasticsearch:8.19.24@sha256:7a3639ce96811cdc2cf7449c32a0ff7a2784d02642c30123135ff5bde7345e2c'
docker compose \
  -f infra/deploy/elasticsearch/compose.yaml \
  -f infra/deploy/elasticsearch/compose.first-run.yaml \
  up -d --wait --wait-timeout 300 elasticsearch
./infra/deploy/elasticsearch/verify.sh --first-run
rm -f /run/platform-lab-elasticsearch/elastic-password
rmdir /run/platform-lab-elasticsearch
```

Do not proceed if authenticated verification fails.

## Transition to steady state

After successful first-run verification, recreate only the container using the
base definition. The bind-mounted data remains unchanged:

```bash
docker compose -f infra/deploy/elasticsearch/compose.yaml \
  up -d --force-recreate --wait --wait-timeout 300 elasticsearch
./infra/deploy/elasticsearch/verify.sh
```

Verify that the administrator secret and environment variable are absent:

```bash
container=$(docker compose -f infra/deploy/elasticsearch/compose.yaml ps -q elasticsearch)
docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container" | \
  grep '^ELASTIC_PASSWORD_FILE=' && exit 1 || true
docker inspect --format '{{range .Mounts}}{{println .Destination}}{{end}}' "$container" | \
  grep '^/run/secrets/elastic_password$' && exit 1 || true
```

`deploy.sh` performs preparation, first-run authenticated verification when the
data directory is empty, publishes a root-only
`/srv/elasticsearch/config/initialization-complete` marker only after that
verification succeeds, and performs the mandatory steady-state recreation. On
later runs it requires the marker and uses only steady-state Compose. A non-empty
data directory without the marker stops deployment instead of guessing whether
authentication initialization completed.

If a first-run interruption leaves data non-empty without the marker, keep the
steady-state container and persistent data intact. Recover or reset the
administrator password using the procedure above, run `verify.sh`, and only
then create the marker as root with exact content `version=1`, owner
`root:root`, and mode `0600`. Never add the marker merely to bypass the check.

## TLS, authentication, and persistent-data verification

```bash
openssl verify -CAfile /srv/elasticsearch/certs/ca.crt \
  /srv/elasticsearch/certs/elasticsearch.crt
openssl x509 -checkend 2592000 -noout \
  -in /srv/elasticsearch/certs/elasticsearch.crt
./infra/deploy/elasticsearch/verify.sh
./infra/deploy/elasticsearch/verify.sh --restart-check
```

`verify.sh` validates the image digest, non-root user, TLS, authenticated API,
unauthenticated HTTP 401, exact data bind mount, and steady-state secret absence.
The restart check writes a uniquely named probe document, restarts only the
Elasticsearch container, verifies persistence, and removes only that probe
index.

## Rollback

For a failed first deployment, stop and remove only the Compose container and
network. Bind-mounted data, credentials, certificates, and EBS remain intact:

```bash
docker compose \
  -f infra/deploy/elasticsearch/compose.yaml \
  -f infra/deploy/elasticsearch/compose.first-run.yaml \
  down --timeout 120
findmnt /srv/elasticsearch
```

Do not use `down -v`, delete `/srv/elasticsearch/data`, recursively change its
ownership, regenerate credentials, or regenerate certificates as a rollback.
After Elasticsearch has written data, **never perform an in-place Elasticsearch
downgrade against that data directory**. Roll forward with the same or a
supported newer version. Data rollback requires a reviewed Elasticsearch
snapshot restore or restoration of an EBS snapshot to a separate volume; never
overwrite the current volume during diagnosis.

For diagnostics:

```bash
docker compose -f infra/deploy/elasticsearch/compose.yaml ps
docker compose -f infra/deploy/elasticsearch/compose.yaml logs --tail 200 elasticsearch
systemctl status elasticsearch-data-volume.service --no-pager
findmnt /srv/elasticsearch
```

The application must use a least-privilege service account or API key and trust
`ca.crt`; never configure it with the `elastic` administrator account. Plan TLS
rotation before the 397-day server certificate expires and establish ongoing
Elasticsearch or EBS snapshot protection.
