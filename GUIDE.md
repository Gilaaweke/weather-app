# Architecture and security guide

For the developer and DevOps engineer building this service.

## Rules before you write code

1. No secrets in Git, images or pipeline variables.
2. Every component gets only the permissions its job needs.
3. Nothing reaches production except through a pull request and the pipeline.
4. If it is not in code, it does not exist.
5. Keep it small. Add a tool only when you can name the problem it solves.

## Decisions

| Decision | Why | Alternative and when to choose it |
|---|---|---|
| EKS Auto Mode | AWS runs nodes, load balancing and core add-ons, so there is less to patch | Managed node groups when you need node-level control or want to avoid the Auto Mode fee |
| RDS PostgreSQL | History is structured time data; backups and failover are managed | DynamoDB for very large scale with simple key lookups |
| Database outside the cluster | Running stateful databases in Kubernetes adds operational risk | Operator such as CloudNativePG if portability matters |
| CronJob collects, API only reads | External API calls do not depend on user traffic; the internet-facing part cannot write | Queue and workers when there are thousands of locations |
| IAM database login | Tokens expire after 15 minutes; no app password to leak or rotate | Secrets Manager passwords with rotation |
| Pod Identity, one role per job | A compromised API pod cannot write data or read the admin secret | IRSA |
| GitHub OIDC | No long-lived AWS keys | None worth taking |
| Terraform apply by an admin | Keeps broad permissions away from CI | Separate infrastructure pipeline with a reviewed plan (next step) |
| Trivy and Bandit | Two tools cover code, dependencies, secrets, IaC and images | CodeQL, Gitleaks (history scan), DAST |
| Actions pinned by commit SHA | Tags can be moved; this happened to trivy-action in March 2026 | None |
| Plain YAML | Easy to read | Helm or Kustomize when there is a second environment |

## Threats and controls

| Threat | Control |
|---|---|
| SQL injection | Parameterized queries, city allow-list, bounded `hours` |
| Cross-site scripting | `textContent` only, Content-Security-Policy |
| Server-side request forgery | The collector calls one fixed URL; no user input |
| Compromised container | Non-root, read-only filesystem, no capabilities, restricted Pod Security |
| Lateral movement | Default-deny ingress NetworkPolicy, database reachable from the cluster only |
| Data in transit | Database TLS with certificate verification |
| Data at rest | Encrypted RDS, ECR and Terraform state |
| Vulnerable or malicious dependency | Trivy gate, Dependabot, pinned versions |
| Stolen CI credentials | Short-lived role, bound to one repository and environment |

## Availability and scale

- At least two pods of each web service, spread over two zones, with disruption budgets.
- Rolling updates keep capacity; a failed rollout is undone.
- The API scales from 2 to 6 pods on CPU. Auto Mode adds nodes.
- `production = true` gives a standby database in a second zone.
- Data changes every 15 minutes, so a cache (CloudFront) is the cheapest next step for more traffic.
- The API caches read results for 60 seconds in each pod, so data can be up to a minute late. Without the cache,
  a load test exhausted the database connections. Before real load add a connection pool or RDS Proxy: cache misses
  and readiness checks still open a new connection each time.

Recovery: automated backups for 7 days with point-in-time restore. A restore was tested once; repeat it regularly.
Schema changes must stay compatible with the previous version, because rollback does not undo them.

## Monitoring

Container logs and metrics go to CloudWatch. Alarms: no successful collection for 45 minutes, and low
database storage. Test that each alarm really delivers its email: the first test here found that it did not.
Add next: load balancer 5xx and latency, database CPU and connections, pod restarts,
GuardDuty, CloudTrail review.

## Cost

Main items: EKS control plane, Auto Mode nodes, NAT gateway, load balancer, database, logs.
Savings already made: one NAT gateway, small database, single-zone database outside production,
14-day log retention. Check the AWS Pricing Calculator for your region.

## Known gaps (say these out loud)

| Gap | Fix before production |
|---|---|
| HTTP only | Domain, ACM certificate, HTTPS listener, redirect, HSTS |
| No WAF or rate limit | AWS WAF on the load balancer |
| Public EKS API endpoint | Private endpoint and runners inside the VPC |
| Anyone who can deploy to the namespace can use the `migrate` service account, and so read the database admin secret | Run migrations in a separate namespace with its own approval |
| Egress is open for API and collector pods | Egress policies and VPC endpoints |
| One NAT gateway | One per zone |
| Images are not signed | Sign with cosign and verify at admission |
| One environment | Separate AWS accounts for staging and production |
| Open-Meteo free tier is for non-commercial use | Paid plan or another provider |

## How to work

- **Developer:** branch, add a test, open a PR. Never build SQL from strings. Never log tokens.
- **DevOps:** read `terraform plan` before apply. No manual console changes. A security finding is fixed,
  or recorded in `.trivyignore` with a reason and an owner.
- **Incident:** check the alarm, then `kubectl -n weather get pods`, then CloudWatch logs.
  Roll back with `kubectl rollout undo`, then fix through a PR.

**Definition of done:** tests and scans pass, a second person reviewed, it is monitored, and it can be rolled back.
