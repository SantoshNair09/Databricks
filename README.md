# CI sandbox: GitHub Actions → AWS OIDC → Secrets Manager → APIs + Databricks

A personal, disposable copy of a client CI setup. Everything is Terraform plus
GitHub Actions, and it is destroyed with two `terraform destroy` commands.

```
GitHub Actions (environment "dev")
  └─ AWS OIDC (no stored AWS keys) ─► IAM role  sandbox-gha-ci
       └─ secretsmanager:GetSecretValue on exactly 3 secrets
            ├─ sandbox-oldapi/ci      {api_url, username, password} ─► 1) old API, Basic auth
            ├─ sandbox-newapi/ci      {api_url, pat}                ─► 2) new API, Bearer PAT
            └─ sandbox-databricks/ci  {client_id, client_secret}    ─► 3) Databricks OAuth M2M
                                                                       current-user me + jobs run-now
```

GitHub environment secrets hold only the role ARN and the secret **names**. The
values live in AWS Secrets Manager.

| Path | What it holds |
|---|---|
| `bootstrap/` | S3 state bucket: versioned, SSE encrypted, TLS only, native S3 locking. Its own state is local. |
| `infra/` | OIDC provider, IAM role and policy, the 3 secrets, the Databricks SP, its secret, the job and permissions, the GitHub env, its secrets and variables. |
| `.github/workflows/run.yml` | The CI run (workflow_dispatch, or a push to `test`). |
| `.github/workflows/newapi-check.yml` | New API payload and schema validation (see *New API validation*). |
| `newapi/` | Validation notebook, endpoint config and expected schemas. |
| `notebooks/hello_job.py` | The job notebook: prints `hello` and the current user. |
| `notebooks/test_api.py` | Tests the new API from Databricks using a secret scope, without GitHub. |

Defaults: region `eu-west-1`, repo `SantoshNair09/Databricks`, workspace
`https://dbc-6e3e479e-ef8f.cloud.databricks.com`, prefix `sandbox-`. Change
them in `bootstrap/terraform.tfvars` and `infra/terraform.tfvars`. Both files
are gitignored; the `*.example` copies are committed.

---

## Prerequisites

- Terraform >= 1.11 (`brew install hashicorp/tap/terraform`), AWS CLI v2, `gh`, Databricks CLI, `jq`.
- **AWS**: a profile (`default`) allowed to manage IAM roles and OIDC providers, Secrets Manager and S3.
- **GitHub**: `gh auth login` with `repo` scope. Terraform reads the token from `GITHUB_TOKEN`:
  ```bash
  export GITHUB_TOKEN="$(gh auth token)"   # per shell; never written to disk or state
  ```
  ⚠️ The repo is **private**. Environment secrets on private repos need
  **GitHub Pro / Team / Enterprise**. On the Free plan, creating the `dev`
  environment fails. Either upgrade, or make the repo public (fine for a
  sandbox, since no secrets are in the repo).
- **Databricks**: CLI profile `DEFAULT` logged in as a **workspace admin**
  (`databricks auth login --host https://dbc-6e3e479e-ef8f.cloud.databricks.com`).
  The workspace needs **serverless jobs compute** enabled, because the job has no cluster.
- **Databricks account ID** in `infra/terraform.tfvars` (`databricks_account_id`). It isn't a secret;
  `databricks auth describe` shows it. Terraform uses it to grant you the *Service Principal: User*
  role on the CI SP (`databricks_access_control_rule_set`). Databricks requires that role before a
  job can `run_as` an SP, and being a workspace admin isn't enough.

### Does the SP OAuth secret need the account-level provider on AWS?

**Not any more.** Older provider versions could create
`databricks_service_principal_secret` only through the account-level provider
(`accounts.cloud.databricks.com` plus an account ID). Recent versions (this
repo locks v1.148) also create it through the workspace API when you are a
workspace admin. That is what this repo does: no account ID or account
login is needed. If apply ever refuses it, see *Troubleshooting*.

---

## Step 1: Bootstrap the state bucket (once)

```bash
terraform -chdir=bootstrap init
terraform -chdir=bootstrap plan -out=tfplan
terraform -chdir=bootstrap apply tfplan
```
**Verify:** `aws s3api get-bucket-versioning --bucket sandbox-tfstate-<ACCOUNT_ID>-eu-west-1`
returns `"Status": "Enabled"`.

## Step 2: Apply infra

```bash
terraform -chdir=bootstrap output -raw backend_hcl > infra/backend.hcl
export GITHUB_TOKEN="$(gh auth token)"
terraform -chdir=infra init -backend-config=backend.hcl
terraform -chdir=infra plan -out=tfplan        # expect: 27 to add
terraform -chdir=infra apply tfplan
```
**Verify:**
- `terraform -chdir=infra output` shows the role ARN, secret names and job ID.
- `aws s3 ls s3://<bucket>/sandbox-ci/` shows `infra.tfstate`.
- GitHub → Settings → Environments → `dev`: 4 secrets, 3 variables, branches `test`, `main`.
- Databricks → Workflows: job `sandbox-ci-hello`, run as `sandbox-ci-sp`.
- `aws iam get-role --role-name sandbox-gha-ci --query Role.AssumeRolePolicyDocument`:
  the `sub` is exactly `repo:SantoshNair09@64711844/Databricks@1503572663:environment:dev`.
  This repo uses GitHub's **immutable OIDC subject** (owner and repo IDs included).
  Check yours with `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`.
  If `use_immutable_subject` is false, set `github_oidc_immutable_subject = false`.

## Step 3: Set the old/new API secret values (AWS CLI)

Terraform created the secrets with `CHANGE_ME` placeholders and ignores later
changes, so these values **never reach Terraform state**. Values are typed at
hidden prompts and passed through a private temp file (mode 600, deleted
straight away), so they stay out of shell history and the process list.
AWS CLI v2 on macOS can't read `file:///dev/stdin`, which is why piping isn't
used. The prompts use zsh syntax.

```zsh
export AWS_PROFILE=default AWS_REGION=eu-west-1
# Helper: write JSON from stdin to a 600-mode temp file, call put-secret-value, delete the file.
put_secret() { local t; t=$(umask 077; mktemp); cat > "$t"
  aws secretsmanager put-secret-value --cli-input-json "file://$t" --query VersionId --output text
  rm -f "$t"; }

# --- Old API (Basic auth) ------------------------------------------------
# httpbin checks the user/pass given in its URL path, so they're part of api_url.
# Use letters/digits only for the stand-in values, e.g. from: openssl rand -hex 16
read -r  "OLD_USER?Old API username: "
read -rs "OLD_PASS?Old API password: "; echo
jq -n --arg id sandbox-oldapi/ci --arg u "$OLD_USER" --arg p "$OLD_PASS" \
  '{SecretId:$id, SecretString:({api_url:("https://httpbin.org/basic-auth/"+$u+"/"+$p), username:$u, password:$p}|tojson)}' \
| put_secret
unset OLD_USER OLD_PASS

# --- New API (Bearer PAT) ------------------------------------------------
# Real token check: a GitHub fine-grained PAT (public repos read-only, no permissions,
# short expiry) against https://api.github.com/user -> 200 with token, 401 without.
# Or https://httpbin.org/bearer, which accepts ANY token.
read -rs "NEW_PAT?New API PAT: "; echo
jq -n --arg id sandbox-newapi/ci --arg url "https://api.github.com/user" --arg t "$NEW_PAT" \
  '{SecretId:$id, SecretString:({api_url:$url, pat:$t}|tojson)}' \
| put_secret
unset NEW_PAT
```
**Verify** (prints key names only, not values):
```bash
for s in sandbox-oldapi/ci sandbox-newapi/ci sandbox-databricks/ci; do
  echo "$s: $(aws secretsmanager get-secret-value --secret-id $s --query SecretString --output text | jq -c keys)"
done
```
**Rotate:** run the same command again. `AWSCURRENT` moves to the new value,
and the next workflow run uses it. Terraform shows no diff.

## Step 4: Run the workflow

```bash
git checkout -b test
git add -A && git commit -m "CI sandbox"
git push -u origin test           # push to "test" triggers run.yml
# or later, without a push:  gh workflow run run.yml --ref test
gh run watch                      # or: gh run list --workflow run.yml
```

### Reading the results

The run's **Summary** page shows three lines: the old API status, the new API status and the Databricks run result.

| Step | Success | Typical failure |
|---|---|---|
| Configure AWS credentials | role assumed | `Not authorized to perform sts:AssumeRoleWithWebIdentity`: the token's `sub` doesn't match the trust policy (immutable vs legacy format, wrong repo, or the job isn't in env `dev`) |
| Read CI secrets | env vars set (values masked) | `AccessDenied`: secret name mismatch |
| 1) Old API | `Old API HTTP status: 200` | `401`: wrong user or password, or `CHANGE_ME` still set |
| 2) New API | `New API HTTP status: 200` | `401`: missing or empty PAT |
| 3) Databricks | `current-user me` JSON, run `result_state: SUCCESS`, notebook output `hello` | `invalid_client`: bad SP secret. `PERMISSION_DENIED`: missing CAN_MANAGE_RUN |

Secret-derived values show as `***`. That includes the SP's user name, which is
its client_id. Each step fails when the status isn't 200 or the run isn't
`SUCCESS`. The run page link is printed, so you can see the output in Databricks.

---

## Swapping in a real API

The URLs live in the secrets, so no code or Terraform changes are needed:

1. Re-run the Step 3 command with the real values, for example
   `--arg url "https://api.client.example/v1/health"`, and the real user, password or PAT.
   For the old API, `api_url` is the endpoint to call; the user and password go in
   the Basic header. Drop the httpbin-style path.
2. If the real API is restricted to certain IPs, GitHub-hosted runners won't reach it.
   You'd need a self-hosted runner or a larger runner with static IPs.
3. Credentials containing `"` or `\` would break curl's `-K` config; escape them, or switch to `--netrc-file`.

---

## Notebook test (new API from Databricks, no GitHub)

The notebook goes in your **home folder**, not `/Shared/sandbox-ci`. Terraform owns
that folder, and an extra notebook in it would block `terraform destroy`.

```bash
export AWS_PROFILE=default AWS_REGION=eu-west-1
ME=$(databricks current-user me -o json | jq -r .userName)

# 1. Scope (Databricks-backed; you get MANAGE on it as the creator)
databricks secrets create-scope sandbox-api

# 2. Copy URL + PAT from AWS Secrets Manager into the scope - piped, never printed
aws secretsmanager get-secret-value --secret-id sandbox-newapi/ci --query SecretString --output text \
  | jq -j .api_url | databricks secrets put-secret sandbox-api newapi-url
aws secretsmanager get-secret-value --secret-id sandbox-newapi/ci --query SecretString --output text \
  | jq -j .pat     | databricks secrets put-secret sandbox-api newapi-pat
#    (or type it yourself: databricks secrets put-secret sandbox-api newapi-pat   -> hidden prompt)

# 3. Import the notebook
databricks workspace mkdirs "/Users/$ME/sandbox-ci"
databricks workspace import "/Users/$ME/sandbox-ci/test_api" --file notebooks/test_api.py \
  --language PYTHON --format SOURCE --overwrite

# 4. Run it once on serverless (no job is created), then read its output
jq -n --arg p "/Users/$ME/sandbox-ci/test_api" \
  '{run_name:"sandbox-notebook-api-test", tasks:[{task_key:"test_api", notebook_task:{notebook_path:$p}}]}' \
  | databricks jobs submit --json @/dev/stdin -o json > /tmp/nb_run.json
databricks jobs get-run-output "$(jq -r '.tasks[0].run_id' /tmp/nb_run.json)" -o json | jq -r .notebook_output.result
```
Expected output: `{"with_token": 200, "without_token": 401}`. You can also open the notebook in
the UI, attach **Serverless**, and run all. `dbutils.secrets` shows `[REDACTED]`
if the PAT is ever printed. Rotating the PAT in AWS does **not** update the scope;
re-run step 2 after rotating.

### Explore a payload's schema (`notebooks/explore_api_schema.py`)

This uses the same `sandbox-api` scope. It calls the API, plus any extra URLs (same token),
and shows the status, the **inferred schema** (tree and DDL, merged across all rows), the
data as a table, and a flattened view. It can also append the raw JSON to a Delta table.
```bash
databricks workspace import "/Users/$ME/sandbox-ci/explore_api_schema" --file notebooks/explore_api_schema.py \
  --language PYTHON --format SOURCE --overwrite
```
Open it, attach **Serverless**, and fill the `extra_urls` widget, for example
`https://api.github.com/repos/SantoshNair09/Databricks,https://api.github.com/repos/SantoshNair09/Databricks/commits?sha=test`.
Then run all. Workspace output is private, so showing the full payload there is fine. Don't do that in the public CI logs.

---

## New API validation: the OneStream pattern (`newapi-check.yml`)

GitHub Actions handles the secret; a Databricks notebook validates the payload and schema.
`run.yml` (the stand-in for the existing DayForce workflow) is untouched.

```
newapi-check.yml (env dev)
 ├─ OIDC → AWS → read PAT (sandbox-newapi/ci) + SP creds (sandbox-databricks/ci)
 ├─ smoke test: curl base_url + first endpoint path → status code only
 ├─ PAT → Databricks secret scope sandbox-newapi-ci (stdin; never a job parameter)
 ├─ deploy newapi/ → /Shared/sandbox-newapi-ci/current (notebook + config + schemas)
 ├─ one-time serverless run of validate_api (as the SP), poll until done
 └─ report checks + schema diff (names/types only); upload inferred schemas in baseline mode
```

| File | Purpose |
|---|---|
| `newapi/config/endpoints.json` | Auth header format, and one entry per endpoint: path, method, `records_path`, `required_fields`, `min_records`, `schema_file`. **To add APIs 2 and 3, add entries here.** |
| `newapi/validate_api.py` | Notebook: HTTP and payload checks, schema inference (`schema_of_json_agg`), comparison with the schema file. |
| `newapi/schemas/<endpoint>.json` | Reviewed expected schema (field → type). See `newapi/schemas/README.md` for the diff rules. |
| `infra/newapi.tf` | Secret scope with SP WRITE, the deploy folder with SP CAN_MANAGE, and env vars `NEWAPI_BASE_URL`, `DBX_NEWAPI_SCOPE`, `DBX_NEWAPI_WORKSPACE_DIR`. |

```bash
gh workflow run newapi-check.yml --ref test -f endpoint=user_profile -f mode=baseline   # 1. infer
gh run download <run-id> -n newapi-schemas -D newapi/schemas                            # 2. review + commit
gh workflow run newapi-check.yml --ref test                                             # 3. validate (default)
```
A push to `test` that changes `newapi/**` also runs it in validate mode, for all endpoints.

**To swap in OneStream:**
- Set `newapi_base_url` in tfvars, or set the env var directly.
- Point `NEW_API_SECRET_NAME` at the admin's secret. Its JSON must have a `pat` key, or change the alias in the workflow.
- Adjust `auth` in the config if OneStream doesn't use `Bearer`.
- Replace the endpoint entries, then run a baseline.
- Note that GitHub-hosted runners **and** Databricks serverless both need network access to OneStream.

---

## What ends up in Terraform state (in plain text)

The state is in the S3 bucket (SSE encrypted, TLS only, private). Anyone who can read the state can read:

| Item | Sensitive? |
|---|---|
| Databricks SP **client_secret**, in `databricks_service_principal_secret.ci` **and** `aws_secretsmanager_secret_version.databricks` | **Yes.** Unavoidable when Terraform creates the secret. Old copies remain in noncurrent state versions for up to 30 days. |
| SP client_id (application ID) | Low |
| Old/new API secret versions | Only the `CHANGE_ME` placeholders. Real values set with the CLI are never read into state. |
| GitHub env secrets (role ARN, secret names) and variables | No. Identifiers only. |
| AWS keys, GitHub token, Databricks token | **Not stored.** Providers read them from your local CLI or env at runtime. |

`bootstrap/terraform.tfstate` is local and gitignored. It holds only bucket settings.

## Cost

Near zero: Secrets Manager costs $0.40 per secret per month, prorated, so about
$1.20/month while it exists. S3 state is cents. Serverless job runs are billed
only while they run, about a minute each. IAM, OIDC and GitHub cost nothing.
Nothing is always on.

---

## Teardown

Destroy in reverse order. **Infra first**, because its state lives in the bootstrap bucket.

```bash
export GITHUB_TOKEN="$(gh auth token)"
terraform -chdir=infra destroy          # IAM, OIDC provider, secrets (deleted immediately, no recovery window), Databricks SP, job, notebook, GitHub env
databricks secrets delete-scope sandbox-api                     # manual: notebook test scope (if created)
databricks workspace delete "/Users/$(databricks current-user me -o json | jq -r .userName)/sandbox-ci" --recursive   # manual: notebook test folder
terraform -chdir=bootstrap destroy      # state bucket, including all versions (force_destroy = true)
```
Manual cleanup:
```bash
git push origin --delete test                                   # the test branch
# GitHub PAT used as the new-API stand-in: delete it at https://github.com/settings/personal-access-tokens
gh run list --workflow run.yml --json databaseId -q '.[].databaseId' | xargs -n1 gh run delete   # optional: run logs
rm -rf infra/.terraform infra/backend.hcl infra/tfplan bootstrap/.terraform bootstrap/terraform.tfstate* bootstrap/tfplan
```
**Verify nothing is left:**
```bash
aws secretsmanager list-secrets --query "SecretList[?starts_with(Name,'sandbox-')].Name"
aws iam list-open-id-connect-providers ; aws iam get-role --role-name sandbox-gha-ci   # role: NoSuchEntity
aws s3 ls | grep sandbox-tfstate
databricks service-principals list | grep sandbox-ci-sp
```

---

## Troubleshooting

- **Creating the `dev` environment fails with 422 / not available**: you're on a private repo with GitHub Free (see Prerequisites).
- **The SP secret is refused at workspace level**: add an account-level provider
  (`host = "https://accounts.cloud.databricks.com"`, `account_id = …`, `profile = <account profile>`),
  log in with `databricks auth login --host https://accounts.cloud.databricks.com --account-id <id>`,
  and put `provider = databricks.account` on `databricks_service_principal_secret`.
- **The job fails because no serverless compute is available**: enable serverless
  jobs in the workspace, or add a `new_cluster` with the smallest single-node type to the task.
- **The OIDC provider already exists** (EntityAlreadyExists): set `create_oidc_provider = false` in `infra/terraform.tfvars`.
- **A future plan wants to create `aws_secretsmanager_secret_version.*_seed`**: the placeholder version
  was purged, which only happens after more than 100 rotations. **Don't apply**; it would make `CHANGE_ME` current again.
  Run `terraform -chdir=infra state rm aws_secretsmanager_secret_version.oldapi_seed` (or `newapi_seed`) instead.
