terraform {
  required_version = ">= 1.6.0"

  required_providers {
    radosgw = {
      source  = "fitbeard/radosgw"
      version = "~> 2.2"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "radosgw" {
  endpoint                 = var.rgw_endpoint
  access_key               = var.rgw_admin_access_key
  secret_key               = var.rgw_admin_secret_key
  root_ca_certificate_file = var.rgw_ca_certificate_file
  tls_insecure_skip_verify = var.rgw_tls_insecure_skip_verify
}
