# terraform-aws-sns-slack-forwarder

Terraform module to create SNS topics and forward their messages to Slack
channels, routed by topic and subject, through a Lambda function.

## Features

- One module creates the topics, the forwarder and its subscriptions
- Route messages to channels by topic ARN and subject regex, in priority order
- Fall back to a default channel when no route matches
- Topics are encrypted with a customer-managed KMS key
- CloudWatch alarms and EventBridge rules can publish to the topics as is
- Slack token kept in SSM Parameter Store, out of Terraform state
- Pin any release of the forwarder, or build from its default branch

## Usage

```hcl
module "sns_slack_forwarder" {
  source = "github.com/cruxstack/terraform-aws-sns-slack-forwarder?ref=v1.x.x"

  name                  = "alerts"
  default_slack_channel = "C0123456789"

  topics = {
    alerts = {}
  }
}
```

The machine running Terraform needs a BuildKit endpoint, such as Docker Desktop,
OrbStack or `BUILDKIT_HOST`, which builds the
[forwarder](https://github.com/cruxstack/aws-sns-slack-forwarder-go) for the
function's `lambda_config.architecture` (`x86_64` or `arm64`). After the
first apply, put a Slack bot token in the SSM parameter named by the
`ssm_parameter_slack_token_name` output; see [Slack app](#slack-app).

See [`examples/complete`](examples/complete) for several topics and routes.

## Inputs

This module also accepts the [`cloudposse/label/null`](https://registry.terraform.io/modules/cloudposse/label/null/latest) context inputs, such as `name`, `tags` and `context`.

| Name | Description | Type | Default | Required |
| --- | --- | --- | --- | --- |
| `topics` | SNS topics to create and use as triggers for Slack Bot | `map(object)` | n/a | yes |
| `route_config` | Configure how SNS messages are routed to Slack | `map(object)` | `{}` | no |
| `default_slack_channel` | Slack channel ID for use as a fallback for messages that do not match any route | `string` | `""` | no |
| `debug_enabled` | Enable debug logging in Lambda function | `bool` | `false` | no |
| `bot_version` | Version of the SNS Slack Forwarder bot to use. Use 'latest' for the main branch or a specific version tag like 'v0.1.0'. | `string` | `"latest"` | no |
| `lambda_config` | Configuration for the SNS Slack Forwarder Lambda function. | `object` | `{}` | no |
| `lambda_log_retention_days` | Number of days to retain Lambda function logs in CloudWatch Logs. | `number` | `30` | no |
| `kms_key_policy` | Full JSON KMS key policy document to use for the SNS topic encryption key. When null (default), a policy is generated that grants key administration to the account root and scopes CloudWatch, SNS, and EventBridge service access to the current AWS account, with SNS access further scoped to this module's own topics. | `string` | `null` | no |

See the [registry](https://registry.terraform.io/modules/cruxstack/sns-slack-forwarder/aws/latest?tab=inputs)
for every input.

## Outputs

| Name | Description |
| --- | --- |
| `aws_account_id` | AWS account ID |
| `aws_region` | AWS region name |
| `cloudwatch_log_group_arn` | ARN of the CloudWatch Log Group for SNS Slack Forwarder Lambda function logs |
| `cloudwatch_log_group_name` | Name of the CloudWatch Log Group for SNS Slack Forwarder Lambda function logs |
| `kms_key_alias` | Alias of the KMS key used for SNS topic encryption |
| `kms_key_arn` | ARN of the KMS key used for SNS topic encryption |
| `kms_key_id` | ID of the KMS key used for SNS topic encryption |
| `lambda_function_arn` | ARN of the SNS Slack Forwarder Lambda function |
| `lambda_function_invoke_arn` | Invoke ARN of the SNS Slack Forwarder Lambda function |
| `lambda_function_name` | Name of the SNS Slack Forwarder Lambda function |
| `lambda_function_qualified_arn` | Qualified ARN of the SNS Slack Forwarder Lambda function |
| `lambda_role_arn` | ARN of the IAM role used by the SNS Slack Forwarder Lambda function |
| `lambda_role_name` | Name of the IAM role used by the SNS Slack Forwarder Lambda function |
| `sns_topic_arns` | Map of SNS topic names to their ARNs |
| `sns_topic_names` | Map of SNS topic logical names to their AWS names |
| `ssm_parameter_slack_token_arn` | ARN of the SSM parameter storing the Slack token |
| `ssm_parameter_slack_token_name` | Name of the SSM parameter storing the Slack token |

## Slack app

The forwarder posts as a Slack bot with the `chat:write` and
`chat:write.public` scopes.

1. At <https://api.slack.com/apps>, choose **Create New App**, then **From an
   app manifest**, and paste the
   [manifest](assets/slack/slack-app-manifest.yaml). Optionally upload the
   [icon](assets/slack/aws-sns-icon.png) as the app icon.
2. Install the app to your workspace and copy the bot token (`xoxb-...`).
3. Store the token after the first apply. Terraform creates the parameter with
   a placeholder and ignores later changes to its value.

   ```sh
   aws ssm put-parameter --overwrite --type SecureString \
     --name "$(terraform output -raw ssm_parameter_slack_token_name)" \
     --value "xoxb-..."
   ```

The parameter is `/component/aws-sns-slack-forwarder/<name>/tokens/slack`,
where `<name>` is the module's `name` input. With `chat:write.public` the bot
can post to any public channel; invite it to private ones. To find a channel
ID, open the channel's details in Slack.

## Routing

Each SNS message goes to the first enabled route that matches, in ascending
`priority` order. If none matches, it goes to `default_slack_channel`, or is
dropped when that is empty.

| Attribute | Description |
| --- | --- |
| `sns_topic_arn_pattern` | Regex matched against the topic ARN. Defaults to `.*`. |
| `message_subject_pattern` | Optional regex matched against the message subject. |
| `slack_channel_id` | Channel to post matching messages to. |
| `priority` | Order of evaluation, lowest first. Must be unique. |
| `enabled` | Whether the route is used. Defaults to `true`. |

Patterns use Go regex syntax, match anywhere in the string and are case
sensitive; prefix `(?i)` to ignore case.

```hcl
route_config = {
  security_critical = {
    sns_topic_arn_pattern   = ".*security.*"
    message_subject_pattern = "CRITICAL|ALERT"
    slack_channel_id        = "C1234567890"
    priority                = 1
  }
  infra_warnings = {
    sns_topic_arn_pattern   = ".*infrastructure.*"
    message_subject_pattern = "WARNING|ERROR"
    slack_channel_id        = "C0987654321"
    priority                = 2
  }
  everything_else = {
    slack_channel_id = "C1111111111"
    priority         = 3
  }
}
```

Routes are stored in an SSM parameter next to the token. The forwarder reads
both once per Lambda container, so changes reach warm containers only after
they are recycled.

## Lambda settings

`lambda_config` takes these attributes; all are optional.

```hcl
lambda_config = {
  memory_size                    = 256               # 128 to 10240 MB
  timeout                        = 30                # 1 to 900 seconds
  runtime                        = "provided.al2023"
  architecture                   = "x86_64"          # or "arm64"
  reserved_concurrent_executions = -1                # -1 is unreserved
}
```

The Lambda role can write to its own log group and read the token and route
parameters, plus any parameters listed in `ssm_parameter_arns`.

## Topic and key policies

The topics share one KMS key, with rotation on. Its default policy gives the
account root full access and lets three services use the key for this module's
topics only:

- `cloudwatch.amazonaws.com` and `sns.amazonaws.com`, limited to this account
  by `aws:SourceAccount`; SNS is also limited to these topics by
  `aws:SourceArn`.
- `events.amazonaws.com`, limited only by the
  `kms:EncryptionContext:aws:sns:topicArn` condition. AWS does not support
  `aws:SourceAccount` or `aws:SourceArn` for this grant, and adding them breaks
  EventBridge publishes.
- All three statements carry the encryption context condition, which KMS
  enforces against the ciphertext itself.

Each topic also has a policy that keeps the default owner access and lets
EventBridge in the same account publish. CloudWatch alarms need no topic
policy statement, but EventBridge rules do, so rules in this account can
target the topics directly.

To replace the generated key policy, set `kms_key_policy` to a full JSON policy
document.

## Troubleshooting

If messages don't reach Slack:

- Read the function's logs, named by the `cloudwatch_log_group_name` output.
- Check that the token parameter holds a valid `xoxb-` token, not the
  placeholder.
- Check route priorities and patterns against the topic ARN and subject.
- Set `debug_enabled = true` to log how each route is matched.
- Publish a test message with a known subject:

  ```sh
  aws sns publish --topic-arn <topic-arn> --subject "Test" --message "Test"
  ```

## License

Apache-2.0. See [LICENSE](LICENSE).
