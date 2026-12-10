# Lab Equipment Loans on AWS

Individual project for **Komputasi Awan (Cloud Computing) 2026/2027**, Universitas Gadjah Mada.
Author: Axel Urwawuska Atarubby (Student ID 24/545465/TK/60670)

A small system for lending lab equipment (oscilloscopes, microcontroller kits, projectors) to students.
It is split into two containerised microservices that share one MySQL database, deployed on
**Amazon ECS (Fargate)** behind an **Application Load Balancer**, with data in **Amazon RDS for MySQL**.

| Service | Users | Access | Paths behind the load balancer |
|---|---|---|---|
| `catalog-service` | Students | Public, read-only | `/`, `/api/equipment`, `/docs`, `/health` |
| `admin-service` | Lab staff (laboran) | CRUD, allowed IPs only | `/admin`, `/admin/api/equipment`, `/admin/health` |

**Demo video (4:55):** https://youtu.be/8Qh_dI85vXQ

> The AWS resources were deleted with `infra/cleanup.sh` after the evidence and the demo were recorded
> (10 Dec 2026), so the load balancer URL in this README no longer responds. Test logs and screenshots are in
> the submission package; run `infra/deploy.sh` to bring the stack back.

## As-built architecture

![As-built architecture](docs/architecture-asbuilt.png)

Request flow: browser -> Internet gateway -> ALB (HTTP :80) -> ECS task in a public subnet (:8080) -> RDS MySQL (:3306).

- **Two services, two tasks each**, spread over two Availability Zones. If a task or a whole AZ fails,
  the ALB sends traffic to the healthy tasks and ECS starts replacements.
- **Path routing on one ALB:** `/admin*` goes to `admin-service` only when the client IP is on the allow-list
  (listener rule 10); every other client gets a fixed `403` (rule 20). Everything else goes to `catalog-service`.
- **Chained security groups:** `loans-alb-sg` (80 from the internet) -> `loans-ecs-sg` (8080 from the ALB only)
  -> database security group (3306 from `loans-ecs-sg`). Tasks have public IPs only so they can pull from ECR
  without a NAT gateway; port 8080 is not reachable from the internet.
- **Least-privilege database users:** `catalog-service` connects as `loans_reader` (SELECT only),
  `admin-service` as `loans_admin` (read/write on `equipment_loans` only). The master password is used once,
  at deploy time, and is never stored in the task definitions or the repository.
- **Logs** go to CloudWatch Logs (`/ecs/lab-equipment-loans`; the lab does not allow setting a retention period, so it keeps the default "Never expire") through the `awslogs` driver.

The Week 12 design (single EC2 + Docker) is kept in [docs/architecture.png](docs/architecture.png) for comparison.

### AWS services used

| Service | What it does here |
|---|---|
| Amazon VPC (LabVPC) | 2 public subnets (ALB, tasks), 2 private subnets (RDS), Internet gateway |
| Elastic Load Balancing (ALB) | One internet-facing load balancer, path and source-IP routing, health checks |
| Amazon ECS on AWS Fargate | Cluster `loans-cluster`, services `catalog-service` and `admin-service`, 2 tasks each |
| Amazon ECR | Private image repositories `catalog-service` and `admin-service`, tagged by git commit |
| Amazon RDS for MySQL | Database `equipment_loans` (the lab's `supplierdb` instance, not publicly accessible) |
| Amazon CloudWatch Logs | Container logs for both services (log group `/ecs/lab-equipment-loans`) |
| AWS IAM | `PipelineRole` as the ECS task execution role (pull images, write logs) |
| Amazon EC2 security groups | `loans-alb-sg`, `loans-ecs-sg`, database security group |
| AWS Cloud9 | Build machine: builds images, runs `infra/deploy.sh` and the tests |

### Design decisions and trade-offs

| Decision | Why | Trade-off |
|---|---|---|
| Fargate instead of EC2 + Docker (Week 12) | No servers to patch, scales per task, matches the lab's serverless requirement | Higher price per vCPU-hour than a small EC2 instance |
| Two microservices behind one ALB | Read traffic and admin writes scale and fail independently; one public URL | One more service to deploy and monitor |
| 2 tasks per service over 2 AZs | Survives a task crash or an AZ outage with no downtime | Double the compute cost of a single task |
| Tasks in public subnets with public IPs | No NAT gateway (about $32 per month) needed to reach ECR | Tasks have public IPs; mitigated by the security group that only admits the ALB |
| Reuse the lab's RDS instance | The lab does not allow creating a new RDS instance | Single-AZ and unencrypted; its own security group (created by the lab) still allows 0.0.0.0/0, but it is not publicly accessible. A dedicated instance would be Multi-AZ, encrypted, and reachable only from `loans-ecs-sg` (`deploy.sh` tries this first) |
| IP allow-list on `/admin` at the ALB | Blocks the admin area before it reaches the container | Not real authentication; production would add Cognito or OIDC login on the ALB |
| HTTP only | No domain or certificate in the lab | Production would add an ACM certificate and redirect 80 to 443 |
| Credentials as task definition environment variables | Simple, works with the lab's IAM permissions | Visible to anyone who can read the task definition; production would use Secrets Manager |

## Data entity: `equipment`

| Column | Type | Notes |
|---|---|---|
| `id` | INT, PK | Auto increment |
| `asset_code` | VARCHAR(32) | Unique, e.g. `OSC-001` |
| `name` | VARCHAR(120) | Required |
| `category` | VARCHAR(60) | Default `General` |
| `location` | VARCHAR(80) | Default `Lab` |
| `status` | ENUM | `available`, `borrowed`, `maintenance` |
| `borrower_name` | VARCHAR(120) | Required when `borrowed`; cleared on return |
| `due_date` | DATE | Return date when `borrowed` |
| `created_at`, `updated_at` | TIMESTAMP | Set by MySQL |

## API endpoints

Interactive documentation (Swagger UI, OpenAPI 3): **`http://<alb-dns>/docs`**, spec at `/docs/openapi.json`.
A [Bruno](https://www.usebruno.com/) collection with assertions is in [`bruno/`](bruno/): open the folder in Bruno,
select the `aws` environment and set `baseUrl` to `http://<alb-dns>`.

| Service | Method and path | Success | Errors |
|---|---|---|---|
| catalog | `GET /health` | 200 `{service, status, version, instance}` | |
| catalog | `GET /api/equipment` | 200 list (no `borrower_name`) | |
| catalog | `GET /api/equipment/:id` | 200 item (no `borrower_name`) | 400 bad id, 404 |
| catalog | `POST/PUT/DELETE /api/*` | | 405 read-only |
| catalog | `GET /` | HTML catalog page | |
| catalog | `GET /docs` | Swagger UI | |
| admin | `GET /admin/health` | 200 | 403 IP not allowed |
| admin | `GET /admin` | HTML admin page | 403 |
| admin | `GET /admin/api/equipment` | 200 list | 403 |
| admin | `POST /admin/api/equipment` | 201 item | 400 validation, 409 duplicate `asset_code`, 413 body over 10 KB |
| admin | `GET /admin/api/equipment/:id` | 200 item | 400, 404 |
| admin | `PUT /admin/api/equipment/:id` | 200 item | 400, 404, 409 |
| admin | `DELETE /admin/api/equipment/:id` | 204 | 400, 404 |

Every response carries `X-Served-By` (the task that answered), `X-Content-Type-Options: nosniff`,
`X-Frame-Options: DENY` and `Referrer-Policy: no-referrer`.

```bash
curl -X POST http://<alb-dns>/admin/api/equipment \
  -H 'Content-Type: application/json' \
  -d '{"asset_code":"OSC-001","name":"Digital Oscilloscope","category":"Measurement","location":"Lab Elektronika"}'
```

## Deploy

Run from AWS Cloud9 (or any shell with AWS credentials, Docker and the AWS CLI) in the lab account.

```bash
git clone https://github.com/Lexirieru/lab-equipment-loans.git
cd lab-equipment-loans

# Your laptop's public IP (see https://checkip.amazonaws.com) is allowed to open /admin.
# If the script falls back to the lab's database it asks for its master password;
# read it without echo so it does not land in shell history:
read -rsp "DB master password: " APP_DB_PASSWORD && export APP_DB_PASSWORD; echo

ADMIN_CIDRS="203.0.113.7/32" ./infra/deploy.sh
./infra/status.sh
```

`infra/deploy.sh` is idempotent (run it again after a code change to roll out a new version). It:

1. finds LabVPC, two public and two private subnets, and the `PipelineRole`;
2. builds both images and pushes them to ECR, tagged with the git commit and `latest`;
3. creates the security groups `loans-alb-sg` and `loans-ecs-sg`;
4. tries to create a dedicated RDS instance `loans-db`; if the account does not allow it, reuses the existing
   MySQL instance and opens 3306 to `loans-ecs-sg`; creates the `loans_admin` and `loans_reader` users;
5. creates the CloudWatch log group and the ECS cluster, and registers one task definition per service;
6. creates the ALB, two target groups (IP type, port 8080, health checks), the listener and the `/admin` rules;
7. creates both ECS services (2 tasks, rolling deployment with circuit-breaker rollback) and waits until they are stable;
8. prints the URLs.

Generated passwords live only in `infra/.state` (chmod 600, git-ignored).

| Variable | Default | Purpose |
|---|---|---|
| `ADMIN_CIDRS` | this machine's IP | Comma-separated CIDRs allowed to reach `/admin` (the deploy machine is always added) |
| `DESIRED_COUNT` | `2` | Tasks per service |
| `ECS_EXECUTION_ROLE` | `PipelineRole` | Task execution role |
| `DB_INSTANCE_ID` | unset | Use this existing RDS instance instead of creating `loans-db` |
| `USE_EXISTING_DB` | `0` | `1` skips trying to create `loans-db` |
| `APP_DB_USER` / `APP_DB_PASSWORD` | `admin` / none | Master login of an existing instance, used once to create the app users |

## Test

```bash
./tests/run-all.sh          # all four suites; output saved in evidence/*.txt
```

| Suite | What it proves |
|---|---|
| `tests/01-api.sh` | Every endpoint through the ALB, validation errors (400, 409), Swagger UI, and load balancing across tasks (`X-Served-By`) |
| `tests/02-persistence.sh` | A record survives replacing **every** task of both services (data is in RDS, not in containers) |
| `tests/03-security.sh` | Security headers, read-only catalog (405), SQL-injection-style ids (400), 10 KB body limit (413), `/admin` blocked for other IPs (403, by temporarily narrowing the ALB rule), task port unreachable from the internet, RDS not public, least-privilege DB users, no secrets in Git |
| `tests/04-recovery.sh` | Stops a running task while a client calls the API every second; the ALB keeps serving and ECS starts a replacement |

## Clean up

After the evidence and the demo video are recorded:

```bash
./infra/cleanup.sh            # asks for confirmation; --yes to skip
```

It deletes, in order: the ECS services and cluster, the ALB and target groups, the dedicated RDS instance
(only if `deploy.sh` created it; the lab's shared database is kept and only the 3306 rule for `loans-ecs-sg`
is removed), the security groups, the log group and the task definitions. ECR images are kept unless
`DELETE_ECR=1`. The last lines list any ECS cluster, load balancer or RDS instance still present.
Then choose **End Lab** in AWS Academy.

## Repository layout

```
catalog-service/    read-only service, Swagger UI (src/openapi.json), Dockerfile
admin-service/      CRUD service, Dockerfile
infra/              deploy.sh, status.sh, cleanup.sh, lib.sh (AWS CLI)
tests/              01-api, 02-persistence, 03-security, 04-recovery, run-all
bruno/              Bruno API collection
db/schema.sql       reference schema (admin-service creates it on startup)
scripts/            Week 12 single-host scripts: run-stack.sh, seed.sh, smoke-test.sh, push-to-ecr.sh
docs/               architecture diagrams, deployment plan
```

## Run locally (Week 12 setup)

```bash
./scripts/run-stack.sh     # MySQL container + both services on ports 8080 and 8081; password generated into .env
./scripts/seed.sh
./scripts/smoke-test.sh
```

### Configuration

| Variable | Default | Purpose |
|---|---|---|
| `PORT` | `8080` | Port inside the container |
| `APP_DB_HOST` | `localhost` | MySQL host or RDS endpoint |
| `APP_DB_PORT` | `3306` | MySQL port |
| `APP_DB_USER` | `admin` | Database user |
| `APP_DB_PASSWORD` | empty | Database password (passed at runtime, never committed) |
| `APP_DB_NAME` | `equipment_loans` | Database name |
| `APP_VERSION` | `dev` | Shown in `/health` and the page footer (set to the git commit by `deploy.sh`) |
