data "aws_caller_identity" "current" {}

locals {
  # Bucket names are global; the account ID keeps this one unique
  state_bucket_name = "eks-lab-tfstate-${data.aws_caller_identity.current.account_id}"
}

# -----------------------------------------------------------------------------
# Terraform remote state bucket
# -----------------------------------------------------------------------------

resource "aws_s3_bucket" "tfstate" {
  bucket = local.state_bucket_name

  # Losing state for a live cluster is painful; make destroying it deliberate
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  versioning_configuration {
    status = "Enabled"
  }
}

# SSE-S3 rather than a customer-managed KMS key: free, and enough for a lab.
# (A CMK costs ~US$1/month and is what you'd use in production for key policy control.)
resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Keep old state versions for recovery, but don't let them pile up forever
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.tfstate]
}

# Deny any non-TLS access to state
resource "aws_s3_bucket_policy" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.tfstate.arn,
          "${aws_s3_bucket.tfstate.arn}/*",
        ]
        Condition = {
          Bool = { "aws:SecureTransport" = "false" }
        }
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.tfstate]
}

# -----------------------------------------------------------------------------
# Cost guardrail: monthly budget with email alerts
# -----------------------------------------------------------------------------

resource "aws_budgets_budget" "lab" {
  name         = "eks-lab-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.budget_limit_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # One alert per actual-spend threshold (default: $10 / $25 / $50)
  dynamic "notification" {
    for_each = var.budget_alert_thresholds_usd

    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "ABSOLUTE_VALUE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_email]
    }
  }

  # Early warning: AWS forecasts you'll blow the whole budget this month
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_email]
  }
}

# -----------------------------------------------------------------------------
# EC2 Spot service-linked role (account-wide, one-time)
# -----------------------------------------------------------------------------
# EC2 needs this role before anything can launch spot instances. The console
# creates it on first use, but an account managed only through Terraform never
# gets it. Karpenter's role is (rightly) not allowed to create IAM roles, so
# without this every spot launch fails with ServiceLinkedRoleCreationNotPermitted
# and Karpenter silently falls back to on-demand. Lives here, not envs/lab,
# because it must survive every lab teardown.
resource "aws_iam_service_linked_role" "spot" {
  aws_service_name = "spot.amazonaws.com"
  description      = "Lets EC2 launch spot instances (needed by Karpenter)"
}

# -----------------------------------------------------------------------------
# Container registries for the app services
# -----------------------------------------------------------------------------
# Here, not in envs/lab, because images must survive every lab teardown: the
# next `up.sh` pulls the same tags ArgoCD was pointing at. Storage for a few
# small images costs cents a month.

resource "aws_ecr_repository" "app" {
  for_each = toset(var.app_repositories)

  name = each.key

  # A tag means one image forever. Re-pushing `abc1234` with different
  # content is rejected, so the tag in git always says exactly what ran.
  image_tag_mutability = "IMMUTABLE"

  # Free basic scanning (OS package CVEs) on every push
  image_scanning_configuration {
    scan_on_push = true
  }

  # Lets `terraform destroy` remove a repo that still holds images. Only
  # matters if you ever tear down bootstrap itself.
  force_delete = true
}

resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last ${var.ecr_keep_images} images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = var.ecr_keep_images
      }
      action = { type = "expire" }
    }]
  })
}
