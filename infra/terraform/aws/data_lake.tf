locals {
  data_lake_bucket_name = "${var.project_name}-data-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
  data_lake_prefixes = [
    "raw/",
    "processed/",
    "failed/",
    "curated/",
  ]
  data_lake_object_arns = [
    for prefix in local.data_lake_prefixes : "${aws_s3_bucket.data_lake.arn}/${prefix}*"
  ]
}

resource "aws_s3_bucket" "data_lake" {
  bucket        = local.data_lake_bucket_name
  force_destroy = false

  tags = {
    Name = local.data_lake_bucket_name
    Role = "data-lake"
  }

  lifecycle {
    # The lab is approved for permanent retirement. Keep force_destroy disabled
    # so unexpected objects still block deletion, but allow a reviewed destroy.
    prevent_destroy = false
  }
}

resource "aws_s3_bucket_public_access_block" "data_lake" {
  bucket = aws_s3_bucket.data_lake.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "data_lake" {
  bucket = aws_s3_bucket.data_lake.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "data_lake" {
  bucket = aws_s3_bucket.data_lake.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "data_lake" {
  bucket = aws_s3_bucket.data_lake.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "data_lake" {
  bucket = aws_s3_bucket.data_lake.id

  rule {
    id     = "raw-retention"
    status = "Enabled"
    filter { prefix = "raw/" }
    expiration { days = 30 }
    noncurrent_version_expiration { noncurrent_days = 30 }
  }

  rule {
    id     = "processed-retention"
    status = "Enabled"
    filter { prefix = "processed/" }
    expiration { days = 30 }
    noncurrent_version_expiration { noncurrent_days = 30 }
  }

  rule {
    id     = "failed-retention"
    status = "Enabled"
    filter { prefix = "failed/" }
    expiration { days = 14 }
    noncurrent_version_expiration { noncurrent_days = 14 }
  }

  rule {
    id     = "curated-retention"
    status = "Enabled"
    filter { prefix = "curated/" }
    expiration { days = 90 }
    noncurrent_version_expiration { noncurrent_days = 90 }
  }

  rule {
    id     = "bucket-hygiene"
    status = "Enabled"
    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }

    expiration {
      expired_object_delete_marker = true
    }
  }

  depends_on = [aws_s3_bucket_versioning.data_lake]
}

data "aws_iam_policy_document" "data_lake_tls_only" {
  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"
    actions = [
      "s3:*",
    ]
    resources = [
      aws_s3_bucket.data_lake.arn,
      "${aws_s3_bucket.data_lake.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "data_lake" {
  bucket = aws_s3_bucket.data_lake.id
  policy = data.aws_iam_policy_document.data_lake_tls_only.json

  depends_on = [aws_s3_bucket_public_access_block.data_lake]
}

data "aws_iam_policy_document" "application_data_lake" {
  statement {
    sid       = "BucketLocation"
    effect    = "Allow"
    actions   = ["s3:GetBucketLocation"]
    resources = [aws_s3_bucket.data_lake.arn]
  }

  statement {
    sid       = "ListDataZones"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.data_lake.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values = concat(
        local.data_lake_prefixes,
        [for prefix in local.data_lake_prefixes : "${prefix}*"]
      )
    }
  }

  statement {
    sid       = "ReadDataObjects"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = local.data_lake_object_arns
  }

  statement {
    sid       = "WriteDataObjects"
    effect    = "Allow"
    actions   = ["s3:PutObject"]
    resources = local.data_lake_object_arns
  }
}

resource "aws_iam_role_policy" "application_data_lake" {
  name   = "data-lake-runtime"
  role   = aws_iam_role.instance.id
  policy = data.aws_iam_policy_document.application_data_lake.json
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.lab.id
  service_name      = "com.amazonaws.${var.aws_region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.public.id]

  tags = {
    Name = "${var.project_name}-s3"
    Role = "data-lake-access"
  }
}
