terraform {
  required_version = ">= 1.11" # write-only secret values (secret_string_wo) need 1.11+

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }

  # Partial config - filled by scripts/tf-init.sh:
  #   bucket = arc8-<env>-tfstate-<account>, key = arc8/<env>/infra.tfstate, use_lockfile = true
  backend "s3" {}
}

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]

  # AltDigital refuses key creates without these four tags (developer guide 4.2);
  # default_tags puts them on the create call itself.
  default_tags {
    tags = local.tags
  }
}

locals {
  data_classification = {
    dev  = "internal"     # synthetic data
    test = "internal"     # synthetic data
    uat  = "confidential" # de-identified copy
    prod = "regulated"    # PHI
  }

  tags = {
    Owner              = "arc8-${var.env}-team"
    Application        = "arc8"
    DataClassification = local.data_classification[var.env]
    "platform-layer"   = "application"
    Environment        = var.env
    ManagedBy          = "terraform"
  }

  name = "arc8-${var.env}"
}

data "aws_caller_identity" "current" {}

data "aws_kms_alias" "storage" {
  name = "alias/platform-storage"
}

data "aws_kms_alias" "secrets" {
  name = "alias/platform-secrets"
}

data "aws_kms_alias" "database" {
  name = "alias/platform-database"
}
