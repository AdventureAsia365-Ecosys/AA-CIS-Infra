# Fixture of tools/terraform/tests/test_log_retention_guard.py (S301): one log group with no retention and one Lambda
# with no log group. Never applied; invented names.

resource "aws_cloudwatch_log_group" "no_retention" {
  name = "/aws/lambda/demo-covered"
}

resource "aws_lambda_function" "covered" {
  function_name = "demo-covered"
  role          = "demo"
}

resource "aws_lambda_function" "uncovered" {
  function_name = "demo-uncovered"
  role          = "demo"
}
