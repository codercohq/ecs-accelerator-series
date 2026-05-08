# CI/CD Part 4 - Production Deploys (Series Wrap-Up)

Six things that turn the pipeline from Episodes 11-13 into something you would actually run in production:

1. **Deployment strategies** (rolling, blue/green, canary)
2. **Observability via sidecar containers**
3. **Infrastructure pipelines** (Terraform in CI/CD)
4. **Auto-scaling** (target tracking, step scaling, scheduled)
5. **Capacity providers** (Fargate vs Fargate Spot)
6. **Production readiness checklist** to score your own ECS project against

## The Journey So Far

```
Episode 1-4:   Containerise everything
Episode 5:     Push to ECR
Episode 6-8:   Terraform foundations
Episode 9:     Manual ECS via ClickOps
Episode 10:    Rebuild as Terraform
Episode 11:    CI/CD concepts
Episode 12:    Build real pipelines (OIDC, build, deploy, PR scan)
Episode 13:    Self-hosted runners, secrets, multi-env
```

You can build, scan, push and ship to ECS. Today we cover the bits that decide whether your users notice when you deploy and how you actually see what's happening once it's running.

> **Code samples:** every Terraform and YAML example referenced here lives in `examples/`. The README stays prose so it reads cleanly during the session.

---

# Part 1: Deployment Strategies

## The three at a glance

| Strategy | New tasks alongside old? | Traffic shift | Rollback | AWS service | Cost during deploy |
|----------|--------------------------|---------------|----------|-------------|--------------------|
| **Rolling** | Partial (controlled by % settings) | Implicit, follows task replacement | Re-deploy previous task def | ECS native | Minimal extra |
| **Blue/Green** | Full second copy of the service | All-at-once or gradual via listener swap | Instant (flip listener back) | CodeDeploy | ~2x compute briefly |
| **Canary** | Full second copy | Stepped (e.g. 10% then 90%) | Instant during canary | CodeDeploy | ~2x compute briefly |

Three knobs that matter when you pick:

- **Blast radius** if the new version is bad
- **Cost** of running both versions during the cutover
- **Speed** of rollback when it goes wrong

## Rolling (the default)

ECS kills old tasks and starts new ones in a controlled overlap. One target group, one service, no extra plumbing.

```
Before:  [v1] [v1] [v1] [v1]
During:  [v1] [v1] [v2] [v2]
After:   [v2] [v2] [v2] [v2]
```

Two settings control the overlap:

- `minimumHealthyPercent` - floor (don't drop below this many healthy tasks)
- `maximumPercent` - ceiling (don't exceed this many total tasks)

> **Default for production web services: `100 / 200`.** Zero downtime, double cost for a few minutes. Always pair with the deployment circuit breaker so a broken task definition rolls back automatically instead of dragging the service down.

> **What is the deployment circuit breaker?** A built-in ECS feature that watches new task health during a deploy. If new tasks repeatedly fail to start or fail their ALB health checks, ECS stops the deploy. With `rollback = true` it reverts the service to the last working task definition automatically. No human in the loop, no pipeline timeout, no slowly-draining old tasks while broken new ones crash-loop. Off by default. Turn it on for every rolling-update service.

**When to use rolling:** stateless web services, workers, internal tools. This is the default. Reach past it only when you have a concrete reason. Reference Terraform: `examples/rolling/main.tf`.

## Blue/Green with CodeDeploy

> **What is CodeDeploy?** A separate AWS service that orchestrates deployments. For ECS it talks to your cluster, stands up the new tasks, swaps ALB traffic and terminates the old tasks. You don't write any of that logic yourself, you point CodeDeploy at the resources and it drives the deploy.
>
> **What is a target group?** An ALB construct that holds a list of backends (in our case, ECS tasks) and the rules for health-checking them. The ALB listener forwards traffic to a target group. Blue/Green needs two target groups so you can keep the old version in one while the new version warms up in the other.

Blue/Green stands up a complete second copy of your service alongside the running one. CodeDeploy then cuts traffic over by **swapping which target group the ALB listener forwards to**.

```
Before                          During                          After
──────                          ──────                          ─────
ALB ──► Listener ──► BLUE       ALB ──► Listener ──► BLUE       ALB ──► Listener ──► GREEN
                     [v1 x4]                         [v1 x4]                          [v2 x4]
                                        GREEN ──►   [v2 x4]
                                        (warming)
```

The roles flip every deploy. After this one, GREEN is live. Next deploy stands up new tasks against BLUE again.

### What you need

| Resource | Why |
|----------|-----|
| **Two target groups** (blue + green) | One holds live tasks. The other is staged for the next version. |
| **One production listener** | What real users hit. CodeDeploy swaps its `default_action` between the two TGs. |
| **One test listener** (optional) | Lets you hit the new version on a different port before cutover. |
| **ECS service** with `deployment_controller = CODE_DEPLOY` | Hands deploy control to CodeDeploy. |
| **CodeDeploy app + deployment group** | The brain that orchestrates the standup, traffic shift and termination. |
| **IAM role** for CodeDeploy | Lets it call ECS, ELB and (optionally) Lambda for hooks. |

### Lifecycle hooks (the killer feature)

CodeDeploy fires Lambda functions at specific points in the deploy. **If any hook returns failure, the entire deploy aborts and traffic stays on BLUE.** This is your real safety net.

| Hook | Fires when | Typical use |
|------|------------|-------------|
| `BeforeInstall` | Before GREEN tasks are created | Pre-flight checks, feature flag setup |
| `AfterInstall` | GREEN tasks running, no traffic yet | Warm caches, prime connections |
| `AfterAllowTestTraffic` | Test listener now points at GREEN | Run smoke tests against GREEN via test port |
| `BeforeAllowTraffic` | About to flip prod traffic | Final go/no-go check |
| `AfterAllowTraffic` | Prod traffic on GREEN | Synthetic monitoring, alerting |

> **Biggest gotcha:** on the ECS service resource, set `lifecycle.ignore_changes = [task_definition, load_balancer, desired_count]`. CodeDeploy mutates the load balancer block on every deploy. Without this, the next `terraform apply` reverts your last deployment.

> **What is the appspec file?** A YAML file CodeDeploy reads at deploy time. It tells CodeDeploy which task definition to deploy, which container and port to route traffic to, and which Lambdas to fire as hooks. The pipeline injects the new task definition ARN into it before submitting the deployment.

**When to use:** public services where you need instant rollback, deploys where you want to smoke-test on real prod-shaped infra before flipping users. Reference Terraform: `examples/bluegreen/main.tf` + `appspec.yaml`.

## Canary

Canary is **blue/green with a stepped traffic shift**. Same machinery, one config change.

```
AllAtOnce:  0% ─────────────► 100%
Linear:     0% → 10 → 20 → 30 → ... → 100% over N minutes
Canary:     0% → 10% ─── wait ───► 100%
```

Switch strategies by changing one Terraform attribute on the deployment group:

| Built-in config | Behaviour |
|-----------------|-----------|
| `CodeDeployDefault.ECSAllAtOnce` | 100% in one go |
| `CodeDeployDefault.ECSLinear10PercentEvery1Minutes` | 10% per minute, 10 minutes total |
| `CodeDeployDefault.ECSCanary10Percent5Minutes` | 10% canary, wait 5 min, then 90% |
| `CodeDeployDefault.ECSCanary10Percent15Minutes` | Same shape, 15 min wait |

You can also define custom configs (any percentage, any wait window).

> **Canary without alarms is theatre.** The whole point is that CloudWatch alarms (5xx rate, latency, custom app metrics) gate the second step. If any alarm fires during the canary window, **CodeDeploy aborts and flips back to BLUE automatically**. No human in the loop. Reference Terraform: `examples/canary/main.tf`.

**When to use:** risky changes where you want a real-traffic signal before going to 100% AND you have alarms wired up. If you don't have alarms, canary is just a slow blue/green.

## Choosing a strategy

| Scenario | Strategy |
|----------|----------|
| Default for stateless web service | Rolling (`100/200` + circuit breaker) |
| Background workers, no ALB | Rolling |
| Internal tools, low blast radius | Rolling |
| Public service, want instant rollback | Blue/Green AllAtOnce |
| Public service, want gradual exposure | Linear or Canary |
| High-risk change with good metrics | Canary + CloudWatch alarms |
| Single-task service (cron, leader-elected, batch runner with `desired_count = 1`) | Stop-and-replace (set `minimumHealthyPercent = 0`, `maximumPercent = 100`, accept brief downtime). Rolling can't really roll one task. Blue/Green works but is overkill for a single instance. |
| Heavy schema migration | None of these solve it. Decouple migration from deploy (expand-contract, see below). |

**Default to rolling. Reach for blue/green when you need instant rollback. Reach for canary when you have alarms AND a real risk to validate.** Don't pick the fanciest one because it's fancy.

> **What is expand-contract?** A migration pattern that lets you change a database schema without breaking the running app. Three steps: **(1) Expand** - add the new column/table alongside the old one, deploy code that writes to both. **(2) Migrate** - backfill data into the new shape. **(3) Contract** - deploy code that only reads from the new shape, then drop the old. The point is no single deploy ever has v1 and v2 disagreeing about the schema. Required for any deploy strategy because none of them serialise app and DB changes.

---

# Part 2: Observability via Sidecar Containers

## The pattern

An ECS task is one or more containers running together on the same Fargate environment. They share network and can share volumes. The **sidecar pattern** uses extra containers in the task definition to handle cross-cutting concerns so your app stays focused on its job.

```
ECS Task (Fargate)
┌────────────────────────────────────────────────┐
│  app container         (your code)             │
│  ─────────────                                  │
│  log-router sidecar    (FireLens / Fluent Bit) │
│  metrics sidecar       (ADOT collector)        │
│  proxy sidecar         (Envoy / App Mesh)      │
└────────────────────────────────────────────────┘
```

All sidecars share the task's localhost. Your app talks to `127.0.0.1:4317` for OTLP, `127.0.0.1:24224` for Fluent Bit and so on. No service discovery, no network hop.

## Common ECS sidecars

| Sidecar | What it does | When to use |
|---------|--------------|-------------|
| **FireLens (Fluent Bit)** | Routes container logs to Datadog, Splunk, S3, OpenSearch etc. instead of CloudWatch only | You want logs in your own observability tool |
| **ADOT collector** | Receives OpenTelemetry metrics and traces from your app, ships to CloudWatch / X-Ray / your backend | Anything modern. Replaces X-Ray daemon. |
| **X-Ray daemon** (legacy) | Receives X-Ray traces from your app, forwards to AWS X-Ray | Existing services on X-Ray. New services should use ADOT. |
| **Envoy / App Mesh** | Service-mesh proxy for mTLS, retries, traffic shaping | You're using App Mesh (read: probably don't) |
| **Datadog agent** | Ships logs, metrics and traces to Datadog | Datadog shop |

## How a FireLens sidecar wires up

The task definition has two containers. Your app is configured with `logConfiguration.logDriver = "awsfirelens"` instead of `awslogs`. ECS routes its stdout/stderr through the Fluent Bit sidecar, which forwards to wherever you point it.

```
app stdout  ──►  Fluent Bit sidecar  ──►  Datadog / Splunk / S3 / OpenSearch
                 (config in container)
```

You write the Fluent Bit config (filters, parsers, output destinations) and either bake it into a custom image or pull it from S3 at task start.

Reference task definition: `examples/observability/task-definition.json`.

## Trade-offs

| Pros | Cons |
|------|------|
| App stays language-agnostic and simple | Extra cost per task (sidecars use CPU / memory you pay for) |
| Observability config decoupled from app code | More moving parts, more to debug when a task won't start |
| Works for any container regardless of runtime | Init order matters (app must wait for sidecar in some cases) |
| Standard pattern across ECS, Kubernetes, Nomad | You pay for the sidecar even when the app is idle |

> **Cost note:** an ADOT collector sidecar typically adds ~128 MB memory and a small slice of vCPU per task. On a fleet of 100 Fargate tasks that's a few extra dollars per day. Worth it for the observability win, but budget for it.

> **Don't forget the task budget.** On Fargate the task's total CPU and memory must fit your app PLUS every sidecar. If your app needs 1 vCPU / 2 GB and you add a 0.25 vCPU / 256 MB sidecar, the task definition needs 1.25 vCPU / 2.25 GB. Forget this and the task fails to start with a CPU/memory error.

## When to skip sidecars

- Your app already pushes metrics directly (e.g. Prometheus client, Datadog SDK) and you only need log shipping
- You're on EC2 launch type with a CloudWatch agent on the host (sidecar duplicates work)
- You have one or two tasks total (overhead per-task isn't worth it)

Otherwise, sidecars are the right answer for most production Fargate services.

---

# Part 3: Infrastructure Pipelines

## The split

Episodes 11-13 built an **application pipeline**: code change → build image → deploy to ECS. That pipeline does not run Terraform.

Infrastructure lives in its own repo (or its own directory) with its own pipeline:

```
┌─────────────────┐                ┌─────────────────┐
│ App pipeline    │                │ Infra pipeline  │
│ ───────────     │                │ ────────────    │
│ on push to main │                │ on push to main │
│                 │                │                 │
│ build image     │                │ terraform plan  │
│ scan image      │                │ tfsec / checkov │
│ push to ECR     │                │ terraform apply │
│ update ECS svc  │                │                 │
└─────────────────┘                └─────────────────┘
   fast (mins)                        slower (10+ mins)
   runs many times/day                runs few times/day
```

## Why separate

| App pipeline | Infra pipeline |
|--------------|----------------|
| Runs on every code push | Runs on infra changes only |
| Needs ECR push + ECS deploy permissions | Needs broad AWS permissions (VPC, IAM, RDS etc.) |
| Failure is loud (deploy broken) | Failure can be silent (drift) |
| Reviewers: app team | Reviewers: platform / SRE team |
| Concurrency: cancel-in-progress fine | Concurrency: must serialise (state lock) |

Mixing them means every code push asks for permission to modify your VPC. That's a blast radius problem.

## The shape of an infra pipeline

Three jobs across two events:

```
Pull request opened
  └─► terraform fmt + validate
  └─► terraform plan (read-only AWS role)
  └─► tfsec / checkov scan
  └─► post plan output as PR comment

Push to main (PR merged)
  └─► terraform apply (write AWS role)
  └─► notify Slack on success/failure

Scheduled (nightly)
  └─► terraform plan (drift detection)
  └─► alert if non-zero diff
```

The plan-on-PR step is the most useful one. Reviewers see exactly what will change in AWS before approving the merge. No surprises.

> **What are tfsec and checkov?** Static analysis scanners for Terraform. They read your `.tf` files and flag insecure config (public S3 buckets, security groups open to the internet, missing encryption, IAM wildcards). Same idea as Grype on Docker images, applied to infrastructure code.
>
> **What is drift?** When the live AWS environment diverges from what Terraform thinks it should be. Usually because someone made a change in the AWS console outside Terraform. Drift detection = a scheduled `terraform plan` that alerts when there's a non-zero diff between code and reality.

## OIDC roles for infra

Two roles, scoped differently:

| Role | Permissions | Used by |
|------|-------------|---------|
| `infra-plan` | Read-only across the account (`*:Describe*`, `*:Get*`, `*:List*`) | PR pipeline |
| `infra-apply` | Read + write on the resources Terraform manages | Main-branch pipeline only |

The PR pipeline runs in a less-trusted context (anyone can open a PR). It must not have apply permissions. The apply pipeline only runs after merge to main, behind branch protection. Same OIDC pattern from Episode 12, just two roles instead of one.

## State backend

Production Terraform state lives in S3 with state locking via DynamoDB (or S3 native locking on newer Terraform versions). Encrypted at rest with KMS. Versioned bucket so you can recover from a bad apply.

```
S3 bucket: my-org-terraform-state (versioned, KMS encrypted)
  └─ prod/network/terraform.tfstate
  └─ prod/ecs/terraform.tfstate
  └─ staging/network/terraform.tfstate
DynamoDB table: terraform-locks (state lock + checksum)
```

One state file per logical concern (network, ecs, data). Don't put everything in one giant state. State files lock during apply and you don't want a network change blocking an ECS deploy.

## Drift detection

A scheduled `terraform plan` that runs nightly and alerts if the diff is non-zero. Drift means somebody changed something in the AWS console outside Terraform. The alert tells you to either revert it or codify it.

> **Don't auto-apply on drift.** Always alert and let a human decide. Auto-apply on drift can wipe out a hotfix someone made by hand during an incident.

## Tools beyond raw GitHub Actions

| Tool | What it adds |
|------|--------------|
| **Atlantis** | Self-hosted PR-based Terraform automation. Comments `atlantis plan` on a PR to trigger a plan. |
| **Spacelift** | SaaS Terraform CI/CD with policy-as-code, drift detection, dependency graphs |
| **Terraform Cloud / HCP Terraform** | HashiCorp's hosted offering. Free tier exists. |
| **Scalr** | Alternative to Terraform Cloud, often cheaper at scale |

For a small team or solo project, GitHub Actions + a tfsec step is enough. Reach for the hosted tools when you have multiple teams contributing to shared state.

Reference workflow: `examples/infra-pipeline/` (plan on PR, apply on merge).

---

# Part 4: Auto-scaling

## Two layers

ECS auto-scaling has two distinct layers and they're often confused:

| Layer | What it scales | When you need it |
|-------|----------------|------------------|
| **Service auto-scaling** | The number of tasks in an ECS service | Almost always |
| **Cluster auto-scaling** | The EC2 instances backing the cluster | Only on the EC2 launch type, never on Fargate |

Fargate has no cluster layer to scale (AWS manages the underlying capacity). For most students on Fargate, **service auto-scaling is the only layer that matters**.

## Three scaling policies

| Policy | How it decides | Use it for |
|--------|----------------|------------|
| **Target tracking** | "Keep CPU at 60%" or "Keep RPS per task at 500" | 90% of services. The default. |
| **Step scaling** | "If CPU > 80% for 2 min, add 2 tasks. If > 95%, add 5." | When you need granular control or non-linear response |
| **Scheduled scaling** | "Scale to 20 tasks at 09:00 weekdays, back to 5 at 18:00" | Predictable traffic patterns (B2B working hours, batch windows) |

> **What is target tracking?** You give AWS a metric (CPU, RPS etc.) and a target value. AWS creates the CloudWatch alarms and scaling rules behind the scenes to keep the metric at that target. You don't define thresholds or step bands yourself. It is the lazy / correct way to do most auto-scaling.

Target tracking is what you reach for first. You set a metric and a target value. ECS adjusts the task count to hit it. No thresholds to tune, no step bands to design.

> **You need TWO Terraform resources** to set this up: an `aws_appautoscaling_target` (registers the ECS service as a scalable target with min/max bounds) AND an `aws_appautoscaling_policy` (the actual rule, e.g. target tracking on RPS). Wire up only one and nothing scales. The target without the policy is "nothing watching", the policy without the target is "nothing to act on".

## Common metrics to track

| Metric | Source | Notes |
|--------|--------|-------|
| `ECSServiceAverageCPUUtilization` | Built-in | Easiest. Works for CPU-bound services. |
| `ECSServiceAverageMemoryUtilization` | Built-in | Use when memory is the bottleneck (JVM apps, in-memory caches) |
| `RequestCountPerTarget` (ALB) | Built-in | The right answer for web services. Scales on real traffic, not on what your container happens to be doing. |
| Custom CloudWatch metric | You publish it | SQS queue depth for workers, in-flight job count, p99 latency. Use this when CPU/memory don't capture load. |

> **Default for a typical web service:** target tracking on `RequestCountPerTarget` at ~500 RPS per task. CPU-based scaling lags behind real load. Scaling on RPS reacts to traffic itself.

## Cooldowns and the scale-in/scale-out asymmetry

Scale **out** fast and scale **in** slow. The cost of scaling out too late (dropped requests) is much higher than the cost of scaling in too late (extra Fargate minutes).

| Direction | Default cooldown | Recommended |
|-----------|------------------|-------------|
| Scale out | 60 sec | 60 sec (keep it tight) |
| Scale in | 300 sec | 600 sec or more |

You set these on the scaling policy. The asymmetry stops your service from thrashing during traffic spikes that come in waves.

## Gotchas

- **Scaling does not survive a broken health check.** If new tasks fail to start, ECS keeps trying. Pair auto-scaling with the deployment circuit breaker.
- **min_capacity matters.** Set it to your steady-state floor, not zero, unless you genuinely have idle periods. Cold-start from zero takes 60-90 seconds on Fargate.
- **max_capacity protects your wallet.** A bad auto-scaling rule on a custom metric can scale you to 1000 tasks before anyone notices. Set a sensible ceiling.
- **`ignore_changes = [desired_count]` on the ECS service.** Without this, the next `terraform apply` resets the count back to whatever Terraform thinks it should be, fighting auto-scaling.

---

# Part 5: Capacity Providers (Fargate vs Fargate Spot)

## What they are

A capacity provider is the abstraction over **where your tasks run**. On Fargate you have two:

| Capacity provider | What it is | Cost | Reliability |
|-------------------|------------|------|-------------|
| **FARGATE** | Standard on-demand Fargate | Full price | Tasks run until you stop them |
| **FARGATE_SPOT** | Spare AWS capacity at a discount | ~70% cheaper | Can be reclaimed with 2 min notice (SIGTERM) |

You attach one or both to a cluster, then services pick a strategy across them.

## Mixed strategy (the production pattern)

You don't go all-Spot or all-Fargate. You mix them with a **base + weight** strategy.

```
Service: my-api  (desired_count = 10)

Strategy:
  - capacity_provider: FARGATE       base = 2   weight = 1
  - capacity_provider: FARGATE_SPOT  base = 0   weight = 4

How ECS distributes the 10 tasks:

   FARGATE         ████  (2 base + ~2 from weight = ~4 tasks)
   FARGATE_SPOT    ██████  (~6 tasks from weight, 1:4 ratio)

   ─────────────────────────────────────────────
   Cost:  ~40% of all-FARGATE
   Floor: 2 tasks guaranteed even if all Spot is reclaimed
```

What this means:

- **Base = 2** tasks always run on FARGATE (your floor of guaranteed capacity)
- The remaining 8 tasks split 1:4 across providers, so ~2 on FARGATE and ~6 on FARGATE_SPOT
- If Spot capacity gets reclaimed, your base 2 keeps the service up while ECS replaces the Spot tasks

For a 10-task service, you pay roughly 40% of the all-FARGATE cost while keeping a guaranteed minimum.

## Spot interruption handling

> **What is SIGTERM?** A Unix signal that politely asks a process to shut down. Most languages and frameworks let you intercept it (`signal.SIGTERM` in Go/Python, `process.on('SIGTERM')` in Node, etc.). **SIGKILL** is the same idea but ungraceful: the OS terminates the process immediately, no chance to clean up.

Your app must handle SIGTERM gracefully. AWS sends SIGTERM, waits up to **120 seconds** (the `stopTimeout` setting, max 120s on Fargate), then sends SIGKILL. Your app should:

1. Stop accepting new connections
2. Drain in-flight requests
3. Close database connections cleanly
4. Exit

Most modern web frameworks handle SIGTERM out of the box (Express with `server.close()`, Go's `http.Server.Shutdown`, Spring Boot graceful shutdown). If you've ignored SIGTERM, you'll see dropped requests every time Spot reclaims a task.

## When to use what

| Workload | Strategy |
|----------|----------|
| Stateless web API with > 2 tasks | Mixed (base 2 FARGATE + Spot for the rest) |
| Background workers (idempotent) | All FARGATE_SPOT (interruption-tolerant) |
| Single-task services (cron, leader-elected) | All FARGATE (no Spot, can't survive interruption) |
| Dev / staging | All FARGATE_SPOT (cheap, no SLA) |
| Prod with strict SLA | All FARGATE or 80/20 base ratio |

> **Cost note:** for a typical 10-task production API on small Fargate sizes, mixed strategy saves £200-£400 a month vs all-FARGATE. Bigger fleets, bigger savings. This is one of the highest-ROI changes you can make to an ECS account.

## Gotchas

- **Spot interruption rate varies by region and instance shape.** eu-west-1 is generally good. Some regions and CPU/memory combos see frequent interruptions. Check the Spot dashboard before committing.
- **Capacity providers replace launch_type.** You cannot set both `launch_type = "FARGATE"` and a `capacity_provider_strategy` on the same service. Pick one.
- **Switching an existing service from `launch_type` to capacity providers requires service recreation.** Terraform will plan a destroy + create. That means downtime unless you build a green service alongside and migrate traffic. Plan it like a migration, not a config change.
- **Mixing requires the cluster to have both providers attached.** Easy to forget on a fresh cluster.

---

# Production Readiness Checklist

Use this against your ECS project before calling it done. Each box is a yes/no answer with a one-line "why this matters" so you can self-grade.

## Containers and images

- [ ] **Multi-stage Dockerfile** with a small final image (no build tools in the runtime layer)
- [ ] **Non-root user** in the container (`USER appuser`)
- [ ] **`.dockerignore`** excluding tests, secrets, `.git/`, `node_modules` etc.
- [ ] **Image tagged with the git SHA** in the pipeline, not just `latest`
- [ ] **Image scanned in the pipeline** (Grype) and on push to ECR (ECR scanning enabled)
- [ ] **Base image pinned** to a specific version, not `:latest`

## Networking and DNS

- [ ] **ALB in public subnets, tasks in private subnets** with NAT for egress
- [ ] **Security group on tasks only allows ALB SG** on the app port
- [ ] **HTTPS listener on :443** with an ACM certificate
- [ ] **HTTP :80 redirects to :443** (no plaintext traffic)
- [ ] **Custom domain via Route53** alias record pointing at the ALB
- [ ] **Health check path** matches what the app actually serves (`/health` returns 200)

## Terraform / IaC

- [ ] **All infra in Terraform**, no ClickOps left
- [ ] **Remote state backend** (S3 + DynamoDB lock or S3 native lock), encrypted
- [ ] **State backend bucket is versioned**
- [ ] **`lifecycle.ignore_changes = [task_definition, desired_count]`** on the ECS service (add `load_balancer` too if you're using Blue/Green)
- [ ] **Modules used for repeated patterns** (don't copy-paste the same VPC config)

## CI/CD

- [ ] **OIDC** between GitHub Actions and AWS, no stored AWS keys
- [ ] **Branch protection on `main`** requiring PR review and passing checks
- [ ] **PR pipeline** builds and scans the image (no AWS access)
- [ ] **Build pipeline** tags with git SHA and pushes to ECR
- [ ] **Deploy pipeline** updates ECS service and waits for stability
- [ ] **Pinned action versions** (SHAs or version tags, never `@main`)

## Deployment strategy

- [ ] **Deployment circuit breaker enabled** with `rollback = true`
- [ ] **`minimumHealthyPercent` / `maximumPercent`** set deliberately (not defaults)
- [ ] **`stopTimeout`** set to give your app time to drain (30-120 sec)
- [ ] **Strategy chosen on purpose** (rolling, blue/green or canary) and documented

## Observability

- [ ] **Container logs flowing somewhere queryable** (CloudWatch Logs at minimum, FireLens to Datadog/Splunk for production)
- [ ] **Container Insights enabled** on the cluster (CloudWatch feature that collects per-task CPU, memory, network and disk metrics out of the box, no agent to install)
- [ ] **Structured logs** (JSON) with a request ID and the git SHA of the image
- [ ] **Metrics for CPU, memory, RPS** visible on a dashboard
- [ ] **Alarms** on 5xx rate, p99 latency and unhealthy host count, paging the right team

## Scaling and cost

- [ ] **Auto-scaling configured** with sensible min/max
- [ ] **Capacity provider strategy** uses Fargate Spot for non-critical workloads
- [ ] **Right-sized task CPU and memory** (not the default 0.25 vCPU / 512 MB if you don't need it)
- [ ] **Idle environments scale to zero** (or near-zero) overnight (dev / staging only - prod web services should keep `min_capacity` at your steady-state floor since cold-start from zero on Fargate is 60-90 seconds)

## Security

- [ ] **Secrets in Secrets Manager or SSM Parameter Store**, referenced from task definition
- [ ] **Task execution role** has the minimum permissions needed
- [ ] **Task role** (separate from execution role) for app-level AWS access, also least-privilege
- [ ] **No `*` IAM permissions** anywhere in your Terraform

## Operations

- [ ] **Runbook documented** (where to look when it breaks, how to rollback, who to page)
- [ ] **ECS Exec enabled** for debugging without rebuilding
- [ ] **You can answer "what's running?"** by looking at the task definition revision and the image tag
- [ ] **You've actually rolled back at least once** in dev to prove it works

## Disaster recovery

- [ ] **Terraform state backend is versioned** (S3 versioning on) so you can recover from a bad apply
- [ ] **RDS / data store has automated backups enabled** with a sensible retention window (7+ days)
- [ ] **You know your RTO and RPO targets** (how quickly you must recover, how much data loss is tolerable)
- [ ] **You've tested restoring from backup at least once** in a non-prod environment
- [ ] **Critical secrets are documented** somewhere recoverable (not just in Secrets Manager in the broken account)
- [ ] **You've thought about region failure** even if you've decided not to handle it (most projects defer multi-region intentionally, that's fine, just be deliberate about it)

---

If you can tick all of these against your ECS project, it's ready. If you can't, you know where to focus next.

---

## Common Issues

**ALB target group keeps marking new tasks unhealthy and ECS keeps killing them**
The #1 deploy issue in this series project. Your app takes longer to start than the health check tolerates. Increase the target group's `interval`, raise `healthy_threshold` and most importantly raise `health_check_grace_period_seconds` on the ECS service. The grace period tells ECS "ignore health checks for the first N seconds after task start". 60-120 sec is normal for JVM apps and slow-booting frameworks.

**Blue/Green deploy succeeds but `terraform apply` reverts it on the next infra change**
You forgot `lifecycle.ignore_changes = [load_balancer, task_definition]` on the ECS service. CodeDeploy mutates these on every deploy.

**Canary deploy "succeeds" but the new version was actually broken**
You wired no alarms or the alarms are too lax. Canary without sensitive alarms gives you a false sense of safety.

**Sidecar container starts before the app is ready and the task fails**
Use `dependsOn` in the task definition with `condition: HEALTHY` to set explicit ordering between containers.

**FireLens drops logs silently**
Fluent Bit buffers in memory by default. If the destination is unreachable for too long, logs get dropped. Configure `storage.type filesystem` for durability.

**`terraform plan` on PR shows nothing but `apply` on merge wants to change everything**
The PR ran against a different state file than main, or the OIDC role differs in what it can see. Audit the role permissions and the backend config.

**Drift detection alerts every night**
Some resource is being mutated outside Terraform (often AWS auto-rotating something, or a sidecar tool). Either codify the mutation, add `lifecycle.ignore_changes` for that attribute, or fix the external mutation.

**Auto-scaling resets to a fixed count after every `terraform apply`**
Missing `lifecycle.ignore_changes = [desired_count]` on the ECS service. Terraform fights the autoscaler.

**Spot tasks die mid-request and users see 502s**
Your app isn't handling SIGTERM. Add graceful shutdown logic and increase `stopTimeout` to 120 sec on the task definition.

---

## Key Takeaways

1. **Default to rolling deploys with the circuit breaker enabled.** It is the right answer for most ECS services.
2. **Blue/Green is two target groups and a listener swap.** Everything else is plumbing.
3. **Canary = blue/green with traffic stepping.** Useless without CloudWatch alarms gating the second step.
4. **Sidecars decouple observability from app code.** FireLens for logs, ADOT for metrics and traces.
5. **Split app pipeline from infra pipeline.** Plan on PR, apply on merge, two OIDC roles, drift detection on a schedule.
6. **Auto-scale on RPS, not CPU**, for web services. Scale out fast, scale in slow.
7. **Mix Fargate and Fargate Spot** with a base + weight strategy for stateless or interruption-tolerant workloads. ~40% of full-Fargate cost. Single-task or strict-SLA services stay on FARGATE.
8. **Run the production checklist against your project.** If you can tick every box, you're ready.

---

## We've Finished the Series

If you started at Episode 1, you have:

- Built and containerised an app from scratch
- Pushed it to ECR with proper image hygiene
- Deployed it to ECS via ClickOps and rebuilt the same thing in Terraform
- Wired up CI/CD with OIDC, image scanning, multi-environment deploys, self-hosted runners and reusable workflows
- Picked the right deployment strategy and added observability, infra pipelines, auto-scaling and cost controls

That is a complete, modern, production-grade ECS pipeline. Use it as the basis for your project and your portfolio. When someone asks you to "describe a system you've built", you have one.

---

## Resources

**Deployment**
- [ECS Deployment Types](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-types.html)
- [CodeDeploy for ECS](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployment-steps-ecs.html)
- [CodeDeploy AppSpec for ECS](https://docs.aws.amazon.com/codedeploy/latest/userguide/reference-appspec-file-structure.html)
- [Deployment Circuit Breaker](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-circuit-breaker.html)

**Observability**
- [FireLens for Amazon ECS](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/using_firelens.html)
- [Fluent Bit for AWS](https://github.com/aws/aws-for-fluent-bit)
- [AWS Distro for OpenTelemetry (ADOT)](https://aws-otel.github.io/)
- [ECS Container Insights](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Container-Insights-setup-ECS.html)

**Infra pipelines**
- [Atlantis](https://www.runatlantis.io/)
- [tfsec](https://github.com/aquasecurity/tfsec)
- [Checkov](https://www.checkov.io/)
- [Terraform S3 backend with locking](https://developer.hashicorp.com/terraform/language/backend/s3)

**Auto-scaling and capacity**
- [ECS Service Auto Scaling](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-auto-scaling.html)
- [ECS Capacity Providers](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/cluster-capacity-providers.html)
- [Fargate Spot Pricing](https://aws.amazon.com/fargate/pricing/)
