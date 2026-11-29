output "bedrock_invoker_role_arn" {
  value = aws_iam_role.bedrock_invoker.arn
}

# AA-1197 (S299): the read-only cost role the CIS Cost Explorer client assumes (ExternalId in cost_explorer_reader.tf).
output "cost_explorer_reader_role_arn" {
  value = aws_iam_role.cost_explorer_reader.arn
}
