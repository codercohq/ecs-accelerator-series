# Canary deploy on top of Blue/Green.
#
# This file shows ONLY the canary-specific bits. Combine with the rest of
# ../bluegreen/main.tf (target groups, listeners, ECS service, IAM).
#
# Two changes vs Blue/Green AllAtOnce:
#   1. Custom deployment_config (or use a built-in canary config)
#   2. CloudWatch alarms wired into the deployment group for auto-rollback
#
# Read in conjunction with ../README.md Part 3.

variable "alb_arn_suffix" {
  type        = string
  description = "ARN suffix of the ALB (output of aws_lb.main.arn_suffix)"
}

variable "green_tg_arn_suffix" {
  type        = string
  description = "ARN suffix of the green target group"
}

# --- Custom canary config: 5% for 30 minutes, then 95% --------------------

resource "aws_codedeploy_deployment_config" "canary_5_30" {
  deployment_config_name = "Canary5Percent30Minutes"
  compute_platform       = "ECS"

  traffic_routing_config {
    type = "TimeBasedCanary"

    time_based_canary {
      interval   = 30 # minutes between the two steps
      percentage = 5  # initial canary slice
    }
  }
}

# --- Alarms that gate the deploy ------------------------------------------

resource "aws_cloudwatch_metric_alarm" "high_5xx" {
  alarm_name          = "bg-demo-green-5xx-spike"
  metric_name         = "HTTPCode_Target_5XX_Count"
  namespace           = "AWS/ApplicationELB"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 10
  comparison_operator = "GreaterThanThreshold"

  dimensions = {
    LoadBalancer = var.alb_arn_suffix
    TargetGroup  = var.green_tg_arn_suffix
  }
}

resource "aws_cloudwatch_metric_alarm" "high_latency" {
  alarm_name          = "bg-demo-green-latency-p99"
  metric_name         = "TargetResponseTime"
  namespace           = "AWS/ApplicationELB"
  extended_statistic  = "p99"
  period              = 60
  evaluation_periods  = 3
  threshold           = 1.5
  comparison_operator = "GreaterThanThreshold"

  dimensions = {
    LoadBalancer = var.alb_arn_suffix
    TargetGroup  = var.green_tg_arn_suffix
  }
}

# --- Use these on the deployment group ------------------------------------
#
# In your aws_codedeploy_deployment_group resource, swap in the canary
# config and add an alarm_configuration block:
#
# resource "aws_codedeploy_deployment_group" "ecs" {
#   # ... existing args ...
#
#   deployment_config_name = aws_codedeploy_deployment_config.canary_5_30.id
#
#   alarm_configuration {
#     enabled = true
#     alarms  = [
#       aws_cloudwatch_metric_alarm.high_5xx.alarm_name,
#       aws_cloudwatch_metric_alarm.high_latency.alarm_name,
#     ]
#   }
#
#   auto_rollback_configuration {
#     enabled = true
#     events  = ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
#   }
# }
#
# If either alarm fires during the canary window, CodeDeploy stops the
# deploy and flips traffic back to BLUE automatically. No human in the loop.
