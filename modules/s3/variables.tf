variable "project" {
  description = "Project prefix: aa-cis"
  type        = string
  default     = "aa-cis"
}

variable "environment" {
  description = "dev | staging | prod"
  type        = string
}

variable "allowed_role_arns" {
  description = "List of IAM Role ARNs allowed to access CIS S3 buckets (Lambda + ECS task roles)"
  type        = list(string)
}

variable "tags" {
  description = "Common tags applied to all resources"
  type        = map(string)
  default     = {}
}

variable "bronze_cloudfront_read" {
  description = "AA-844: when set, the bronze bucket policy lets this CloudFront distribution (origin access control) GetObject under <prefix>/ only. null = no CloudFront access. AA-1480: deny_tag = the object tag that makes one object unreadable for that distribution."
  type = object({
    distribution_arn = string
    prefix           = string
    deny_tag         = optional(object({ key = string, value = string }))
  })
  default  = null
  nullable = true
}

variable "noncurrent_version_days" {
  description = "AA-1265: days an older (noncurrent) version of an object stays in the six CIS buckets before S3 deletes it. Erased tenant files leave every copy within the erasure promise (root DPA 11.3, data standard DM-7.1 row \"S3 older versions\"); 30 days is also the undo window for an overwrite or a delete."
  type        = number
  default     = 30

  validation {
    condition     = var.noncurrent_version_days >= 1 && var.noncurrent_version_days <= 30
    error_message = "noncurrent_version_days must be between 1 and 30 (the erasure promise, root DM-7.1)."
  }
}
