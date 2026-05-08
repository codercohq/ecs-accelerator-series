# CI/CD Part 4 - ECS Deployment Strategies

## The Journey So Far

```
Episode 1-4:   Containerise everything
Episode 5:     Push to ECR
Episode 6-8:   Terraform foundations
Episode 9:     Manual ECS via ClickOps
Episode 10:    Rebuild as Terraform
Episode 11:    CI/CD concepts
Episode 12:    Build real pipelines (OIDC, build, deploy, PR scan, reusable)
Episode 13:    Self-hosted runners, secrets management, multi-env
```

You can build, scan, push and ship to ECS. The pipeline works. The image lands. ECS rolls out new tasks. Done.

But "deployed" is not the same as "deployed safely". This session is about **how the new version actually replaces the old one** and what control you have over that transition.

## What We're Covering

Three deployment strategies on ECS, what AWS actually gives you out of the box and where each one falls over.

1. **Rolling updates** (the ECS default we have been using)
2. **Blue/Green** (via AWS CodeDeploy)
3. **Canary** (a flavour of Blue/Green with controlled traffic shift)

By the end, you will be able to pick the right strategy for the workload, write the Terraform for it and wire it into the GitHub Actions pipeline from Episode 12.

---

## The Three Strategies at a Glance

| Strategy | New tasks alongside old? | Traffic shift | Rollback time | AWS service | Cost during deploy |
|----------|--------------------------|---------------|---------------|-------------|--------------------|
| **Rolling** | Partial (controlled by % settings) | Implicit, follows task replacement | Re-deploy previous task def | ECS native | Minimal extra |
| **Blue/Green** | Full second copy of the service | All-at-once or gradual via listener swap | Instant (flip listener back) | CodeDeploy | ~2x compute briefly |
| **Canary** | Full second copy | Stepped (e.g. 10% then 90%) | Instant during canary, harder once shifted | CodeDeploy | ~2x compute briefly |

Three knobs that matter when you are picking:

- **Blast radius** if the new version is bad
- **Cost** of running both versions during the cutover
- **Speed** of rollback when it goes wrong

---

## Part 1: Rolling Updates (ECS Default)

### How it works

ECS kills old tasks and starts new ones in a controlled overlap. There is no second copy of the service. The same service moves from task definition revision N to N+1 by replacing tasks one batch at a time.

```
Before deploy:  [v1] [v1] [v1] [v1]                    desired_count = 4

Mid-deploy:     [v1] [v1] [v1] [v1] [v2] [v2]          new tasks start
                                                        old tasks still serving

Then:           [v1] [v1]           [v2] [v2] [v2] [v2]  old tasks drain

After:                              [v2] [v2] [v2] [v2]  done
```

The service has one ALB target group. As new tasks pass health checks, ECS registers them with the target group. As old tasks drain, ECS deregisters them. No DNS changes. No listener changes.

### The maths: minimumHealthyPercent and maximumPercent

These two numbers control the overlap. They are percentages of `desired_count`.

- **`minimumHealthyPercent`** - the floor. ECS will not let healthy task count drop below this during a deploy.
- **`maximumPercent`** - the ceiling. ECS will not run more than this many tasks total during a deploy.

Worked examples for `desired_count = 4`:

| Setting | Min healthy | Max tasks | Behaviour |
|---------|-------------|-----------|-----------|
| `100 / 200` | 4 | 8 | Start 4 new tasks, then drain 4 old. **Zero downtime, double cost briefly.** |
| `50 / 200` | 2 | 8 | Can drain 2 old first. Faster but reduced capacity during deploy. |
| `100 / 150` | 4 | 6 | Roll 2 at a time. Slower, less extra compute. |
| `50 / 100` | 2 | 4 | Drain 2 old, start 2 new, repeat. **Cheapest, runs at half capacity.** |
| `0 / 100` | 0 | 4 | Drain everything first. **Downtime guaranteed.** Only useful for stateful single-task services. |

> For production web services, `100 / 200` is the safe default. The extra cost lasts a few minutes per deploy.

### The Circuit Breaker

By default, if your new task definition is broken, ECS keeps retrying forever. Tasks crash, ECS launches more, they crash again. Your old tasks slowly drain. Your service goes down.

The circuit breaker is the fix. ECS detects repeated failures and rolls back to the last working task definition automatically.

```hcl
deployment_circuit_breaker {
  enable   = true
  rollback = true
}
```

| Failure type detected | Rollback triggered? |
|-----------------------|---------------------|
| Container exits non-zero on startup | Yes |
| Container fails ALB health checks | Yes |
| ECS cannot pull the image | Yes |
| Container OOMs repeatedly | Yes |
| Slow but successful deploy | No |

The pipeline will report a failure (the wait step sees the rollback) but the service stays up on the old version.

### Terraform: rolling update service

A complete, production-shaped rolling-update ECS service. See `examples/rolling/main.tf` for the full file.

```hcl
resource "aws_ecs_service" "app" {
  name            = "rolling-app"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = 4
  launch_type     = "FARGATE"

  deployment_controller {
    type = "ECS"
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets         = var.private_subnet_ids
    security_groups = [aws_security_group.app.id]
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "app"
    container_port   = 8080
  }

  lifecycle {
    ignore_changes = [task_definition, desired_count]
  }
}
```

Two important details:

1. `deployment_controller.type = "ECS"` is the default. You can omit it. Made explicit here so you can see where Blue/Green changes it.
2. `lifecycle.ignore_changes = [task_definition, desired_count]` is from Episode 12. CI/CD owns the task definition revision and autoscaling owns the count. Terraform stays out of the fight.

### Strengths and weaknesses

**Strengths**

- Built into ECS, no extra services
- Cheap (no second copy of compute)
- Simple Terraform
- Fast for small services

**Weaknesses**

- Old and new versions serve traffic at the same time during the transition. Your app needs to handle two versions running together (database schemas, cache keys, API contracts).
- No way to test the new version against real traffic before all users hit it.
- Rollback is "deploy the previous image again" which still takes a full rolling cycle.
- No ability to shift a small percentage of traffic.

### When to pick rolling

- Stateless web services where v1 and v2 can co-exist
- Background workers (no inbound traffic, no health-check ALB to coordinate with)
- Internal tools where a 2 minute rollback is acceptable
- Cost-sensitive workloads
- Anything where you do not want to manage CodeDeploy

This is your default. Only reach past it when you have a concrete reason.

---

## Part 2: Blue/Green with CodeDeploy

### The architecture

Blue/Green stands up a complete second copy of your service (the "green" set) alongside the running one (the "blue" set). Then it cuts traffic over by **swapping which target group the ALB listener forwards to**.

```
Before deploy
─────────────
ALB :443  ──►  Listener (forward)  ──►  Target Group BLUE  ──►  [v1] [v1] [v1] [v1]
                                        Target Group GREEN  (empty)


During deploy
─────────────
ALB :443  ──►  Listener (forward)  ──►  Target Group BLUE  ──►  [v1] [v1] [v1] [v1]
                                        Target Group GREEN  ──►  [v2] [v2] [v2] [v2]   warming up

(optional test listener on :8443  ──►  GREEN, so you can hit v2 directly)


Cutover
─────────────
ALB :443  ──►  Listener (forward)  ──►  Target Group GREEN  ──►  [v2] [v2] [v2] [v2]
                                        Target Group BLUE   ──►  [v1] [v1] [v1] [v1]   draining


After (5 min later)
─────────────
ALB :443  ──►  Listener (forward)  ──►  Target Group GREEN  ──►  [v2] [v2] [v2] [v2]
                                        Target Group BLUE   (empty, terminated)
```

The roles flip each deploy. After this deploy, GREEN is the live one. The next deploy stands up new tasks against BLUE.

### The components you need

| Resource | Why |
|----------|-----|
| Two **target groups** (blue + green) | One holds live tasks. The other is staged for the next version. |
| One **production listener** | What real users hit. CodeDeploy swaps its `default_action` between the two TGs. |
| One **test listener** (optional) | Lets you hit the new version on a different port before cutover. |
| ECS service with `deployment_controller = CODE_DEPLOY` | Tells ECS to hand control to CodeDeploy instead of rolling itself. |
| **CodeDeploy application + deployment group** | The brain that orchestrates the standup, traffic shift and termination. |
| IAM role for CodeDeploy | Lets it call ECS, ELB and (optionally) Lambda for hooks. |

### Traffic shift options

CodeDeploy has built-in deployment configs you reference by name:

| Deployment config | Behaviour |
|-------------------|-----------|
| `CodeDeployDefault.ECSAllAtOnce` | Flip 100% of prod traffic to GREEN in one go. |
| `CodeDeployDefault.ECSLinear10PercentEvery1Minutes` | 10% per minute over 10 minutes. |
| `CodeDeployDefault.ECSLinear10PercentEvery3Minutes` | 10% every 3 minutes (30 min total). |
| `CodeDeployDefault.ECSCanary10Percent5Minutes` | 10% to GREEN, wait 5 min, then 90%. |
| `CodeDeployDefault.ECSCanary10Percent15Minutes` | Same but 15 min canary window. |
| Custom (`aws_codedeploy_deployment_config`) | Define your own canary % and wait. |

`AllAtOnce` is the simplest Blue/Green and the most common. `Linear` and `Canary` are gradual variants. We will hit canary properly in Part 3.

### Lifecycle hooks (the killer feature)

This is what makes Blue/Green worth the operational cost. CodeDeploy fires Lambda functions at specific points in the deploy. You hook in your smoke tests, contract tests or warmup logic.

| Hook | Fires when | Typical use |
|------|------------|-------------|
| `BeforeInstall` | Before GREEN tasks are created | Pre-flight checks, feature flag setup |
| `AfterInstall` | GREEN tasks running, no traffic yet | Warm caches, prime connections |
| `AfterAllowTestTraffic` | Test listener now points at GREEN | Run smoke tests against GREEN via test port |
| `BeforeAllowTraffic` | About to flip prod traffic | Final go/no-go check |
| `AfterAllowTraffic` | Prod traffic on GREEN | Synthetic monitoring, alerting |

If any hook returns failure, **the entire deploy aborts and traffic stays on BLUE**. This is your real safety net.

### Terraform: Blue/Green setup

Full file in `examples/bluegreen/main.tf`. The shape:

```hcl
# Two target groups, identical config
resource "aws_lb_target_group" "blue" {
  name        = "app-blue"
  port        = 8080
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  health_check {
    path                = "/health"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 15
    timeout             = 5
    matcher             = "200"
  }
}

resource "aws_lb_target_group" "green" {
  name        = "app-green"
  port        = 8080
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  health_check {
    path                = "/health"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 15
    timeout             = 5
    matcher             = "200"
  }
}

# Production listener - CodeDeploy will swap default_action
resource "aws_lb_listener" "prod" {
  load_balancer_arn = aws_lb.main.arn
  port              = 443
  protocol          = "HTTPS"
  certificate_arn   = var.acm_cert_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.blue.arn
  }

  lifecycle {
    ignore_changes = [default_action]
  }
}

# Test listener - lets you smoke-test GREEN before cutover
resource "aws_lb_listener" "test" {
  load_balancer_arn = aws_lb.main.arn
  port              = 8443
  protocol          = "HTTPS"
  certificate_arn   = var.acm_cert_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.green.arn
  }

  lifecycle {
    ignore_changes = [default_action]
  }
}

# ECS service hands deploy control to CodeDeploy
resource "aws_ecs_service" "app" {
  name            = "bg-app"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = 4
  launch_type     = "FARGATE"

  deployment_controller {
    type = "CODE_DEPLOY"
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.blue.arn
    container_name   = "app"
    container_port   = 8080
  }

  network_configuration {
    subnets         = var.private_subnet_ids
    security_groups = [aws_security_group.app.id]
  }

  lifecycle {
    ignore_changes = [task_definition, load_balancer, desired_count]
  }
}

resource "aws_codedeploy_app" "ecs" {
  compute_platform = "ECS"
  name             = "bg-app"
}

resource "aws_codedeploy_deployment_group" "ecs" {
  app_name               = aws_codedeploy_app.ecs.name
  deployment_group_name  = "bg-app-dg"
  service_role_arn       = aws_iam_role.codedeploy.arn
  deployment_config_name = "CodeDeployDefault.ECSAllAtOnce"

  deployment_style {
    deployment_option = "WITH_TRAFFIC_CONTROL"
    deployment_type   = "BLUE_GREEN"
  }

  blue_green_deployment_config {
    deployment_ready_option {
      action_on_timeout = "CONTINUE_DEPLOYMENT"
    }

    terminate_blue_instances_on_deployment_success {
      action                           = "TERMINATE"
      termination_wait_time_in_minutes = 5
    }
  }

  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
  }

  ecs_service {
    cluster_name = aws_ecs_cluster.main.name
    service_name = aws_ecs_service.app.name
  }

  load_balancer_info {
    target_group_pair_info {
      prod_traffic_route {
        listener_arns = [aws_lb_listener.prod.arn]
      }

      test_traffic_route {
        listener_arns = [aws_lb_listener.test.arn]
      }

      target_group {
        name = aws_lb_target_group.blue.name
      }

      target_group {
        name = aws_lb_target_group.green.name
      }
    }
  }
}
```

> The `lifecycle.ignore_changes = [load_balancer]` on the service is critical. CodeDeploy mutates the load balancer reference on the service every deploy. Without `ignore_changes`, the next `terraform apply` reverts it.

### The appspec.yaml file

CodeDeploy needs an `appspec.yaml` that describes what is being deployed. For ECS this is small:

```yaml
version: 0.0
Resources:
  - TargetService:
      Type: AWS::ECS::Service
      Properties:
        TaskDefinition: <TASK_DEFINITION_ARN>
        LoadBalancerInfo:
          ContainerName: app
          ContainerPort: 8080
        PlatformVersion: LATEST
Hooks:
  - AfterAllowTestTraffic: arn:aws:lambda:eu-west-1:123456789012:function:smoke-tests
  - BeforeAllowTraffic: arn:aws:lambda:eu-west-1:123456789012:function:final-check
```

The pipeline injects the new task definition ARN (it just registered) before submitting the deployment. Hooks are optional. Drop the `Hooks:` block if you have no Lambdas to run.

### Strengths and weaknesses

**Strengths**

- Instant rollback (just flip the listener back)
- Test against real prod-shaped infra before cutover (test listener)
- Lambda hooks for automated gates
- Old version stays warm for the termination window in case you need it

**Weaknesses**

- Pays for double compute during the deploy and the termination window
- Setup is heavier (CodeDeploy app, deployment group, second TG, IAM role)
- The pipeline gets more complex (appspec, register-task-def, create-deployment)
- Database migrations are still your problem. Blue/Green does not solve schema co-existence.

---

## Part 3: Canary Deployments

### Canary vs Linear vs AllAtOnce

All three are flavours of the same Blue/Green machinery. The only thing that changes is the **deployment config name** in the deployment group.

| Style | Traffic profile |
|-------|-----------------|
| **AllAtOnce** | 0% → 100% in one step |
| **Linear** | 10% → 20% → 30% → ... → 100% over N minutes |
| **Canary** | X% → wait → 100% (two steps) |

Canary is the right call when you want to expose **a small slice of users** to the new version, watch your dashboards and only then commit. Linear is canary on training wheels, useful when you do not have alarms wired up.

### Built-in canary configs

| Name | Behaviour |
|------|-----------|
| `CodeDeployDefault.ECSCanary10Percent5Minutes` | 10% to GREEN, wait 5 min, then 90% to GREEN |
| `CodeDeployDefault.ECSCanary10Percent15Minutes` | Same shape, 15 min wait |

If those windows do not match your needs, define your own:

```hcl
resource "aws_codedeploy_deployment_config" "canary_5_30" {
  deployment_config_name = "Canary5Percent30Minutes"
  compute_platform       = "ECS"

  traffic_routing_config {
    type = "TimeBasedCanary"

    time_based_canary {
      interval   = 30   # minutes between the two steps
      percentage = 5    # initial canary slice
    }
  }
}
```

Then reference it on the deployment group:

```hcl
resource "aws_codedeploy_deployment_group" "ecs" {
  # ... other args ...
  deployment_config_name = aws_codedeploy_deployment_config.canary_5_30.id
}
```

### Auto-rollback with CloudWatch alarms

This is where canary earns its keep. You wire CloudWatch alarms (5xx rate, latency, custom app metrics) into the deployment group. If any alarm fires during the canary window, **CodeDeploy aborts and flips back to BLUE automatically**. No human in the loop.

```hcl
resource "aws_cloudwatch_metric_alarm" "high_5xx" {
  alarm_name          = "bg-app-5xx-spike"
  metric_name         = "HTTPCode_Target_5XX_Count"
  namespace           = "AWS/ApplicationELB"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 10
  comparison_operator = "GreaterThanThreshold"

  dimensions = {
    LoadBalancer = aws_lb.main.arn_suffix
    TargetGroup  = aws_lb_target_group.green.arn_suffix
  }
}

resource "aws_codedeploy_deployment_group" "ecs" {
  # ... other args ...

  alarm_configuration {
    enabled = true
    alarms  = [aws_cloudwatch_metric_alarm.high_5xx.alarm_name]
  }

  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
  }
}
```

### When canary beats Blue/Green

Use canary when:

- The change is risky and you want a real-traffic signal before going to 100%
- You have decent metrics and alarms (without alarms, canary is just a slow Blue/Green)
- The user impact of partial degradation is acceptable for the canary window
- You want regional or A/B style validation

Stick with Blue/Green AllAtOnce when:

- You trust your test suite and pre-prod environment
- You need fast rollback but do not need partial-traffic validation
- Your alarms are not yet trustworthy enough to gate a deploy on

---

## Part 4: Pipeline Integration

The Episode 12 reusable workflow handles **rolling updates**. For Blue/Green and canary the pipeline calls **CodeDeploy** instead of `aws ecs update-service`.

### Rolling deploy (recap from Episode 12)

```yaml
- uses: aws-actions/amazon-ecs-deploy-task-definition@v2
  with:
    task-definition: task-def.json
    service: my-service
    cluster: my-cluster
    wait-for-service-stability: true
```

Same action. No `codedeploy-*` inputs. The ECS service has `deployment_controller.type = ECS`.

### Blue/Green and canary deploy

Same action but with the CodeDeploy inputs filled in:

```yaml
- uses: aws-actions/amazon-ecs-deploy-task-definition@v2
  with:
    task-definition: task-def.json
    service: my-service
    cluster: my-cluster
    codedeploy-appspec: appspec.yaml
    codedeploy-application: bg-app
    codedeploy-deployment-group: bg-app-dg
    wait-for-service-stability: true
```

The action:

1. Registers the new task definition
2. Reads `appspec.yaml` and substitutes the new task definition ARN
3. Calls `aws deploy create-deployment` with that appspec
4. Waits for CodeDeploy to report success or failure

The traffic-shift behaviour (AllAtOnce, Linear, Canary) is decided by the **deployment group config**, not the pipeline. Change strategies by changing the deployment group, not the YAML.

### Switching strategy without touching the pipeline

This is one of the underrated wins of doing Blue/Green properly. The same pipeline code deploys all three strategies. The strategy lives in Terraform on the deployment group:

```hcl
# Switch the whole service from AllAtOnce to canary by changing one line
deployment_config_name = "CodeDeployDefault.ECSCanary10Percent5Minutes"
```

Apply, push, deploy. Pipeline did not change.

---

## Choosing a Strategy

### Decision table

| Scenario | Strategy |
|----------|----------|
| Default for stateless web service | Rolling (`100/200` + circuit breaker) |
| Background workers, no ALB | Rolling |
| Internal tools, low blast radius | Rolling |
| Public service, infrequent deploys, want instant rollback | Blue/Green AllAtOnce |
| Public service, want gradual exposure | Linear or Canary |
| High-risk change with good metrics | Canary + CloudWatch alarms |
| Heavy schema migration | None of these solve it. Decouple migration from deploy. |
| Multi-region with traffic shaping at the edge | Route53 weighted records on top of any of the above |

### Common pitfalls

- **Forgetting `lifecycle.ignore_changes` on Blue/Green resources.** CodeDeploy rewrites the listener and service load_balancer block. Without ignore, every `terraform apply` undoes the last deploy.
- **Two target groups with different health check settings.** They drift. The first time you flip to GREEN, GREEN gets killed for being "unhealthy" by stricter checks. Keep them identical.
- **No alarms on canary.** Canary without alarms is just a slow Blue/Green that wastes 5 minutes per deploy.
- **Database migrations during Blue/Green.** v1 and v2 hit the same DB. If v2's migration removes a column v1 uses, v1 starts erroring during the cutover window. Always run migrations as backwards-compatible: add columns first, deploy code, drop old columns in a later release.
- **Treating rollback as the recovery story.** Rollback gets you back to a known state. It does not fix the bug. Investigate the failure with the old version running.

---

## Common Issues

**"InvalidDeploymentConfigName" when running terraform apply**
You named a custom config the same as an existing CodeDeploy default. Names are unique per account. Pick something that does not start with `CodeDeployDefault.`.

**CodeDeploy says "deployment ready" but stays in that state forever**
You set `action_on_timeout = "STOP_DEPLOYMENT"` and `wait_time_in_minutes` is high. CodeDeploy is waiting for a manual approval. Either approve in the console or set `action_on_timeout = "CONTINUE_DEPLOYMENT"`.

**ECS service stuck after a CodeDeploy deploy fails**
Check the deployment in the CodeDeploy console for the actual error. Common causes: appspec referencing a missing Lambda, IAM role missing `ecs:*` permissions, target group health checks failing on GREEN. Once fixed, the next pipeline run will re-attempt.

**"You cannot specify both load_balancer and CODE_DEPLOY"**
On a fresh service, you must include `load_balancer` so ECS knows which TG to start with. After CodeDeploy takes over, add `lifecycle.ignore_changes = [load_balancer]` so Terraform stops fighting it.

**Blue/Green works in dev but production never cuts traffic over**
Look at the deployment group's `deployment_ready_option`. If it is `STOP_DEPLOYMENT`, the deploy waits forever for manual approval that never comes. Either approve through the CodeDeploy console or change to `CONTINUE_DEPLOYMENT`.

**Cost spike after enabling Blue/Green**
You forgot to set `termination_wait_time_in_minutes` to something sensible. Default is 60 minutes, meaning you pay for the old tasks for an hour after every deploy. 5 minutes is usually enough.

---

## Key Takeaways

1. **Rolling is the default and the right answer most of the time.** Reach for Blue/Green or canary only when you have a concrete reason.
2. **Circuit breaker is not optional.** Enable it on every rolling-update service.
3. **Blue/Green = two target groups + one production listener that gets swapped.** Everything else is plumbing.
4. **CodeDeploy hooks are the real value.** Smoke tests on a test listener catch what unit tests cannot.
5. **Canary without alarms is theatre.** Wire CloudWatch alarms into the deployment group so rollback is automatic.
6. **`lifecycle.ignore_changes`** stops Terraform from fighting CodeDeploy. Set it on `task_definition`, `load_balancer` and `desired_count` on Blue/Green services.
7. **Strategy lives in Terraform, not in the pipeline.** The same GitHub Actions job deploys all three. Switch strategies by changing the deployment group config name.

---

## What's Coming Next

- Infrastructure pipelines (Terraform plan on PR, apply on merge, drift detection)
- ECS auto-scaling (target tracking, step scaling, scheduled)
- Capacity providers (Fargate vs Fargate Spot, mixed strategies)
- Observability (Container Insights, structured logs, alarms)
- Service-to-service networking (Service Connect vs Service Discovery)

---

## File Structure

```
14-deployment-strategies/
├── README.md                          <- You are here
└── examples/
    ├── rolling/
    │   └── main.tf                    <- Rolling update service
    ├── bluegreen/
    │   ├── main.tf                    <- Blue/Green with CodeDeploy
    │   ├── appspec.yaml               <- CodeDeploy appspec for ECS
    │   └── deploy.yml                 <- GitHub Actions workflow snippet
    └── canary/
        └── main.tf                    <- Canary deployment config + alarm
```

---

## Resources

- [ECS Deployment Types](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-types.html)
- [CodeDeploy Compute Platform: ECS](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployment-steps-ecs.html)
- [CodeDeploy AppSpec for ECS](https://docs.aws.amazon.com/codedeploy/latest/userguide/reference-appspec-file-structure.html)
- [aws-actions/amazon-ecs-deploy-task-definition](https://github.com/aws-actions/amazon-ecs-deploy-task-definition)
- [Deployment Circuit Breaker](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-circuit-breaker.html)
- [CodeDeploy Deployment Configurations](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployment-configurations.html)
