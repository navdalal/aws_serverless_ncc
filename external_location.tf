############################################
# Caller identity + naming locals for UC IAM/external location
############################################

data "aws_caller_identity" "current" {}

locals {
  uc_iam_role_name = coalesce(var.uc_iam_role_name, "${var.prefix}-uc-external-access")

  external_location_url = (
    var.external_location_path == ""
    ? "s3://${var.external_location_bucket_name}/"
    : "s3://${var.external_location_bucket_name}/${trim(var.external_location_path, "/")}/"
  )

  resolved_storage_credential_name = coalesce(var.storage_credential_name, local.uc_iam_role_name)
  resolved_external_location_name  = coalesce(var.external_location_name, "${var.prefix}-external-location")
}

############################################
# Storage credential (created first so external_id is allocated for the trust policy)
############################################

resource "databricks_storage_credential" "external" {
  provider = databricks.workspace

  name = local.resolved_storage_credential_name
  # Owner stays as the deployment SP so it can create the external location below.
  # The user gets MANAGE via databricks_grants.storage_credential.

  aws_iam_role {
    role_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.uc_iam_role_name}"
  }

  comment = "Managed by Terraform"

  depends_on = [databricks_metastore_assignment.this]
}

############################################
# Standard Databricks-generated trust + permissions JSON
############################################

data "databricks_aws_unity_catalog_assume_role_policy" "external" {
  provider = databricks.workspace

  aws_account_id = data.aws_caller_identity.current.account_id
  role_name      = local.uc_iam_role_name
  external_id    = databricks_storage_credential.external.aws_iam_role[0].external_id
}

data "databricks_aws_unity_catalog_policy" "external" {
  provider = databricks.workspace

  aws_account_id = data.aws_caller_identity.current.account_id
  bucket_name    = var.external_location_bucket_name
  role_name      = local.uc_iam_role_name
}

############################################
# IAM role + policy + attachment for the storage credential
############################################

resource "aws_iam_role" "external_data_access" {
  name               = local.uc_iam_role_name
  assume_role_policy = data.databricks_aws_unity_catalog_assume_role_policy.external.json
}

resource "aws_iam_policy" "external_data_access" {
  name   = "${local.uc_iam_role_name}-policy"
  policy = data.databricks_aws_unity_catalog_policy.external.json
}

resource "aws_iam_policy_attachment" "external_data_access" {
  name       = "${local.uc_iam_role_name}-attach"
  roles      = [aws_iam_role.external_data_access.name]
  policy_arn = aws_iam_policy.external_data_access.arn
}

resource "time_sleep" "wait_for_uc_iam" {
  depends_on      = [aws_iam_policy_attachment.external_data_access]
  create_duration = "60s"
}

############################################
# External location + grants
############################################

resource "databricks_external_location" "this" {
  provider = databricks.workspace

  name            = local.resolved_external_location_name
  url             = local.external_location_url
  credential_name = databricks_storage_credential.external.id
  comment         = "Managed by Terraform"
  # Owner stays as the deployment SP. The user gets MANAGE via databricks_grants.external_location.

  depends_on = [
    time_sleep.wait_for_uc_iam,
    aws_s3_bucket_policy.allow_databricks_s3_vpce,
    databricks_mws_ncc_private_endpoint_rule.s3,
  ]
}

resource "databricks_grants" "storage_credential" {
  provider = databricks.workspace

  storage_credential = databricks_storage_credential.external.id

  grant {
    principal  = var.workspace_admin_email
    privileges = ["MANAGE", "CREATE_EXTERNAL_LOCATION", "CREATE_EXTERNAL_TABLE", "READ_FILES", "WRITE_FILES"]
  }

  # Apply credential grants AFTER the external location is created. databricks_grants
  # is authoritative and applying it in parallel with external location creation can
  # transiently revoke the SP-as-owner's implicit CREATE_EXTERNAL_LOCATION privilege.
  depends_on = [databricks_external_location.this]
}

resource "databricks_grants" "external_location" {
  provider = databricks.workspace

  external_location = databricks_external_location.this.id

  grant {
    principal  = var.workspace_admin_email
    privileges = ["MANAGE", "CREATE_EXTERNAL_TABLE", "READ_FILES", "WRITE_FILES"]
  }

  dynamic "grant" {
    for_each = var.external_location_grant_principal != null ? [var.external_location_grant_principal] : []
    content {
      principal  = grant.value
      privileges = ["CREATE_EXTERNAL_TABLE", "READ_FILES"]
    }
  }
}
