# Runbook: build, prove and clean up the exam platform in one sitting

Each phase matches a step of the Word document (Part B of the guidelines). **S1, S2…** mark the screenshots to take;
paste them into the Word doc in that order with one line under each saying what it proves.

Rough time: 3 to 4 hours with 4 people working in parallel (Phase 6 runs alongside the rest).
Rough cost: under 2 USD if you clean up the same day (RDS, ALB, 2 Fargate tasks, 1 t3.micro).

| Who | Phases |
|---|---|
| Person A | 0, 1 (IAM, budget), then Word doc assembly |
| Person B | 3 (GitHub, CI/CD), then 5 (monitoring) |
| Person C | 2 (AWS build), then 4 (Cloudflare) |
| Person D | 6 (pricing calculator and slides) the whole time |

Keep secrets out of screenshots: the `aws/state.env` file, `~/exam-console-passwords.txt`, `~/exam-jump-key.pem`,
`ORIGIN_SECRET` and anything from Secrets Manager. Blur them if they show up.

---

## Phase 0: get the code into GitHub and CloudShell (15 min)

On a laptop (PowerShell or Git Bash), from this `exam-platform` folder:

```bash
git init -b main
git add .
git update-index --chmod=+x aws/*.sh tools/*.sh scripts/*.sh   # Windows does not record the executable bit
git commit -m "Exam platform prototype"
```

Create an empty **public** repository on GitHub named `exam-platform` (no README), then:

```bash
git remote add origin https://github.com/<your-user>/exam-platform.git
git push -u origin main
```

This first push already runs the **test** job in GitHub Actions; the deploy job shows as *skipped* until Phase 3.

Open **AWS CloudShell** in **eu-north-1 (Stockholm)** (us-east-1 is blocked by your account's SCP):

```bash
git clone https://github.com/<your-user>/exam-platform.git && cd exam-platform
nano aws/config.env          # set ALERT_EMAIL and GITHUB_REPO, save with Ctrl+O, Enter, Ctrl+X
chmod +x aws/*.sh tools/*.sh scripts/*.sh
```

If CloudShell restarts later: `cd ~/exam-platform`. Everything the scripts created is remembered in `aws/state.env`.

---

## Phase 1, Word Step 1: roles, least-privilege IAM, budget (20 min)

The team roles from the case study:

| Role | Group | May | May not |
|---|---|---|---|
| Frontend developer | `exam-frontend` | push the frontend image, manage the exam-assets bucket, read frontend logs | backend image, database, DB secret |
| Backend developer | `exam-backend` | push the backend image, deploy the exam service, read app logs | frontend image, database, DB secret |
| DBA | `exam-dba` | operate `exam-db`, read the DB secret, start/stop/connect to the jump server only | app images, deployments |
| Ministry ops admin | `exam-ops` | watch everything, scale and pre-warm the service, alarms | read the DB secret, delete anything (explicit Deny) |
| CI/CD (GitHub) | role `exam-github-deploy` | push the 2 images, update the exam service | anything else; no stored keys (OIDC) |

```bash
./aws/01-iam.sh
./aws/01b-iam-test.sh
```

- **S1** IAM → User groups: the 4 groups. Open `exam-dba` → Permissions → the policy JSON.
- **S2** The `01b-iam-test.sh` table: every role's allowed and denied actions, all PASS.
- **S3** Real denial: sign in as `exam-frontend-dev` in a private window (`https://<account-id>.signin.aws.amazon.com/console`,
  password from `cat ~/exam-console-passwords.txt`) → RDS → Databases. After Phase 2 try `exam-db` → Actions → Stop: *not authorized*.
- **S4** Real permission: as `exam-dba`, RDS → `exam-db` is visible and the Actions menu works (don't actually stop it).
- **S5** Billing → Budgets → `exam-budget` with its 3 alerts. If the script could not create it, create it there by hand.

Say in the doc: nobody uses the root user, no access keys exist (`IAM → Users → Security credentials` shows none), CI uses OIDC.

---

## Phase 2, Word Step 2: architecture, mock apps, jump server (40 to 60 min, mostly waiting)

```bash
./aws/02-network.sh          # VPC, 4 subnets, routes, 5 security groups       (1 min)
./aws/03-database.sh         # RDS PostgreSQL in the private subnets            (8 to 12 min)
./aws/04-jump.sh             # jump server                                      (1 min)
./aws/05-app.sh              # ECR, images, ECS Fargate, ALB, auto scaling       (8 to 10 min)
./aws/05b-connectivity-test.sh
```

Optional, closer to the case study: set `ENABLE_CACHE=yes` in `aws/config.env` **before** `03-database.sh` to add ElastiCache Redis
(about 10 more minutes). Without it, auto-saves go straight to PostgreSQL; say so in the discussion.

- **S6** Architecture diagram (README.md has one: screenshot it from GitHub, or redraw it on the slide).
- **S7** VPC → Your VPCs → `exam-vpc` → **Resource map** (subnets, route tables, internet gateway).
- **S8** Security groups → `exam-db-sg` inbound rules: 5432 only from `exam-app-sg` and `exam-jump-sg`.
- **S9** RDS → `exam-db` → Connectivity: *Publicly accessible: No*, private subnets, encryption on.
- **S10** ECS → `exam-cluster` → `exam-app`: 2 running tasks; Target group `exam-tg`: 2 healthy targets.
- **S11** The exam page `http://<ALB DNS>` with a student mid-exam, showing "Saved … (database, ip-10-20-…)" and the footer version.
- **S12** `05b-connectivity-test.sh` output: internet → ALB works, internet → task and database blocked,
  jump server → task and database work, plus the SQL result through the jump server.
- **S13** SSH session on the jump server: `ssh -i ~/exam-jump-key.pem ec2-user@<jump IP>`, then `hostname -I` and
  `psql --version`.

Mock apps in this prototype: **Client** = the exam page (nginx), **Server** = the exam API (Flask), **Database** = RDS PostgreSQL.

---

## Phase 3, Word Step 3: CI/CD with GitHub Actions (20 min)

```bash
./aws/06-github-oidc.sh      # OIDC provider + deploy role; prints 4 GitHub variables
```

1. GitHub → repository → Settings → Secrets and variables → Actions → **Variables**: add the 4 values the script printed.
2. Trigger on **push**: change something visible, for example the subtitle in `frontend/html/index.html`, commit and push to `main`.
3. Trigger on **PR merge**: `git checkout -b feature/exam-timer`, make a small change, push, open a pull request to `main`
   (the test job runs on the PR), then merge it (test + deploy run again).

What the pipeline does (`.github/workflows/ci-cd.yml`):
`pytest` (11 tests against a real PostgreSQL) → whole stack in Docker Compose + `smoke.sh` → build and push images tagged with
the commit → new task definition → rolling ECS deploy (waits until healthy, auto-rollback on failure) → `smoke.sh` on the live
site, which also checks the live version equals the new commit.

- **S14** Actions tab: a green run from a **push** and a green run from a **pull_request** (merged).
- **S15** The test job log: `11 passed` and `All smoke tests passed against http://localhost:8080`.
- **S16** The deploy job log: the ECS deploy step and the live smoke test showing `live version is <commit>`.
- **S17** The exam page footer showing the new version, and ECS → `exam-app` → Deployments.

Optional proof that tests gate deploys: make a test fail on a branch, open a PR: the test job is red and nothing deploys.

---

## Phase 4, Word Step 4: Zero Trust protections on Cloudflare (40 min)

Use the domain from Lab 12 (already on Cloudflare). Below, `exam.<domain>` is the new hostname.

**4.1 HTTPS at the origin and origin lock**
1. Cloudflare → SSL/TLS → Origin Server → **Create Certificate** (RSA 2048, `<domain>` and `*.<domain>`).
   In CloudShell: `nano ~/origin.pem` (paste the certificate) and `nano ~/origin.key` (paste the private key).
2. `./aws/09-origin-lock.sh exam.<domain>` (adds HTTPS:443, the secret-header rule, removes port 80).
3. Cloudflare → DNS → Add record: CNAME `exam` → the ALB DNS name, **Proxied** (orange cloud).
4. Cloudflare → Rules → Transform Rules → **Request Header Transform Rule** as the script printed (adds `X-Origin-Secret`).
5. SSL/TLS → **Full (strict)**; Edge Certificates → **Always Use HTTPS** on, Minimum TLS 1.2.
6. GitHub: secret `ORIGIN_SECRET`, variables `SMOKE_URL=https://<ALB DNS>` and `SMOKE_INSECURE=1`.

**4.2 WAF custom rules** (Security → WAF → Custom rules), same as Lab 12:

```
Block SQLi (Block):
(lower(url_decode(http.request.uri.query)) contains "union select") or (lower(url_decode(http.request.uri.query)) contains "' or ") or (lower(url_decode(http.request.uri.query)) contains "sleep(")

Block XSS and traversal (Block):
(lower(url_decode(http.request.uri.query)) contains "<script") or (lower(url_decode(http.request.uri.query)) contains "javascript:") or (url_decode(http.request.uri.query) contains "../") or (url_decode(http.request.uri.query) contains "etc/passwd")

Block scanners (Block):
(lower(http.user_agent) contains "sqlmap") or (lower(http.user_agent) contains "nikto") or (lower(http.user_agent) contains "nmap") or (lower(http.user_agent) contains "masscan")

Admin API only from Egypt, on top of Access (Managed Challenge):
(starts_with(http.request.uri.path, "/api/admin") and ip.src.country ne "EG")
```

**4.3 DDoS protection and rate limiting**
- Security → DDoS: the HTTP DDoS managed ruleset is on by default; screenshot it.
- Security → WAF → Rate limiting rules: `Limit exam starts`, expression
  `starts_with(http.request.uri.path, "/api/exams/")` (the free plan can only match on the path),
  same IP, 5 requests per 10 seconds → Block for 10 seconds.

**4.4 Agent-based protection.** The guideline does not say which "agent" it means; ask your TA. Do both of these, they are quick:
- **AI agents and bots:** Security → Settings → Bot Fight Mode **on**; AI Crawl Control → block AI crawlers/agents
  (GPTBot, ClaudeBot, …), Block AI training **on**, managed robots.txt **on** (as in Lab 12).
- **Zero Trust Access for the admin API:** Zero Trust → Access → Applications → Add → Self-hosted:
  domain `exam.<domain>`, path `api/admin`, policy *Allow* → Include → Emails → your 4 team emails (login by one-time PIN).
  For a device-agent version, also require the **Cloudflare WARP client** (Zero Trust → Settings → WARP Client, add a
  "Require Gateway" / device posture rule) so only enrolled laptops reach `/api/admin`.

**4.5 Prove it**

```bash
./tools/zero-trust-test.sh exam.<domain> <ALB DNS name>
```

Turn Bot Fight Mode off just for this run (curl from CloudShell looks like a bot), then back on, as in Lab 12.

- **S18** DNS record (orange cloud) and SSL/TLS Full (strict).
- **S19** WAF custom rules list and the rate limiting rule.
- **S20** DDoS managed ruleset page; Bot Fight Mode and AI Crawl Control settings.
- **S21** Zero Trust Access application + the Access login page when opening `https://exam.<domain>/api/admin/stats`,
  then the JSON after logging in.
- **S22** `zero-trust-test.sh` output: all PASS (403 for attacks, 429 for the burst, 403 straight to the ALB).
- **S23** Security → Events (Analytics): the blocked requests, one per rule.

---

## Phase 5, Word Step 5: monitoring, failure recovery, clean up (30 min)

```bash
./aws/07-monitoring.sh       # email topic (confirm the email!), 6 alarms, dashboard
python3 tools/simulate_students.py https://<ALB DNS> --students 60 --concurrency 6 --origin-secret "$(grep ORIGIN_SECRET aws/state.env | cut -d= -f2)" --insecure
./aws/08-failure-test.sh "https://<ALB DNS>"     # with ORIGIN_SECRET exported, see below
```

For the failure test after the origin lock: `export ORIGIN_SECRET=$(grep ORIGIN_SECRET aws/state.env | cut -d= -f2)` first.
Before the origin lock you can run both against `http://<ALB DNS>` without the extra options.

- **S24** Simulator output: requests, 0 errors, response times, and **"Answered by"** listing 2 different task hostnames
  (the load balancer spreads students over both copies: horizontal scaling).
- **S25** CloudWatch → Dashboards → `exam-platform` after the traffic (requests, response time, healthy copies, CPU, DB).
- **S26** CloudWatch → Alarms: the 6 `exam-*` alarms (OK). Optional: the alarm email you received.
- **S27** CloudWatch → Log groups → `/ecs/exam` → a `backend/…` stream with `attempt … started/submitted` lines.
- **S28** Failure recovery: `08-failure-test.sh` output (requests kept working while one task was killed, ECS events show the
  replacement) and the dashboard's "Healthy app copies" dip and recovery.
- **S29** Optional, design for failure in the app: in the exam page, choose answers, stop your Wi-Fi for 20 s
  ("Offline, will retry"), reconnect ("Saved"). Close the tab, open it again, same student ID: "Resumed: your saved answers are back".

**Clean up** (after every screenshot is safe in the Word doc):

```bash
./aws/99-cleanup.sh          # type: exam
```

Then in Cloudflare delete the `exam` DNS record, the Transform Rule, the WAF and rate limiting rules and the Access application.

- **S30** The cleanup script's final "Proof: what is left?" list, all *none*.
- **S31** Consoles showing nothing left: ECS clusters, EC2 instances (terminated), RDS databases, Load balancers, VPCs.

If anything is still listed, run `./aws/99-cleanup.sh` again after a few minutes (network interfaces take time to disappear).

---

## Phase 6: the presentation (12 to 15 slides, 10 minutes), in parallel

Suggested slides and what this build gives you for each:

| # | Slide | Content and evidence |
|---|---|---|
| 1 | Title | Case study #7, team, section |
| 2 | Problem | 1.5M students, same-minute start (thundering herd), zero lost answers |
| 3 | Cloud value | Elasticity for a few peak days a year, pay per use, no idle hardware, global CDN |
| 4 | Cloud and service model | **Public cloud** (AWS, Ministry data in a nearby region) + Cloudflare edge; **PaaS** (ECS Fargate, RDS, ElastiCache); containers (Docker) on AWS Nitro/Firecracker micro-VMs |
| 5 | Architecture | The README diagram + the production version |
| 6 | Network, compute, storage | VPC, public/private subnets in 2 AZs, ALB, security groups; Fargate tasks; RDS PostgreSQL, Redis, S3 for lecture videos, CDN |
| 7 | Security 1 | Identity: IAM groups, least privilege, no keys, OIDC for CI, MFA; Network: private subnets, SG chaining, jump server |
| 8 | Security 2 | Data: encryption at rest (RDS, EBS) and in transit (TLS 1.2+, Full strict), Secrets Manager; App/edge: WAF, rate limit, DDoS, bots, Zero Trust Access, origin lock; Monitoring: CloudWatch alarms, logs; Resilience: backups, Multi-AZ |
| 9 | On-prem vs cloud | Pros/cons table: on-prem must be sized for the peak and sits idle the rest of the year |
| 10 | CAPEX vs OPEX (3 years) | AWS Pricing Calculator figures (below) vs on-prem hardware, DC, staff |
| 11 | Shared responsibility (PaaS) | AWS: hardware, hypervisor, Fargate hosts, RDS engine patching, physical security. Ministry: data, IAM, app code, SG rules, encryption settings, WAF rules |
| 12 | Cloud-native principles | Stateless API (any task answers any student), loose coupling (cache between API and DB, CDN in front), horizontal scaling (2 → 6 tasks, pre-warm schedule), design for failure (2 AZs, auto-replace, auto-rollback, retries in the browser, Redis fallback) |
| 13 | Application lifecycle | Plan → build (Docker) → test (pytest + smoke) → deploy (GitHub Actions → ECS) → monitor (CloudWatch) → optimize (scaling policy, right-sizing) |
| 14 | Demo / results | Screenshots S11, S14, S22, S24, S28 |
| 15 | Conclusion | What you'd add for production: Multi-AZ, ElastiCache cluster, SSO, multi-region |

**AWS Pricing Calculator** (calculator.aws, region eu-north-1 or eu-central-1): add these, then *Save and share* and put the
link and the monthly/3-year totals on slide 10. Size for the production design, not the prototype. Example sizing (adjust
and state your assumptions):

| Service | Example configuration |
|---|---|
| ECS Fargate | Baseline 10 tasks (1 vCPU, 2 GB) 24/7 + exam peaks: 300 tasks for 60 hours a month |
| Application Load Balancer | 1 ALB, ~50 LCU average |
| RDS PostgreSQL | db.r6g.xlarge, Multi-AZ, 500 GB gp3, 7-day backups |
| ElastiCache Redis | 2 × cache.r6g.large (primary + replica) |
| DynamoDB (answer log) | On-demand, 200 M writes, 50 M reads a month, 50 GB |
| S3 | 5 TB of lecture videos and PDFs, Standard |
| CloudFront | 100 TB a month data out (video lectures) |
| AWS WAF / Shield | 1 web ACL, 10 rules, ~2 billion requests a month |
| CloudWatch | 50 GB logs, 20 alarms, 2 dashboards |

On-prem CAPEX for the same peak: servers for 300 app instances, a DB cluster, SAN storage, network, firewalls, CDN bandwidth,
data-centre space and power, plus staff (OPEX) over 3 years. The point to make: on-prem is bought for exam day and idle the
other 350 days; cloud OPEX follows the calendar.

---

## Discussion prep: questions you should be able to answer

- Why is the API stateless, and where does the state live? (PostgreSQL, Redis, the browser's localStorage)
- What happens if a task dies mid-exam? (ALB stops sending to it, the other copy answers, the browser retries, ECS replaces it)
- What if Redis dies? (auto-saves fall back to PostgreSQL, see `cache_save` in `backend/app.py`)
- What if the student's internet drops? (answers stay in localStorage, auto-save retries, `start` resumes the attempt)
- Why can't someone skip Cloudflare? (origin lock: ALB only forwards requests with the secret header; port 80 closed)
- How does CI log in to AWS without keys? (GitHub OIDC token → `AssumeRoleWithWebIdentity` → 1-hour credentials)
- Why does `/api/health` not check the database? (so a DB failover doesn't make the ALB kill healthy containers; `/api/ready` checks it)
- Why is `correct_option` never sent to the browser? (anti-cheating; scoring is server-side)
- What would you change for 1.5 M real students? (Multi-AZ everything, ElastiCache cluster, read replicas, pre-warm hours ahead,
  queue for submits, load testing before exam day)

## Troubleshooting

| Symptom | Fix |
|---|---|
| `AccessDenied ... service control policy` | Wrong region: CloudShell must be in eu-north-1 |
| A script says `X is not set` | Run the earlier scripts first; IDs are kept in `aws/state.env` |
| ECS tasks keep stopping | ECS → task → Stopped reason; CloudWatch `/ecs/exam`. Usually the DB secret or the image |
| `05-app.sh` waits forever | Target group health: `/api/health` must return 200; check the backend logs |
| Deploy job: `Not authorized to perform sts:AssumeRoleWithWebIdentity` | `GITHUB_REPO` in `config.env` must match `owner/name` exactly; re-run `06-github-oidc.sh`. CloudTrail (`AssumeRoleWithWebIdentity` events, `userIdentity.userName`) shows the subject GitHub sent |
| Smoke test via Cloudflare gets 403 in CI | Bot Fight Mode challenges GitHub's runners: use the ALB as `SMOKE_URL` with `ORIGIN_SECRET` (Phase 4.1 step 6) |
| Cloudflare error 525/526 | SSL mode must be Full (strict) and `09-origin-lock.sh` must have run |
| Cleanup: VPC not deleted | Network interfaces still releasing; run `99-cleanup.sh` again in 5 minutes |
