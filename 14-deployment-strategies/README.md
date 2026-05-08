# CI/CD Part 4 - Production Deploys

Three topics that turn the pipeline from Episodes 11-13 into something you would actually run in production:

1. **Deployment strategies** (rolling, blue/green, canary)
2. **Observability via sidecar containers**
3. **Infrastructure pipelines** (Terraform in CI/CD)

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

**When to use:** stateless web services, workers, internal tools. This is the default. Reach past it only when you have a concrete reason. Reference Terraform: `examples/rolling/main.tf`.

## Blue/Green with CodeDeploy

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
| Heavy schema migration | None of these solve it. Decouple migration from deploy (expand-contract). |

**Default to rolling. Reach for blue/green when you need instant rollback. Reach for canary when you have alarms AND a real risk to validate.** Don't pick the fanciest one because it's fancy.

---

# Part 2: Observability via Sidecar Containers

## The pattern

An ECS task is one or more containers running together on the same Fargate environment. They share network and can share volumes. The **sidecar pattern** uses extra containers in the task definition to handle cross-cutting concerns so your app stays focused on its job.

```
ECS Task (Fargate)
┌──────────────────────────────────────────────┐
│  app container         (your code)           │
│  ─────────────                                │
│  log-router sidecar    (FireLens / Fluent Bit)│
│  metrics sidecar       (ADOT collector)       │
│  proxy sidecar         (Envoy / App Mesh)     │
└──────────────────────────────────────────────┘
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

## When to skip sidecars

- Your app already pushes metrics directly (e.g. Prometheus client, Datadog SDK) and you only need log shipping
- You're on EC2 launch type with a CloudWatch agent on the host (sidecar duplicates work)
- You have one or two tasks total (overhead per-task isn't worth it)

For most production services on Fargate, sidecars are the right answer.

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

## Common Issues (across all three topics)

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

---

## Key Takeaways

1. **Default to rolling deploys with the circuit breaker enabled.** It is the right answer for most ECS services.
2. **Blue/Green is two target groups and a listener swap.** Everything else is plumbing. Use it when you need instant rollback or smoke testing on real infra.
3. **Canary = blue/green with traffic stepping.** Useless without CloudWatch alarms gating the second step.
4. **Sidecars decouple observability from app code.** FireLens for logs, ADOT for metrics and traces. Pay the per-task overhead, get language-agnostic instrumentation.
5. **Split your app pipeline from your infra pipeline.** Different cadence, different reviewers, different IAM blast radius.
6. **Plan on PR, apply on merge.** Two OIDC roles, one read-only, one write. Branch protection on main. Schedule a nightly drift plan.

---

## What's Coming Next

- ECS auto-scaling (target tracking, step scaling, scheduled)
- Capacity providers (Fargate vs Fargate Spot)
- Service-to-service networking (Service Connect)

---

## Resources

- [ECS Deployment Types](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-types.html)
- [CodeDeploy for ECS](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployment-steps-ecs.html)
- [FireLens for Amazon ECS](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/using_firelens.html)
- [AWS Distro for OpenTelemetry (ADOT)](https://aws-otel.github.io/)
- [Atlantis](https://www.runatlantis.io/)
- [tfsec](https://github.com/aquasecurity/tfsec)
- [Terraform S3 backend with locking](https://developer.hashicorp.com/terraform/language/backend/s3)
