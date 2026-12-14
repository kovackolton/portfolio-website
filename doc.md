 # GitHub Actions deployment to the existing GCP e2-small VM

This pipeline builds on GitHub-hosted runners and deploys finished images to your existing Linux VM. The VM never runs npm install, Next.js compilation, Go compilation, or a self-hosted Actions runner.

Pushes to `main` test, publish, and deploy. Pushes to `develop` and pull requests targeting either branch test/build without publishing or accessing GCP. Your local checkout was on `develop` when this was created: merge into `main` when ready to release. Manual runs deploy only when the selected branch is `main`. If you deliberately choose a different production branch, update all main-branch checks in the workflow, the GitHub environment branch rules, and the federation condition below.

## What was added

| File | Purpose |
| --- | --- |
| `.github/workflows/deploy.yml` | Go tests (including isolated PostgreSQL queue tests), vet, Docker builds, GHCR publication, GCP deployment |
| `deploy/compose.production.yml` | Production-only configuration with images, health checks, restart policies, bounded logs, and existing external volumes |
| `scripts/deploy.sh` | Pulls exact image digests, switches the existing stack, checks health, and records rollback images |

Flow: GitHub → GitHub Container Registry (GHCR) → authenticated IAP SSH tunnel → Docker Compose on the VM.

Authentication uses GitHub OIDC / Google Workload Identity Federation. You do not create a service-account JSON key, upload an SSH private key, or open SSH to GitHub runner IP ranges. The deployment identity has sudo on this VM, so protect pushes to main and access to the production environment accordingly. [Federation reference](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines), [IAP reference](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding)

## 1. Inspect the currently running VM before switching deployment methods

SSH into the VM with your existing access. Run these **on the VM**:

```bash
pwd
sudo docker compose ls
sudo docker ps --format '{{.Names}}'
sudo docker volume ls
sudo docker inspect portfolio-website-db-1 --format '{{range .Mounts}}{{println .Name .Destination}}{{end}}'
sudo docker inspect portfolio-website-caddy-1 --format '{{range .Mounts}}{{println .Name .Source .Destination}}{{end}}'
```

Adjust container names if yours differ. From your screenshot, the existing Compose project is `portfolio-website`. Expected named volumes from the earlier deployment are:

```text
portfolio-website_postgres-data
portfolio-website_caddy-data
portfolio-website_caddy-config
```

Record the absolute directory containing your working `.env` and `Caddyfile` (for example `/home/kovackolton/portfolio-website`). This is `GCP_DEPLOY_PATH`. Do not use an empty new directory: the pipeline deliberately requires your existing configuration and volumes rather than creating an empty database.

If volume names differ, add the real names to the **VM's existing `.env`**:

```dotenv
POSTGRES_VOLUME_NAME=actual_database_volume_name
CADDY_DATA_VOLUME_NAME=actual_caddy_data_volume_name
CADDY_CONFIG_VOLUME_NAME=actual_caddy_config_volume_name
```

Before the first deployment, make a PostgreSQL backup with your current Compose configuration and keep it outside the VM:

```bash
sudo docker compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc -f /tmp/before-ci.dump'
sudo docker compose cp db:/tmp/before-ci.dump ~/before-ci.dump
```

Your production `.env` must keep the existing PostgreSQL credentials. Changing POSTGRES_PASSWORD in a file does not change an initialized database user's password. It must also contain the exact `PUBLIC_ORIGIN=https://YOUR_DOMAIN` without a trailing slash, plus your admin and Brevo settings. The production configuration forces secure cookies.

The `Caddyfile` must proxy to `web:3000`, not `localhost:3000`. Keep the working domain/TLS configuration. CI does not overwrite this file or the `.env`.

Docker Engine and the Compose plugin must already be installed. Enable Docker at boot:

```bash
sudo systemctl enable --now docker
sudo docker compose version
sudo docker image inspect postgres:17-alpine redis:7-alpine caddy:2-alpine >/dev/null
```

If one of those three base images is absent, pull it during this setup. Deployments pull only the two application images. No deployment runs `down -v`, prunes images, or deletes volumes. There can still be brief downtime while containers are replaced; this is a single-VM deployment, not a zero-downtime cluster.

## 2. Create GCP authentication (run once in Google Cloud Shell)

Open Cloud Shell in the GCP console. The following commands use **Bash**, not Windows PowerShell. Replace the placeholders, keeping this shell open through the setup.

```bash
export PROJECT_ID='your-gcp-project-id'
export VM_NAME='portfolio-vm'
export ZONE='us-central1-a'
export GITHUB_OWNER='your-github-user-or-organization'
export GITHUB_REPO='your-repository-name'

# Numeric GitHub IDs, from https://api.github.com/repos/OWNER/REPO
export REPOSITORY_ID='123456789'
export OWNER_ID='987654321'

gcloud config set project "$PROJECT_ID"
export PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
export DEPLOY_SA="portfolio-deploy@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud services enable compute.googleapis.com iam.googleapis.com \
  iamcredentials.googleapis.com sts.googleapis.com iap.googleapis.com

gcloud iam service-accounts create portfolio-deploy \
  --display-name='Portfolio GitHub deployment'

gcloud iam workload-identity-pools create github-portfolio \
  --location=global --display-name='Portfolio GitHub Actions'

gcloud iam workload-identity-pools providers create-oidc github \
  --location=global \
  --workload-identity-pool=github-portfolio \
  --issuer-uri='https://token.actions.githubusercontent.com' \
  --attribute-mapping='google.subject=assertion.sub,attribute.repository_id=assertion.repository_id,attribute.repository_owner_id=assertion.repository_owner_id' \
  --attribute-condition="assertion.repository_id == '${REPOSITORY_ID}' && assertion.repository_owner_id == '${OWNER_ID}' && assertion.ref == 'refs/heads/main'"

gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" \
  --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github-portfolio/attribute.repository_id/${REPOSITORY_ID}"
```

Use numeric IDs for the trust restriction, not just reusable repository names. For a private repository, obtain its numeric IDs from the authenticated GitHub API or GitHub CLI (`gh api repos/OWNER/REPO --jq '{repository_id: .id, owner_id: .owner.id}'`). Allow a few minutes for IAM changes to propagate. If a resource already exists, inspect/reuse it rather than recreating it.

## 3. Allow the deployment account to reach this VM

Still in **Cloud Shell**:

```bash
gcloud compute instances add-iam-policy-binding "$VM_NAME" --zone="$ZONE" \
  --member="serviceAccount:${DEPLOY_SA}" --role=roles/compute.osAdminLogin

```

Grant the IAP role on the VM's **IAP tunnel resource**, not its Compute Engine IAM policy. `gcloud compute instances add-iam-policy-binding` does not support `roles/iap.tunnelResourceAccessor` and returns HTTP 400 for that role.

1. In the GCP console, select the same project and open **Security → Identity-Aware Proxy → SSH and TCP Resources** ([IAP console](https://console.cloud.google.com/security/iap)).
2. Select only your portfolio VM, then open **Show info panel → Add principal**.
3. Enter the deployment service-account email. In Cloud Shell, `printf '%s\n' "$DEPLOY_SA"` shows the value.
4. Select **Cloud IAP → IAP-Secured Tunnel User** (`roles/iap.tunnelResourceAccessor`).
5. Add a condition titled `ssh-only` with expression `destination.port == 22`, then save.

This keeps tunnel access scoped to the selected VM. The condition restricts it to SSH. See [Google's specific-VM IAP instructions](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding#grant_access_to_a_specific_vm).

Continue in the same Cloud Shell terminal:

```bash

# gcloud SSH needs project/instance metadata discovery.
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${DEPLOY_SA}" --role=roles/compute.viewer

gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${DEPLOY_SA}" --role=roles/serviceusage.serviceUsageConsumer

# If the VM has an attached service account, OS Login requires permission to use it.
VM_SA="$(gcloud compute instances describe "$VM_NAME" --zone="$ZONE" --format='value(serviceAccounts.email)')"
if [ -n "$VM_SA" ]; then
  gcloud iam service-accounts add-iam-policy-binding "$VM_SA" \
    --member="serviceAccount:${DEPLOY_SA}" --role=roles/iam.serviceAccountUser
fi

# Mark only this VM as a target for the IAP SSH rule.
gcloud compute instances add-tags "$VM_NAME" --zone="$ZONE" --tags=portfolio-iap
NETWORK_URL="$(gcloud compute instances describe "$VM_NAME" --zone="$ZONE" --format='value(networkInterfaces[0].network)')"
NETWORK_NAME="${NETWORK_URL##*/}"
gcloud compute firewall-rules create portfolio-ssh-from-iap \
  --network="$NETWORK_NAME" --direction=INGRESS --action=ALLOW \
  --rules=tcp:22 --source-ranges=35.235.240.0/20 --target-tags=portfolio-iap
```

Check that your own administrator account has OS Login access (normally covered by an appropriate project role) before enabling OS Login. Enabling it changes how SSH users/keys are managed; retain your current session while testing access in another session.

```bash
gcloud compute instances add-metadata "$VM_NAME" --zone="$ZONE" \
  --metadata=enable-oslogin=TRUE

gcloud compute ssh "$VM_NAME" --zone="$ZONE" --tunnel-through-iap
```

This verifies your administrator's access, not the GitHub account's access. The workflow verifies the latter. The deployment service account normally gets its own OS Login Unix username; you do not need to predict it or grant it ownership of your existing app folder because the remote script runs via sudo. Existing home directories/data remain in place.

Keep ports 80/443 available for Caddy. IAP requires only the specific port-22 rule above, not public SSH access from all IPs. Do not remove an existing SSH rule until both your administrator access and CI deployment work through IAP. No VM machine-type change is performed by this workflow.

## 4. Add GitHub environment variables

In the GitHub repository, open **Settings → Environments → New environment**, and create `production`. Add the following **environment variables** (not application secrets):

| Variable | Example/value |
| --- | --- |
| `GCP_PROJECT_ID` | Your project ID |
| `GCP_VM_NAME` | `portfolio-vm` |
| `GCP_ZONE` | `us-central1-a` |
| `GCP_DEPLOY_PATH` | Existing absolute app directory from step 1 |
| `COMPOSE_PROJECT_NAME` | `portfolio-website` (must match existing containers/volume names) |
| `GCP_DEPLOY_SERVICE_ACCOUNT` | `portfolio-deploy@PROJECT_ID.iam.gserviceaccount.com` |
| `GCP_WORKLOAD_IDENTITY_PROVIDER` | `projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github-portfolio/providers/github` |

Configure this environment to allow deployments from `main`. Required reviewers are optional if supported by your GitHub plan. Protect main using branch rules and required CI checks as appropriate.

You do **not** add the VM's `.env`, SMTP password, database password, a Google JSON key, or an SSH private key to GitHub. GitHub automatically supplies the per-job `GITHUB_TOKEN`, and the workflow requests the permissions needed to publish/pull its packages. [GitHub token documentation](https://docs.github.com/en/actions/security-for-github-actions/security-guides/automatic-token-authentication)

## 5. Container registry setup

Images are published as:

```text
ghcr.io/YOUR_OWNER/YOUR_REPOSITORY-api:COMMIT_SHA
ghcr.io/YOUR_OWNER/YOUR_REPOSITORY-web:COMMIT_SHA
```

The owner/repo path is lowercased automatically. Deployment uses the **digest** returned by each build, not a moving latest tag. You can leave these packages private. On the first push, GitHub normally links new packages to the repository via the workflow token and image source label. If packages already exist, grant this repository Actions read/write access in each package's settings. Organizational policy must permit package publication. [GHCR reference](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry)

The deploy job pipes its short-lived read-authorized GitHub token through the SSH tunnel into docker login. A temporary Docker configuration is removed when the remote script exits. No persistent registry PAT is required on the VM.

## 6. First deployment

Commit the workflow, production Compose configuration, deployment script, `.gitattributes`, documentation, and ignore-file changes to your repository, then push to main. Do not commit the root `.env`, database dumps, source archives, or generated credentials. The existing local `portfolio.dump` and `portfolio-source.tar.gz` are now ignored; ignore rules do not untrack files that were already committed.

In GitHub → **Actions → Test, build, and deploy portfolio**, watch:

1. **test-api** runs tests/vet with a disposable PostgreSQL service. Integration tests use a temporary schema and dummy data, not your production database or SMTP credentials.
2. **build** builds linux/amd64 images on GitHub and pushes them to GHCR. The frontend production build performs TypeScript checks.
3. **deploy** authenticates to GCP, copies only the deployment files, and pulls both application images before replacing containers.
4. Compose waits for DB/Redis/API/frontend health. The script checks Next's API proxy and validates Caddy's configuration.

The standalone production file is copied into your existing app directory as `compose.production.yml`. Original `docker-compose.yml` and `docker-compose.override.yml` remain untouched but are **not used by CI**. The exact existing project name is passed explicitly, so Compose updates the same services. After migration, avoid running the old source-build Compose command for production updates: use this workflow or the production commands below.

Verify your real domain, admin login/project edits, health dashboard, and a contact submission after the first deployment. Health checks cover the internal path; they do not prove external DNS/TLS or inbox delivery. This workflow has been prepared locally, but its first real GCP deployment requires your account configuration.

## 7. Production commands after switching

Run **on the VM**, substituting the real path/project name. Do not print docker compose config without --quiet, because resolved configuration includes credentials.

```bash
cd /YOUR/EXISTING/APP/DIRECTORY

sudo docker compose --project-name portfolio-website \
  --env-file .env --env-file .deploy/current.env \
  -f compose.production.yml ps

sudo docker compose --project-name portfolio-website \
  --env-file .env --env-file .deploy/current.env \
  -f compose.production.yml logs --tail=100 api web caddy

free -h
sudo docker stats --no-stream
```

To apply an SMTP/admin environment change on the VM after editing `.env`:

```bash
sudo docker compose --project-name portfolio-website \
  --env-file .env --env-file .deploy/current.env \
  -f compose.production.yml up -d --no-build --pull never --wait
```

Use `--pull never` because image digests are already local and the deployment token is no longer retained. A manual operation needing a new private image pull requires a new registry login or another workflow run.

## 8. Failures and rollback

Failed health checks make the workflow fail; **there is no automatic rollback**. An unsuccessful rollout can leave some new containers running. Inspect Actions/VM logs immediately. Before changing containers, the script records their actual image IDs in `.deploy/previous.env` and keeps the prior production Compose file in `.deploy/previous-compose.yml`. It does not delete old images.

To restore those images without rebuilding or registry access:

```bash
cd /YOUR/EXISTING/APP/DIRECTORY
sudo env DEPLOY_PATH="$PWD" docker compose --project-name portfolio-website \
  --env-file .env --env-file .deploy/previous.env \
  -f .deploy/previous-compose.yml up -d --no-build --pull never --wait
```

If successful, copy previous.env to current.env and previous-compose.yml to compose.production.yml so subsequent manual status/update commands describe the restored release:

```bash
sudo cp .deploy/previous.env .deploy/current.env
sudo cp .deploy/previous-compose.yml compose.production.yml
```

Image rollback does **not** reverse database schema changes or recreate missing data. Keep migrations backward-compatible and maintain independent backups. This app's current startup SQL adds columns idempotently. Retain at least the running and previous image versions when cleaning disk space; do not use prune -a indiscriminately or delete named volumes.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| WIF/permission denied | Numeric repository/owner IDs, main-branch condition, provider path uses project NUMBER, service-account workloadIdentityUser binding, IAM propagation |
| IAP connection failure | IAP API, VM zone/name, VM network/tag, ingress from 35.235.240.0/20 to port 22, guest SSH service |
| SSH/sudo denied | OS Login metadata, osAdminLogin on the VM, compute.viewer discovery permissions, serviceAccountUser on the attached VM service account |
| Registry denied | Package linked to this repo, repository Actions permissions on both packages, organization package policy |
| Missing configuration/volumes | Existing absolute GCP_DEPLOY_PATH, Compose project name, .env/Caddyfile, external volume names |
| Database password error | Preserve initialized PostgreSQL credentials; changing .env alone does not change the DB password |
| Site works but POST/login fails | PUBLIC_ORIGIN exactly matches canonical HTTPS domain; Caddy redirects www consistently |
| Mail not arriving | Brevo credentials/sender, queued retry status, provider logs; deployment does not send a test email |
| Failure after rollout | Check VM logs and use manual rollback above; a successful image build does not guarantee runtime health |

GitHub-hosted runner minutes, package storage/bandwidth, and any GCP usage remain subject to your plans. IAP/WIF do not require a larger VM; no compiler or CI agent is installed on the e2-small. Your database, Redis, and email worker continue running on the existing VM.
