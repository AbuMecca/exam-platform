# National E-Learning & Online Examination Platform (case study #7)

ECE4307 Cloud Computing final project prototype. A Ministry of Education exam platform where 1.5 million students start
exams at the same minute: stateless exam containers scale out, answers are auto-saved every 10 seconds, and nothing is
lost if a server, the cache or the student's connection fails.

**How to build, test and screenshot everything: [RUNBOOK.md](RUNBOOK.md).**

## Architecture (prototype on AWS)

```mermaid
flowchart LR
  student([Student browser]) -->|HTTPS| cf
  admin([Ministry admin]) -->|HTTPS + Access login| cf
  subgraph cf[Cloudflare edge: CDN, WAF, DDoS, bot and AI-agent blocking, rate limit, Zero Trust Access]
  end
  cf -->|HTTPS + X-Origin-Secret| alb
  dev([GitHub Actions]) -->|OIDC role: push images, update service| ecr[(ECR images)]
  subgraph vpc[VPC 10.20.0.0/16, 2 Availability Zones]
    subgraph pub[Public subnets]
      alb[Application Load Balancer]
      t1[ECS Fargate task 1<br/>nginx + exam API]
      t2[ECS Fargate task 2<br/>nginx + exam API]
      jump[Jump server<br/>SSH from admin IP only]
    end
    subgraph priv[Private subnets: no internet route]
      rds[(RDS PostgreSQL<br/>exam vault, encrypted)]
      redis[(ElastiCache Redis<br/>auto-saves, optional)]
    end
  end
  alb --> t1 & t2
  t1 & t2 --> rds & redis
  jump -->|psql| rds
  jump -->|curl| t1
  sm[Secrets Manager<br/>DATABASE_URL] -.-> t1 & t2
  t1 & t2 -.-> cw[CloudWatch logs, metrics, alarms -> email]
```

| Tier | Prototype | Production design (slides) |
|---|---|---|
| CDN / edge security | Cloudflare (free plan) | Cloudflare or CloudFront + AWS WAF + Shield |
| Exam session (PaaS) | ECS Fargate, 2 tasks, auto scaling 2 to 6 | ECS Fargate, pre-warmed to hundreds of tasks |
| Answer cache | Redis in Compose; ElastiCache optional | ElastiCache Redis cluster, Multi-AZ |
| Exam vault | RDS PostgreSQL, single-AZ | RDS Multi-AZ (+ DynamoDB for answer logs) |
| Admin access | Jump server + Cloudflare Access | Same, plus SSO and MFA |

## Repository

| Path | What it is |
|---|---|
| `backend/` | Exam API (Flask, gunicorn). `tests/` has the pytest smoke and flow tests |
| `frontend/` | Exam web page served by nginx, which also forwards `/api/` to the API |
| `compose.yaml` | The whole platform on one machine (page, API, Redis, PostgreSQL) |
| `.github/workflows/ci-cd.yml` | Test on every push and PR; deploy to ECS on push to main and on PR merge |
| `aws/` | Numbered CloudShell scripts that build each part on AWS, then `99-cleanup.sh` |
| `aws/iam/` | Least-privilege policies: frontend dev, backend dev, DBA, ops admin, CI deploy |
| `tools/` | Traffic simulator, SQL through the jump server, Cloudflare protection tests |
| `scripts/smoke.sh` | Smoke test used by CI and by you |

## The exam API

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/health` | Liveness, no database needed (load balancer health check) |
| GET | `/api/ready` | Database and cache check, version |
| GET | `/api/info` | Which container answered, which version is live |
| GET | `/api/exams`, `/api/exams/{id}` | Exams and questions (never the correct answers) |
| POST | `/api/exams/{id}/start` | Start, or resume after a crash, a student's attempt |
| PUT | `/api/attempts/{id}/answers` | Auto-save (every 10 s): Redis if available, else PostgreSQL |
| POST | `/api/attempts/{id}/submit` | Final submit, scored, safe to retry |
| GET | `/api/admin/stats` | Ministry admin: attempts and average score per exam |

## Run it locally

```bash
cp .env.example .env        # change the password
docker compose up -d --build --wait
open http://localhost:8080
bash scripts/smoke.sh http://localhost:8080
# horizontal scaling: 2 API copies, then restart nginx so it sees both
docker compose up -d --scale backend=2 --wait && docker compose restart frontend
python tools/simulate_students.py http://127.0.0.1:8080 --students 20   # "Answered by" lists 2 copies
# design for failure: stop Redis, auto-saves fall back to PostgreSQL ("store": "database")
docker compose stop cache
docker compose down -v
```
