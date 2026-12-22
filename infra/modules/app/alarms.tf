# Deployment alarms. Each ECS service watches its own alarm during a blue/green deployment
# (ecs.tf, `alarms`): if it fires before the bake time ends, ECS moves traffic back to the previous
# version by itself, even when nobody is watching the pipeline.
#
# The metric adds up a service's two target groups, because either one can be live after a
# deployment. Target 5xx = errors the application returned (load-balancer 5xx such as "no healthy
# target" are already covered by the health checks and the circuit breaker).

locals {
  rollback_alarm_target_groups = {
    backend  = [aws_lb_target_group.backend, aws_lb_target_group.backend_green]
    frontend = [aws_lb_target_group.frontend, aws_lb_target_group.frontend_green]
  }
}

resource "aws_cloudwatch_metric_alarm" "deployment_5xx" {
  for_each = local.rollback_alarm_target_groups

  alarm_name          = "${var.name}-${each.key}-deployment-5xx"
  alarm_description   = "Rolls back a ${each.key} deployment: more than ${var.rollback_alarm_5xx_per_minute} target 5xx responses per minute, 2 minutes in a row."
  comparison_operator = "GreaterThanThreshold"
  threshold           = var.rollback_alarm_5xx_per_minute
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  treat_missing_data  = "notBreaching" # no traffic is not an error

  metric_query {
    id          = "errors"
    expression  = "FILL(blue, 0) + FILL(green, 0)"
    label       = "${each.key} target 5xx (both target groups)"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = { blue = each.value[0], green = each.value[1] }

    content {
      id = metric_query.key

      metric {
        namespace   = "AWS/ApplicationELB"
        metric_name = "HTTPCode_Target_5XX_Count"
        stat        = "Sum"
        period      = 60

        dimensions = {
          LoadBalancer = aws_lb.this.arn_suffix
          TargetGroup  = metric_query.value.arn_suffix
        }
      }
    }
  }
}
