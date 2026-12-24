# -----------------------------------------------------------------------------
# Development Standalone Ceph RGW on a PersistentVolumeClaim
#
# Uses the official public multi-arch Standalone RGW image
# (icr.io/cpopen/ibm-ceph/rgw-standalone-rhel10:v9.9.2) running the RADOS-less
# POSIX storage driver directly on a Kubernetes ReadWriteOnce PVC (zero MONs,
# OSDs, or Rook required).
#
# All three stateful paths are persisted onto a single PVC via subPath mounts:
#   - posix   -> /var/lib/ceph/rgw_posix_driver (buckets & object files + xattrs)
#   - db      -> /var/lib/ceph/rgw_posix_db     (LMDB bucket-listing caches)
#   - radosgw -> /var/lib/ceph/radosgw          (ceph.conf + SQLite user/config DBs)
#
# Two dev modes controlled by var.dev_rgw_enable_sts:
#   - true (default — mirrors production keyless OIDC STS):
#       Enables `rgw_s3_auth_use_sts = true` with a random 16-hex `rgw_sts_key`
#       and grants the bootstrap admin user `oidc-provider=*;roles=*;buckets=*`
#       caps. Point `terraform/rgw-oidc` at this endpoint to create the OIDC
#       provider, bucket (+ 7d ci/ lifecycle), and staging/production IAM roles
#       with ZERO static RGW Secrets in Konflux!
#   - false (static-key shortcut, no terraform/rgw-oidc needed):
#       Uses the container's stock entrypoint, auto-creates the package bucket
#       with public-read and 7-day ci/ lifecycle via a Job, and provisions the
#       fallback `ceph-rgw-s3-credentials` Secret in managed_namespace.
# -----------------------------------------------------------------------------

resource "random_id" "dev_rgw_access_key" {
  count       = var.dev_standalone_rgw && var.dev_rgw_access_key == null ? 1 : 0
  byte_length = 10
}

resource "random_password" "dev_rgw_secret_key" {
  count   = var.dev_standalone_rgw && var.dev_rgw_secret_key == null ? 1 : 0
  length  = 40
  special = false
}

resource "random_id" "dev_rgw_sts_key" {
  count       = var.dev_standalone_rgw && var.dev_rgw_enable_sts ? 1 : 0
  byte_length = 8
}

locals {
  dev_rgw_access_key_eff = var.dev_standalone_rgw ? (
    var.dev_rgw_access_key != null ? var.dev_rgw_access_key : upper(random_id.dev_rgw_access_key[0].hex)
  ) : null

  dev_rgw_secret_key_eff = var.dev_standalone_rgw ? (
    var.dev_rgw_secret_key != null ? var.dev_rgw_secret_key : random_password.dev_rgw_secret_key[0].result
  ) : null

  dev_rgw_sts_key_eff = var.dev_standalone_rgw && var.dev_rgw_enable_sts ? random_id.dev_rgw_sts_key[0].hex : null

  dev_rgw_internal_endpoint = var.dev_standalone_rgw ? "http://ceph-rgw-dev.${var.dev_rgw_namespace}.svc.cluster.local:7480" : null

  dev_rgw_ingress_enabled = var.dev_standalone_rgw && (var.dev_rgw_ingress_fqdn != null ? trimspace(var.dev_rgw_ingress_fqdn) : "") != ""
  dev_rgw_ingress_class   = var.dev_rgw_ingress_class != null ? var.dev_rgw_ingress_class : var.ui_ingress_class

  # Only auto-create static Secret / pre-create bucket when STS mode is disabled
  # (in STS mode, terraform/rgw-oidc manages the bucket, lifecycle, and IAM roles).
  dev_rgw_static_mode = var.dev_standalone_rgw && !var.dev_rgw_enable_sts
}

resource "kubernetes_namespace_v1" "dev_rgw" {
  count = var.dev_standalone_rgw ? 1 : 0

  metadata {
    name = var.dev_rgw_namespace
    labels = {
      "app.kubernetes.io/name"       = "ceph-rgw-dev"
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }
}

resource "kubernetes_secret_v1" "dev_rgw_credentials" {
  count = var.dev_standalone_rgw ? 1 : 0

  metadata {
    name      = "ceph-rgw-dev-credentials"
    namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
  }

  data = merge(
    {
      AWS_ACCESS_KEY_ID     = local.dev_rgw_access_key_eff
      AWS_SECRET_ACCESS_KEY = local.dev_rgw_secret_key_eff
    },
    var.dev_rgw_enable_sts ? {
      RGW_STS_KEY = local.dev_rgw_sts_key_eff
    } : {},
  )
}

# In static-only dev mode (dev_rgw_enable_sts = false), wire the fallback Secret
# in ceph-release-tenant. In STS mode (default), NO static Secret is created in
# managed_namespace — Konflux authenticates keylessly via OIDC STS.
resource "kubernetes_secret_v1" "ceph_managed_dev_rgw_credentials" {
  count = local.dev_rgw_static_mode && var.create_ceph_namespaces ? 1 : 0

  metadata {
    name      = "ceph-rgw-s3-credentials"
    namespace = kubernetes_namespace_v1.ceph_managed[0].metadata[0].name
    labels = {
      "app.kubernetes.io/managed-by" = "terraform"
      "ceph-konflux/dev-rgw"         = "true"
    }
  }

  data = {
    AWS_ACCESS_KEY_ID     = local.dev_rgw_access_key_eff
    AWS_SECRET_ACCESS_KEY = local.dev_rgw_secret_key_eff
  }
}

resource "kubernetes_persistent_volume_claim_v1" "dev_rgw" {
  count = var.dev_standalone_rgw ? 1 : 0

  metadata {
    name      = "ceph-rgw-dev-data"
    namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "ceph-rgw-dev"
    }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = var.dev_rgw_storage_class

    resources {
      requests = {
        storage = var.dev_rgw_storage_size
      }
    }
  }
}

resource "kubernetes_config_map_v1" "dev_rgw_bootstrap" {
  count = var.dev_standalone_rgw ? 1 : 0

  metadata {
    name      = "ceph-rgw-dev-bootstrap"
    namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
  }

  data = {
    # Wrapper script used when dev_rgw_enable_sts = true: writes ceph.conf with
    # STS enabled, creates/rotates user zippy with oidc-provider/roles/buckets
    # admin caps (preserving PV bucket data), fixes ceph:ceph ownership, and
    # execs /usr/bin/rgw-standalone.
    "start-rgw-sts.sh" = <<-SH
      #!/usr/bin/env bash
      set -euo pipefail

      CEPH_CONF_DIR="/var/lib/ceph/radosgw"
      CEPH_CONF="$${CEPH_CONF_DIR}/ceph.conf"
      mkdir -p "$${RGW_POSIX_BASE_PATH}" \
               "$${RGW_POSIX_DATABASE_ROOT}" \
               "$${RGW_POSIX_DATABASE_ROOT}/rgw_posix_lmdbs" \
               "$${CEPH_CONF_DIR}"

      cat > "$${CEPH_CONF}" <<EOF
      [client]
          rgw backend store = posix
          rgw config store = dbstore
          rgw_posix_base_path = $${RGW_POSIX_BASE_PATH}
          rgw_posix_database_root = $${RGW_POSIX_DATABASE_ROOT}
          rgw_s3_auth_use_sts = true
          rgw_sts_key = $${RGW_STS_KEY}
          rgw_enable_jwks_url_verification = $${RGW_VERIFY_JWKS_TLS:-true}
          rgw_verify_ssl = $${RGW_VERIFY_JWKS_TLS:-true}
      EOF

      if ! rgw-standalone-admin -c "$${CEPH_CONF}" user info --uid=zippy &>/dev/null; then
        rgw-standalone-admin -c "$${CEPH_CONF}" user create \
          --uid zippy \
          --display-name "Standalone RGW Bootstrap Admin" \
          --access-key "$${AWS_ACCESS_KEY_ID}" \
          --secret-key "$${AWS_SECRET_ACCESS_KEY}" \
          --caps="oidc-provider=*;roles=*;buckets=*;users=*;metadata=*;usage=*" >/dev/null
      else
        rgw-standalone-admin -c "$${CEPH_CONF}" key create \
          --uid zippy \
          --access-key "$${AWS_ACCESS_KEY_ID}" \
          --secret-key "$${AWS_SECRET_ACCESS_KEY}" >/dev/null || true
        rgw-standalone-admin -c "$${CEPH_CONF}" caps add \
          --uid zippy \
          --caps="oidc-provider=*;roles=*;buckets=*;users=*;metadata=*;usage=*" >/dev/null || true
      fi

      if [[ -n "$${RGW_USER_QUOTA_MAX_SIZE:-}" ]]; then
        rgw-standalone-admin -c "$${CEPH_CONF}" quota set --uid=zippy --quota-scope=user --max-size="$${RGW_USER_QUOTA_MAX_SIZE}" >/dev/null
        rgw-standalone-admin -c "$${CEPH_CONF}" quota enable --uid=zippy --quota-scope=user >/dev/null
      fi

      chown -R ceph:ceph "$${RGW_POSIX_BASE_PATH}" "$${RGW_POSIX_DATABASE_ROOT}" "$${CEPH_CONF_DIR}" 2>/dev/null || true

      exec /usr/bin/rgw-standalone \
        -c "$${CEPH_CONF}" \
        --cluster ceph \
        --setuser ceph \
        --setgroup ceph \
        --default-log-to-stderr=true \
        --err-to-stderr=true \
        --default-log-to-file=false \
        --foreground \
        -n client.rgw \
        --no-mon-config \
        --rgw-frontends "beast port=7480"
    SH

    "bootstrap-bucket.py" = <<-PY
      #!/usr/bin/env python3
      """Idempotently create the Standalone RGW package bucket, public-read policy, and CI lifecycle rule."""
      import base64
      import datetime
      import hashlib
      import hmac
      import json
      import os
      import time
      import urllib.error
      import urllib.parse
      import urllib.request

      ep = os.environ["RGW_ENDPOINT"].rstrip("/")
      bucket = os.environ["RGW_BUCKET"]
      ci_days = int(os.environ.get("RGW_CI_DAYS", "7"))
      public_read = os.environ.get("RGW_PUBLIC_READ", "true").lower() == "true"
      ak = os.environ["AWS_ACCESS_KEY_ID"]
      sk = os.environ["AWS_SECRET_ACCESS_KEY"]
      region = "default"
      host = urllib.parse.urlparse(ep).netloc

      for _ in range(120):
          try:
              urllib.request.urlopen(ep + "/", timeout=3).read()
              break
          except Exception:
              time.sleep(1)
      else:
          raise SystemExit(f"Timed out waiting for Standalone RGW at {ep}")

      def s3_req(method, path, query="", body=b"", content_type="application/xml", add_md5=False):
          now = datetime.datetime.now(datetime.timezone.utc)
          amz_date = now.strftime("%Y%m%dT%H%M%SZ")
          date_stamp = now.strftime("%Y%m%d")
          payload_hash = hashlib.sha256(body).hexdigest()
          hdrs = {
              "host": host,
              "x-amz-content-sha256": payload_hash,
              "x-amz-date": amz_date,
          }
          if add_md5:
              hdrs["content-md5"] = base64.b64encode(hashlib.md5(body).digest()).decode()
          if body:
              hdrs["content-type"] = content_type
          signed = ";".join(sorted(hdrs))
          canon_hdrs = "".join(f"{k}:{hdrs[k]}\n" for k in sorted(hdrs))
          canon_req = "\n".join([method, path, query, canon_hdrs, signed, payload_hash])
          scope = f"{date_stamp}/{region}/s3/aws4_request"
          sts = "\n".join([
              "AWS4-HMAC-SHA256",
              amz_date,
              scope,
              hashlib.sha256(canon_req.encode()).hexdigest(),
          ])
          def sign(key, msg):
              return hmac.new(key, msg.encode(), hashlib.sha256).digest()
          k = sign(sign(sign(sign(("AWS4" + sk).encode(), date_stamp), region), "s3"), "aws4_request")
          sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
          req_hdrs = {k: v for k, v in hdrs.items() if k != "host"}
          req_hdrs["Authorization"] = (
              f"AWS4-HMAC-SHA256 Credential={ak}/{scope}, SignedHeaders={signed}, Signature={sig}"
          )
          url = f"{ep}{path}" + (f"?{query}" if query else "")
          req = urllib.request.Request(url, data=body if body else None, headers=req_hdrs, method=method)
          try:
              with urllib.request.urlopen(req, timeout=15) as resp:
                  return resp.status, resp.read().decode()
          except urllib.error.HTTPError as exc:
              return exc.code, exc.read().decode()

      st, out = s3_req("PUT", f"/{bucket}")
      if st not in (200, 409):
          raise SystemExit(f"Failed creating bucket {bucket}: HTTP {st}: {out}")
      print(f"Bucket {bucket}: HTTP {st}")

      if public_read:
          policy = json.dumps({
              "Version": "2012-10-17",
              "Statement": [{
                  "Sid": "PublicReadPublishedRepos",
                  "Effect": "Allow",
                  "Principal": "*",
                  "Action": ["s3:GetObject"],
                  "Resource": [
                      f"arn:aws:s3:::{bucket}/staging/*",
                      f"arn:aws:s3:::{bucket}/releases/*",
                      f"arn:aws:s3:::{bucket}/ci/*",
                  ],
              }],
          }).encode()
          st, out = s3_req("PUT", f"/{bucket}", query="policy=", body=policy, content_type="application/json")
          if st not in (200, 204):
              raise SystemExit(f"Failed applying public-read policy: HTTP {st}: {out}")
          print(f"Bucket policy applied: HTTP {st}")

      lc = f"""<LifecycleConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Rule>
          <ID>expire-ephemeral-ci-packages</ID>
          <Filter><Prefix>ci/</Prefix></Filter>
          <Status>Enabled</Status>
          <Expiration><Days>{ci_days}</Days></Expiration>
        </Rule>
        <Rule>
          <ID>abort-incomplete-multipart-uploads</ID>
          <Filter></Filter>
          <Status>Enabled</Status>
          <AbortIncompleteMultipartUpload><DaysAfterInitiation>7</DaysAfterInitiation></AbortIncompleteMultipartUpload>
        </Rule>
      </LifecycleConfiguration>""".encode()
      st, out = s3_req("PUT", f"/{bucket}", query="lifecycle=", body=lc, add_md5=True)
      if st not in (200, 204):
          raise SystemExit(f"Failed applying lifecycle configuration: HTTP {st}: {out}")
      print(f"Bucket lifecycle ({ci_days}d ci/ expiration) applied: HTTP {st}")
    PY
  }
}

resource "kubernetes_deployment_v1" "dev_rgw" {
  count = var.dev_standalone_rgw ? 1 : 0

  metadata {
    name      = "ceph-rgw-dev"
    namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
    labels = {
      "app.kubernetes.io/name"       = "ceph-rgw-dev"
      "app.kubernetes.io/component"  = "object-storage"
      "app.kubernetes.io/managed-by" = "terraform"
    }
  }

  spec {
    replicas = 1

    # Recreate is mandatory for ReadWriteOnce PVCs and exclusive LMDB/SQLite locks.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        "app.kubernetes.io/name" = "ceph-rgw-dev"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"      = "ceph-rgw-dev"
          "app.kubernetes.io/component" = "object-storage"
        }
        annotations = {
          "checksum/startup" = sha256(kubernetes_config_map_v1.dev_rgw_bootstrap[0].data["start-rgw-sts.sh"])
        }
      }

      spec {
        container {
          name    = "rgw-standalone"
          image   = var.dev_rgw_image
          command = var.dev_rgw_enable_sts ? ["/bin/bash", "/scripts/start-rgw-sts.sh"] : null

          env {
            name  = "COMPONENT"
            value = "zgw-posix"
          }

          env {
            name  = "RGW_VERIFY_JWKS_TLS"
            value = tostring(var.dev_rgw_verify_jwks_tls)
          }

          dynamic "env" {
            for_each = var.dev_rgw_user_quota_max_size != null ? [var.dev_rgw_user_quota_max_size] : []
            content {
              name  = "RGW_USER_QUOTA_MAX_SIZE"
              value = env.value
            }
          }

          env_from {
            secret_ref {
              name = kubernetes_secret_v1.dev_rgw_credentials[0].metadata[0].name
            }
          }

          port {
            name           = "http"
            container_port = 7480
          }

          readiness_probe {
            http_get {
              path = "/"
              port = "http"
            }
            initial_delay_seconds = 3
            period_seconds        = 5
          }

          liveness_probe {
            http_get {
              path = "/"
              port = "http"
            }
            initial_delay_seconds = 10
            period_seconds        = 15
          }

          resources {
            requests = {
              cpu    = "250m"
              memory = "512Mi"
            }
            limits = {
              cpu    = "1000m"
              memory = "1Gi"
            }
          }

          volume_mount {
            name       = "rgw-data"
            mount_path = "/var/lib/ceph/rgw_posix_driver"
            sub_path   = "posix"
          }

          volume_mount {
            name       = "rgw-data"
            mount_path = "/var/lib/ceph/rgw_posix_db"
            sub_path   = "db"
          }

          volume_mount {
            name       = "rgw-data"
            mount_path = "/var/lib/ceph/radosgw"
            sub_path   = "radosgw"
          }

          dynamic "volume_mount" {
            for_each = var.dev_rgw_enable_sts ? [1] : []
            content {
              name       = "rgw-bootstrap"
              mount_path = "/scripts/start-rgw-sts.sh"
              sub_path   = "start-rgw-sts.sh"
              read_only  = true
            }
          }
        }

        volume {
          name = "rgw-data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.dev_rgw[0].metadata[0].name
          }
        }

        dynamic "volume" {
          for_each = var.dev_rgw_enable_sts ? [1] : []
          content {
            name = "rgw-bootstrap"
            config_map {
              name = kubernetes_config_map_v1.dev_rgw_bootstrap[0].metadata[0].name
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "dev_rgw" {
  count = var.dev_standalone_rgw ? 1 : 0

  metadata {
    name      = "ceph-rgw-dev"
    namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
    labels = {
      "app.kubernetes.io/name" = "ceph-rgw-dev"
    }
  }

  spec {
    type = var.dev_rgw_service_type

    selector = {
      "app.kubernetes.io/name" = "ceph-rgw-dev"
    }

    port {
      name        = "http"
      port        = 7480
      target_port = "http"
      node_port   = var.dev_rgw_service_type == "NodePort" ? var.dev_rgw_node_port : null
    }
  }
}

resource "kubernetes_ingress_v1" "dev_rgw" {
  count = local.dev_rgw_ingress_enabled ? 1 : 0

  metadata {
    name      = "ceph-rgw-dev"
    namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
    annotations = merge(
      {
        # Allow uploading large Ceph RPM/DEB packages without NGINX 413 errors.
        "nginx.ingress.kubernetes.io/proxy-body-size" = "0"
      },
      var.ui_tls_cluster_issuer != null ? {
        "cert-manager.io/cluster-issuer" = var.ui_tls_cluster_issuer
      } : {},
    )
  }

  spec {
    ingress_class_name = local.dev_rgw_ingress_class

    dynamic "tls" {
      for_each = var.ui_tls_cluster_issuer != null ? [1] : []
      content {
        hosts       = [var.dev_rgw_ingress_fqdn]
        secret_name = "ceph-rgw-dev-tls"
      }
    }

    rule {
      host = var.dev_rgw_ingress_fqdn

      http {
        path {
          path      = "/"
          path_type = "Prefix"

          backend {
            service {
              name = kubernetes_service_v1.dev_rgw[0].metadata[0].name
              port {
                number = 7480
              }
            }
          }
        }
      }
    }
  }
}

# Only run the standalone bucket bootstrap Job in static-only dev mode
# (dev_rgw_enable_sts = false); when STS is enabled, terraform/rgw-oidc
# creates and manages the bucket, policy, lifecycle, OIDC provider, and roles.
resource "kubectl_manifest" "dev_rgw_bootstrap_job" {
  count      = local.dev_rgw_static_mode ? 1 : 0
  apply_only = true

  yaml_body = yamlencode({
    apiVersion = "batch/v1"
    kind       = "Job"
    metadata = {
      name      = "ceph-rgw-dev-bootstrap-bucket"
      namespace = kubernetes_namespace_v1.dev_rgw[0].metadata[0].name
    }
    spec = {
      ttlSecondsAfterFinished = 7200
      template = {
        spec = {
          restartPolicy = "OnFailure"
          volumes = [
            {
              name = "rgw-bootstrap"
              configMap = {
                name = kubernetes_config_map_v1.dev_rgw_bootstrap[0].metadata[0].name
              }
            }
          ]
          containers = [
            {
              name    = "bootstrap-bucket"
              image   = var.dev_rgw_image
              command = ["python3", "/scripts/bootstrap-bucket.py"]
              env = [
                {
                  name  = "RGW_ENDPOINT"
                  value = local.dev_rgw_internal_endpoint
                },
                {
                  name  = "RGW_BUCKET"
                  value = var.dev_rgw_bucket_name
                },
                {
                  name  = "RGW_CI_DAYS"
                  value = tostring(var.dev_rgw_ci_expiration_days)
                },
                {
                  name  = "RGW_PUBLIC_READ"
                  value = tostring(var.dev_rgw_public_read)
                }
              ]
              envFrom = [
                {
                  secretRef = {
                    name = kubernetes_secret_v1.dev_rgw_credentials[0].metadata[0].name
                  }
                }
              ]
              volumeMounts = [
                {
                  name      = "rgw-bootstrap"
                  mountPath = "/scripts/bootstrap-bucket.py"
                  subPath   = "bootstrap-bucket.py"
                  readOnly  = true
                }
              ]
            }
          ]
        }
      }
    }
  })

  depends_on = [
    kubernetes_deployment_v1.dev_rgw,
    kubernetes_service_v1.dev_rgw,
  ]
}
