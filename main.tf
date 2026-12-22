# =================================================================== locals ===

locals {
  enabled             = module.this.enabled
  fallback_enabled    = var.default_slack_channel != ""
  ssm_param_namespace = "/component/aws-sns-slack-forwarder/${module.this.name}"

  aws_account_id  = data.aws_caller_identity.current.account_id
  aws_region_name = data.aws_region.current.region
  aws_partition   = data.aws_partition.current.partition

  # Lambda environment variables
  lambda_environment = merge(
    {
      SLACK_DEFAULT_CHANNEL   = var.default_slack_channel
      FALLBACK_ENABLED        = local.fallback_enabled
      DEBUG_ENABLED           = var.debug_enabled
      SLACK_TOKEN             = aws_ssm_parameter.slack_token[0].arn
      SNS_ROUTES_PARAM_ARN    = aws_ssm_parameter.route_config[0].arn
      VALIDATE_SNS_SIGNATURES = false
      NOTIFY_ON_SUBSCRIPTION  = true
    },
    var.lambda_environment_variables
  )

  # Filter enabled topics
  topics = local.enabled ? {
    for k, v in var.topics : k => v
    if v.enabled
  } : {}

  # ARNs built from the naming convention (not the aws_sns_topic resource
  # itself) so the KMS key policy can reference them without creating a
  # dependency cycle
  sns_topic_arns = [
    for key, _ in local.topics :
    "arn:${local.aws_partition}:sns:${local.aws_region_name}:${local.aws_account_id}:${module.this.id}-${key}"
  ]

  # Encryption context SNS sets on every Decrypt/GenerateDataKey call made
  # for a topic's messages, regardless of which principal triggers it. This
  # is enforced by KMS itself (bound to the ciphertext), so it scopes a
  # grant to specific topics even for principals where aws:SourceArn /
  # aws:SourceAccount can't be used (see AllowEventBridgeToUseKey below).
  kms_key_policy_encryption_context_condition = length(local.sns_topic_arns) > 0 ? {
    "kms:EncryptionContext:aws:sns:topicArn" = local.sns_topic_arns
  } : {}

  # Default KMS key policy, used when var.kms_key_policy is not provided.
  # Grants key administration to the account root, and scopes CloudWatch,
  # SNS, and EventBridge service access to the current AWS account and to
  # this module's own topics.
  kms_key_policy_default = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableIAMUserPermissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${local.aws_partition}:iam::${local.aws_account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowCloudWatchToUseKey"
        Effect = "Allow"
        Principal = {
          Service = "cloudwatch.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
        Condition = {
          StringEquals = merge(
            { "aws:SourceAccount" = local.aws_account_id },
            local.kms_key_policy_encryption_context_condition
          )
        }
      },
      {
        Sid    = "AllowSNSToUseKey"
        Effect = "Allow"
        Principal = {
          Service = "sns.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
        Condition = {
          StringEquals = merge(
            { "aws:SourceAccount" = local.aws_account_id },
            length(local.sns_topic_arns) > 0 ? { "aws:SourceArn" = local.sns_topic_arns } : {},
            local.kms_key_policy_encryption_context_condition
          )
        }
      },
      {
        Sid    = "AllowEventBridgeToUseKey"
        Effect = "Allow"
        Principal = {
          Service = "events.amazonaws.com"
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey"
        ]
        Resource = "*"
        Condition = {
          StringEquals = local.kms_key_policy_encryption_context_condition
        }
      }
    ]
  })

  kms_key_policy = var.kms_key_policy != null ? var.kms_key_policy : local.kms_key_policy_default

  # Sort route config by priority for deterministic ordering
  # Convert to list with priority-prefixed keys for sorting
  route_config_for_sort = {
    for key, value in var.route_config :
    format("%05d", value.priority) => merge(value, { name = key })
  }
  # Sort by keys (which now have priority prefix)
  route_config_sorted_keys = sort(keys(local.route_config_for_sort))

  # Build final array without priority field
  route_config_array = [
    for sort_key in local.route_config_sorted_keys :
    merge(
      {
        name                  = local.route_config_for_sort[sort_key].name
        sns_topic_arn_pattern = local.route_config_for_sort[sort_key].sns_topic_arn_pattern
        slack_channel_id      = local.route_config_for_sort[sort_key].slack_channel_id
        enabled               = local.route_config_for_sort[sort_key].enabled
      },
      local.route_config_for_sort[sort_key].message_subject_pattern != null ? {
        message_subject_pattern = local.route_config_for_sort[sort_key].message_subject_pattern
      } : {}
    )
  ]
}

# ================================================================= data sources ===

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

# ================================================================== lambda ===

removed {
  from = module.bot_artifact

  lifecycle {
    destroy = false
  }
}

data "buildkit_context" "bot" {
  count = local.enabled ? 1 : 0

  path = abspath("${path.module}/assets/lambda-function")
}

resource "buildkit_artifact" "bot" {
  count = local.enabled ? 1 : 0

  build_context     = abspath("${path.module}/assets/lambda-function")
  dockerfile        = "Dockerfile"
  target            = "package"
  artifact_src_path = "/tmp/package.zip"
  artifact_src_type = "zip"
  artifact_dst_path = "${path.module}/dist/package.zip"

  build_args = {
    BOT_VERSION = var.bot_version
    BOT_REPO    = var.bot_repo
    GOARCH      = var.lambda_config.architecture == "arm64" ? "arm64" : "amd64"
  }

  triggers = {
    context          = data.buildkit_context.bot[0].digest
    force_rebuild_id = var.bot_force_rebuild_id
  }
}

resource "aws_lambda_function" "this" {
  count = local.enabled ? 1 : 0

  function_name                  = module.this.id
  description                    = "SNS Slack Forwarder - Forwards SNS alerts to Slack"
  role                           = aws_iam_role.this[0].arn
  handler                        = "bootstrap"
  runtime                        = var.lambda_config.runtime
  memory_size                    = var.lambda_config.memory_size
  timeout                        = var.lambda_config.timeout
  reserved_concurrent_executions = var.lambda_config.reserved_concurrent_executions
  architectures                  = [var.lambda_config.architecture]

  filename         = buildkit_artifact.bot[0].artifact_path
  source_code_hash = buildkit_artifact.bot[0].artifact_sha256

  environment {
    variables = local.lambda_environment
  }

  depends_on = [
    aws_cloudwatch_log_group.this,
    aws_iam_role_policy.this
  ]

  tags = module.this.tags
}

resource "aws_cloudwatch_log_group" "this" {
  count = local.enabled ? 1 : 0

  name              = "/aws/lambda/${module.this.id}"
  retention_in_days = var.lambda_log_retention_days
  tags              = module.this.tags
}

# ================================================================= ssm params ===

resource "aws_ssm_parameter" "route_config" {
  count = local.enabled ? 1 : 0

  name  = "${local.ssm_param_namespace}/config/routes"
  type  = "String"
  value = jsonencode(local.route_config_array)
}

resource "aws_ssm_parameter" "slack_token" {
  count = local.enabled ? 1 : 0

  name        = "${local.ssm_param_namespace}/tokens/slack"
  description = "Slack token to use for AWS SNS Slack Forwarder"
  type        = "SecureString"
  value       = "placeholder"

  lifecycle {
    ignore_changes = [value]
  }

  tags = module.this.tags
}

# ===================================================================== kms ===

resource "aws_kms_key" "sns" {
  count = local.enabled ? 1 : 0

  description             = "KMS key for SNS topic encryption in ${module.this.id}"
  deletion_window_in_days = 10
  enable_key_rotation     = true

  policy = local.kms_key_policy

  tags = module.this.tags
}

resource "aws_kms_alias" "sns" {
  count = local.enabled ? 1 : 0

  name          = "alias/${module.this.id}-sns"
  target_key_id = aws_kms_key.sns[0].key_id
}

# ================================================================ sns topics ===

resource "aws_sns_topic" "this" {
  for_each = local.topics

  name              = "${module.this.id}-${each.key}"
  kms_master_key_id = aws_kms_key.sns[0].id

  tags = module.this.tags
}

# ---------------------------------------------------------------- sns policy ---
# CloudWatch Alarms can publish to a same-account SNS topic without a resource
# policy at all (AWS carves this out as a special case - the KMS key
# permissions above are the only thing alarms need). EventBridge rules do not
# get that same carve-out: AWS requires an explicit topic policy statement for
# "events.amazonaws.com", or publishes silently fail. Replaces the implicit
# AWS-managed default policy, so the default owner statement is reproduced
# here to avoid any change in who can manage the topic.
resource "aws_sns_topic_policy" "this" {
  for_each = local.topics

  arn = aws_sns_topic.this[each.key].arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DefaultOwnerAccess"
        Effect = "Allow"
        Principal = {
          AWS = "*"
        }
        Action = [
          "SNS:GetTopicAttributes",
          "SNS:SetTopicAttributes",
          "SNS:AddPermission",
          "SNS:RemovePermission",
          "SNS:DeleteTopic",
          "SNS:Subscribe",
          "SNS:ListSubscriptionsByTopic",
          "SNS:Publish",
          "SNS:Receive"
        ]
        Resource = aws_sns_topic.this[each.key].arn
        Condition = {
          StringEquals = {
            "AWS:SourceOwner" = local.aws_account_id
          }
        }
      },
      {
        Sid    = "AllowEventBridgePublish"
        Effect = "Allow"
        Principal = {
          Service = "events.amazonaws.com"
        }
        Action   = "sns:Publish"
        Resource = aws_sns_topic.this[each.key].arn
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = local.aws_account_id
          }
        }
      }
    ]
  })
}

# ========================================================== sns subscriptions ===

resource "aws_sns_topic_subscription" "this" {
  for_each = local.topics

  topic_arn = aws_sns_topic.this[each.key].arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.this[0].arn
}

# ========================================================== lambda permissions ===

resource "aws_lambda_permission" "this" {
  for_each = local.topics

  statement_id  = "AllowExecutionFromSNS${title(each.key)}"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.this[0].function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.this[each.key].arn
}

# ---------------------------------------------------------------------- iam ---

resource "aws_iam_role" "this" {
  count = local.enabled ? 1 : 0

  name        = module.this.id
  description = "IAM role for AWS SNS Slack Forwarder Lambda function"

  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect    = "Allow"
      Principal = { "Service" : "lambda.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = module.this.tags
}

data "aws_iam_policy_document" "this" {
  count = local.enabled ? 1 : 0

  statement {
    sid    = "CloudWatchLogsAccess"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = ["arn:${local.aws_partition}:logs:${local.aws_region_name}:${local.aws_account_id}:log-group:/aws/lambda/${module.this.id}:*"]
  }

  dynamic "statement" {
    for_each = local.enabled ? [1] : []

    content {
      sid    = "SSMParameterAccess"
      effect = "Allow"
      actions = [
        "ssm:GetParameter",
        "ssm:GetParameters",
        "ssm:GetParametersByPath"
      ]
      resources = concat(var.ssm_parameter_arns, [aws_ssm_parameter.slack_token[0].arn, aws_ssm_parameter.route_config[0].arn])
    }
  }
}

resource "aws_iam_role_policy" "this" {
  count = local.enabled ? 1 : 0

  name   = module.this.id
  role   = aws_iam_role.this[0].id
  policy = data.aws_iam_policy_document.this[0].json
}
