terraform {
  # 1.4.0 required for terraform_data resource
  required_version = ">= 1.4.0"

  required_providers {
    databricks = {
      source  = "databricks/databricks"
      version = ">= 1.76.0"
    }
  }
}

provider "databricks" {
  alias      = "account"
  host       = "https://accounts.cloud.databricks.com"
  account_id = var.databricks_account_id
  # client_id / client_secret are read from DATABRICKS_CLIENT_ID / DATABRICKS_CLIENT_SECRET env vars
}

provider "databricks" {
  alias = "workspace"
  host = var.create_new_workspace ? databricks_mws_workspaces.serverless_workspace[0].workspace_url : (
    var.existing_workspace_host != null ? var.existing_workspace_host : "https://accounts.cloud.databricks.com"
  )
  account_id = var.databricks_account_id
  # client_id / client_secret are read from DATABRICKS_CLIENT_ID / DATABRICKS_CLIENT_SECRET env vars.
  # account_id is required so the SDK uses account-level OAuth M2M (token from accounts URL) for
  # this workspace-level provider — required when the SP is an account-level service principal.
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      ManagedBy = "Terraform"
      Project   = var.prefix
    }
  }
}