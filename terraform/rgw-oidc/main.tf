locals {
  # Strip scheme and trailing slash to build the IAM condition prefix
  # (e.g. "https://oidc.konflux.example.com" -> "oidc.konflux.example.com").
  issuer_url_trimmed = trimsuffix(var.konflux_oidc_issuer_url, "/")
  issuer_host_path   = replace(local.issuer_url_trimmed, "/^https?:///", "")

  staging_prefix_clean    = trim(var.staging_prefix, "/")
  production_prefix_clean = trim(var.production_prefix, "/")
  ci_prefix_clean         = trim(var.ci_prefix, "/")

  staging_subject    = "system:serviceaccount:${var.managed_namespace}:${var.staging_service_account}"
  production_subject = "system:serviceaccount:${var.managed_namespace}:${var.production_service_account}"

  bucket_arn         = "arn:aws:s3:::${var.bucket_name}"
  ci_bucket_trimmed  = var.ci_bucket_name != null ? trimspace(var.ci_bucket_name) : ""
  separate_ci_bucket = local.ci_bucket_trimmed != "" && local.ci_bucket_trimmed != var.bucket_name
  ci_bucket_name_eff = local.separate_ci_bucket ? local.ci_bucket_trimmed : var.bucket_name
  ci_bucket_arn      = "arn:aws:s3:::${local.ci_bucket_name_eff}"
  ci_object_arn      = local.ci_prefix_clean != "" ? "${local.ci_bucket_arn}/${local.ci_prefix_clean}/*" : "${local.ci_bucket_arn}/*"

  staging_list_statements = concat(
    [
      {
        Sid      = "ListStagingPrefix"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.bucket_arn]
        Condition = {
          StringLike = {
            "s3:prefix" = concat(
              [
                local.staging_prefix_clean,
                "${local.staging_prefix_clean}/*",
              ],
              local.separate_ci_bucket ? [] : [
                local.ci_prefix_clean,
                "${local.ci_prefix_clean}/*",
              ],
            )
          }
        }
      }
    ],
    local.separate_ci_bucket ? [
      merge(
        {
          Sid      = "ListDedicatedCIBucket"
          Effect   = "Allow"
          Action   = ["s3:ListBucket"]
          Resource = [local.ci_bucket_arn]
        },
        local.ci_prefix_clean != "" ? {
          Condition = {
            StringLike = {
              "s3:prefix" = [
                local.ci_prefix_clean,
                "${local.ci_prefix_clean}/*",
              ]
            }
          }
        } : {},
      )
    ] : [],
  )

  thumbprints = length(var.oidc_thumbprints) > 0 ? var.oidc_thumbprints : [
    data.tls_certificate.konflux_oidc[0].certificates[0].sha1_fingerprint
  ]
}

# Automatically fetch the Konflux K8s OIDC issuer's TLS certificate SHA-1 thumbprint
# unless explicit thumbprints were supplied via var.oidc_thumbprints.
data "tls_certificate" "konflux_oidc" {
  count = length(var.oidc_thumbprints) == 0 ? 1 : 0
  url   = local.issuer_url_trimmed
}

# 1. Register the Konflux Kubernetes cluster as a trusted OIDC Identity Provider in Ceph RGW.
resource "radosgw_iam_openid_connect_provider" "konflux" {
  url             = local.issuer_url_trimmed
  client_id_list  = [var.oidc_audience]
  thumbprint_list = local.thumbprints
}

# 2. Provision the Ceph RGW S3 bucket hosting YUM/DNF and APT package repositories.
resource "radosgw_s3_bucket" "packages" {
  bucket = var.bucket_name
  tags   = var.tags
}

resource "radosgw_s3_bucket_policy" "public_read" {
  count  = var.public_read_packages ? 1 : 0
  bucket = radosgw_s3_bucket.packages.bucket

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "PublicReadPublishedRepos"
        Effect    = "Allow"
        Principal = "*"
        Action    = ["s3:GetObject"]
        Resource = concat(
          [
            "${local.bucket_arn}/${local.staging_prefix_clean}/*",
            "${local.bucket_arn}/${local.production_prefix_clean}/*",
          ],
          local.separate_ci_bucket ? [] : ["${local.bucket_arn}/${local.ci_prefix_clean}/*"],
        )
      }
    ]
  })
}

resource "radosgw_s3_bucket_lifecycle_configuration" "packages" {
  bucket = radosgw_s3_bucket.packages.bucket

  lifecycle {
    precondition {
      condition     = local.separate_ci_bucket || local.ci_prefix_clean != ""
      error_message = "ci_prefix must be non-empty when sharing bucket_name so lifecycle expiration does not expire staging/ or releases/."
    }
  }

  dynamic "rule" {
    for_each = local.separate_ci_bucket ? [] : [1]
    content {
      id     = "expire-ephemeral-ci-packages"
      status = "Enabled"

      filter {
        prefix = "${local.ci_prefix_clean}/"
      }

      expiration {
        days = var.ci_expiration_days
      }
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# 2b. Optional dedicated Ceph RGW S3 bucket for ephemeral CI packages (with 7-day default lifecycle expiration).
resource "radosgw_s3_bucket" "ci" {
  count  = local.separate_ci_bucket ? 1 : 0
  bucket = local.ci_bucket_name_eff
  tags   = merge(var.tags, { environment = "ci" })
}

resource "radosgw_s3_bucket_policy" "ci_public_read" {
  count  = local.separate_ci_bucket && var.public_read_packages ? 1 : 0
  bucket = radosgw_s3_bucket.ci[0].bucket

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "PublicReadCIPackages"
        Effect    = "Allow"
        Principal = "*"
        Action    = ["s3:GetObject"]
        Resource  = [local.ci_object_arn]
      }
    ]
  })
}

resource "radosgw_s3_bucket_lifecycle_configuration" "ci" {
  count  = local.separate_ci_bucket ? 1 : 0
  bucket = radosgw_s3_bucket.ci[0].bucket

  rule {
    id     = "expire-ephemeral-ci-packages"
    status = "Enabled"

    dynamic "filter" {
      for_each = local.ci_prefix_clean != "" ? [1] : []
      content {
        prefix = "${local.ci_prefix_clean}/"
      }
    }

    expiration {
      days = var.ci_expiration_days
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

# 3. Staging (+ CI) publisher IAM Role assumed via STS AssumeRoleWithWebIdentity.
resource "radosgw_iam_role" "konflux_staging" {
  name                 = var.staging_role_name
  path                 = "/"
  description          = "Assumed via OIDC by Konflux managed release ServiceAccount (${local.staging_subject}) to publish staging/CI Ceph packages"
  max_session_duration = var.max_session_duration
  tags                 = merge(var.tags, { environment = "staging" })

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowKonfluxManagedReleaseStagingOIDC"
        Effect = "Allow"
        Principal = {
          Federated = [radosgw_iam_openid_connect_provider.konflux.arn]
        }
        Action = ["sts:AssumeRoleWithWebIdentity"]
        Condition = {
          StringEquals = {
            "${local.issuer_host_path}:sub" = local.staging_subject
            "${local.issuer_host_path}:aud" = var.oidc_audience
          }
        }
      }
    ]
  })
}

resource "radosgw_iam_role_policy" "konflux_staging_s3" {
  role = radosgw_iam_role.konflux_staging.name
  name = "ceph-packages-staging-rw"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      local.staging_list_statements,
      [
        {
          Sid    = "ReadWriteStagingAndCIPackages"
          Effect = "Allow"
          Action = [
            "s3:GetObject",
            "s3:PutObject",
            "s3:PutObjectAcl",
            "s3:DeleteObject",
            "s3:AbortMultipartUpload",
            "s3:ListMultipartUploadParts",
          ]
          Resource = [
            "${local.bucket_arn}/${local.staging_prefix_clean}/*",
            local.ci_object_arn,
          ]
        }
      ],
    )
  })
}

# 4. Production publisher IAM Role (strictly scoped to the releases/ prefix).
resource "radosgw_iam_role" "konflux_production" {
  name                 = var.production_role_name
  path                 = "/"
  description          = "Assumed via OIDC by Konflux managed release ServiceAccount (${local.production_subject}) to publish production Ceph packages"
  max_session_duration = var.max_session_duration
  tags                 = merge(var.tags, { environment = "production" })

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowKonfluxManagedReleaseProductionOIDC"
        Effect = "Allow"
        Principal = {
          Federated = [radosgw_iam_openid_connect_provider.konflux.arn]
        }
        Action = ["sts:AssumeRoleWithWebIdentity"]
        Condition = {
          StringEquals = {
            "${local.issuer_host_path}:sub" = local.production_subject
            "${local.issuer_host_path}:aud" = var.oidc_audience
          }
        }
      }
    ]
  })
}

resource "radosgw_iam_role_policy" "konflux_production_s3" {
  role = radosgw_iam_role.konflux_production.name
  name = "ceph-packages-production-rw"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListProductionPrefix"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [local.bucket_arn]
        Condition = {
          StringLike = {
            "s3:prefix" = [
              "${local.production_prefix_clean}",
              "${local.production_prefix_clean}/*",
            ]
          }
        }
      },
      {
        Sid    = "ReadWriteProductionPackages"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:PutObjectAcl",
          "s3:DeleteObject",
          "s3:AbortMultipartUpload",
          "s3:ListMultipartUploadParts",
        ]
        Resource = [
          "${local.bucket_arn}/${local.production_prefix_clean}/*",
        ]
      }
    ]
  })
}
