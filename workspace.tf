############################################
# Optional lookup for an existing workspace by name
############################################

data "databricks_mws_workspaces" "existing_by_name" {
  count    = (!var.create_new_workspace && var.existing_workspace_id == null && var.existing_workspace_name != null) ? 1 : 0
  provider = databricks.account
}

############################################
# Optional: create a new AWS serverless workspace
############################################

resource "databricks_mws_workspaces" "serverless_workspace" {
  count = var.create_new_workspace ? 1 : 0

  provider       = databricks.account
  account_id     = var.databricks_account_id
  workspace_name = var.workspace_name
  aws_region     = var.region
  compute_mode   = "SERVERLESS"
}

############################################
# Resolve workspace ID
############################################

locals {
  resolved_existing_workspace_id = var.existing_workspace_id != null ? var.existing_workspace_id : (
    length(data.databricks_mws_workspaces.existing_by_name) > 0
    ? lookup(data.databricks_mws_workspaces.existing_by_name[0].ids, var.existing_workspace_name, null)
    : null
  )

  workspace_id = var.create_new_workspace ? databricks_mws_workspaces.serverless_workspace[0].workspace_id : local.resolved_existing_workspace_id
}

############################################
# Workspace admin assignment
############################################

data "databricks_user" "workspace_admin" {
  provider  = databricks.account
  user_name = var.workspace_admin_email
}

resource "databricks_mws_permission_assignment" "workspace_admin" {
  provider     = databricks.account
  workspace_id = local.workspace_id
  principal_id = data.databricks_user.workspace_admin.id
  permissions  = ["ADMIN"]

  depends_on = [
    databricks_mws_ncc_binding.ncc_binding,
    databricks_metastore_assignment.this
  ]
}
