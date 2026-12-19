terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

locals {
  emulator_url      = "https://127.0.0.1:9297"
  emulator_services = ["ec2", "eks", "ecr", "elasticache", "iam", "secretsmanager", "sts"]
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project = "barakat-2026-capstone"
    }
  }

  custom_ca_bundle            = var.use_emulator ? pathexpand("~/.aws/emulator/9297/ca.pem") : null
  shared_credentials_files    = var.use_emulator ? [pathexpand("~/.aws/emulator/9297/emulator_credentials")] : null
  skip_credentials_validation = var.use_emulator ? true : null
  skip_metadata_api_check     = var.use_emulator ? "true" : null
  skip_region_validation      = var.use_emulator ? true : null

  dynamic "endpoints" {
    for_each = var.use_emulator ? [1] : []
    content {
      ec2            = local.emulator_url
      eks            = local.emulator_url
      ecr            = local.emulator_url
      elasticache    = local.emulator_url
      iam            = local.emulator_url
      secretsmanager = local.emulator_url
      sts            = local.emulator_url
    }
  }
}