# Weather App

Current weather and history for five cities. EKS Auto Mode, RDS PostgreSQL, Terraform, GitHub Actions.
Design decisions and guidance: [GUIDE.md](GUIDE.md).

```
user -> ALB -> /     frontend (nginx, 2 pods)
            -> /api  api (FastAPI, 2-6 pods) -> RDS PostgreSQL
           collector (CronJob, every 15 min) -> Open-Meteo, then RDS
```

## Deploy

Needs: AWS CLI (logged in), GitHub CLI (logged in), Terraform 1.11+, kubectl, envsubst.
Running costs money (EKS, NAT gateway, load balancer, database). Set an AWS Budget and tear down after the demo.

Run from the repository root in bash (on Windows use Git Bash).

**1. Get the code**

```bash
git clone https://github.com/Gilaaweke/weather-app.git
cd weather-app
```

**2. Create the Terraform state bucket** (once)

```bash
export AWS_REGION=eu-central-1
STATE_BUCKET="weather-tfstate-$(aws sts get-caller-identity --query Account --output text)"
aws s3api create-bucket --bucket "$STATE_BUCKET" --create-bucket-configuration LocationConstraint=$AWS_REGION
aws s3api put-bucket-versioning --bucket "$STATE_BUCKET" --versioning-configuration Status=Enabled
```

**3. Create the infrastructure** (about 20 minutes)

```bash
export TF_VAR_alert_email="you@example.com"
export TF_VAR_github_subject="$(gh api 'repos/{owner}/{repo}' --jq '"repo:\(.owner.login)@\(.owner.id)/\(.name)@\(.id)"')"
terraform -chdir=terraform init -backend-config="bucket=$STATE_BUCKET" -backend-config="region=$AWS_REGION"
terraform -chdir=terraform plan -out=tf.tfplan
terraform -chdir=terraform apply tf.tfplan
```

The subject format with numeric IDs applies to repositories created after July 15, 2026.
Confirm the subscription email that AWS sends you.

**4. Cluster setup** (once, as admin)

```bash
aws eks update-kubeconfig --name weather
export ADMIN_CIDR="$(curl -s https://checkip.amazonaws.com)/32"
envsubst < k8s/platform.yaml | kubectl apply -f -
```

**5. Connect GitHub and deploy**

```bash
gh api -X PUT 'repos/{owner}/{repo}/environments/production'
terraform -chdir=terraform output -json github_variables |
  python -c 'import json,sys; [print(k, v) for k, v in json.load(sys.stdin).items()]' | tr -d '\r' |
  while read -r key value; do gh variable set "$key" --body "$value"; done
git add -A && git commit -m "Lock provider versions" || true
git push -u origin main
gh run watch
```

In the repository settings, add a required reviewer to the `production` environment and protect `main`
(required PR and `check` job). On a free GitHub plan these need a public repository.

**6. Open the app**

```bash
kubectl -n weather get ingress weather
```

## Tests

```bash
cd app/backend && pip install -r requirements.txt pytest httpx && python -m pytest -q
```

After deployment:

| Check | How | Expected |
|---|---|---|
| Current weather | open the ALB address | five cities |
| History | click a city after 30+ minutes | several rows |
| Self-healing | `kubectl -n weather delete pod -l app=api` one pod at a time | site keeps working |
| Read-only API | `kubectl -n weather get deploy api -o yaml` | `DB_USER: weather_ro` |
| Network policy | `kubectl -n default run t --rm -it --image=curlimages/curl -- curl -m 5 http://api.weather` | times out |
| Alarm | `kubectl -n weather patch cronjob collector -p '{"spec":{"suspend":true}}'` | email after 45 to 75 min |
| Security gate | open a PR that adds a fake private key | `check` fails |

Resume the collector with `"suspend":false`.

## Test results (2026-12-27)

| Test | Result |
|---|---|
| Deploy approval | The run stopped at `Waiting for review` and deployed only after approval |
| Database restore | Point-in-time restore to a new instance; a query found the collected rows |
| Alarm email | Failed at first, fixed (below), then the email arrived |
| Load: 40 concurrent clients, 5 minutes, `GET /api/weather`, one client machine | Before the fix: 1,098 succeeded, 6,887 failed. After: 87,567 succeeded, 0 failed. The autoscaler went from 2 to 5 pods |

Two problems that only testing showed:

- **Load exhausted the database connections** (`too many clients already`). Each request opened a new connection,
  so adding pods made it worse. Fix: the API caches read results for 60 seconds.
- **The alarm fired but no email was sent.** CloudWatch cannot publish to an SNS topic encrypted with the
  AWS-managed key. Fix: a customer managed KMS key.

Not tested: load on `/api/history`, long or distributed load, loss of an availability zone, and the
database storage alarm.

Evidence from these tests:

Deploy approved by a reviewer, then `check` and `deploy` passed:

![Approved pipeline run](docs/test-approval.png)

Load test after the fix, and the autoscaler during it:

![Load test result: 87,567 ok, 0 errors](docs/test-load.png)

![Autoscaler going from 2 to 5 pods](docs/test-hpa.png)

Query against the restored database:

![Restore check output](docs/test-restore.png)

The alarm email (account details removed):

![Alarm email](docs/test-alarm-email.png)

## Verified deployment (2026-12-26)

The site, with current weather and history:

![Site showing current weather and history](docs/site.png)

Pods after a successful pipeline run (the `Error` collector pods are older attempts; later runs succeeded):

![Pods](docs/pods.png)

Autoscaler and alarms:

![HPA and CloudWatch alarms](docs/scaling-alarms.png)

## Tear down

The demo environment is torn down after testing to stop costs, so there is no live URL.

```bash
kubectl -n weather delete ingress weather   # removes the load balancer first
terraform -chdir=terraform destroy
```

Then delete the state bucket in the S3 console.
