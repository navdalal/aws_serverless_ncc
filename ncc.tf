############################################
# Network Connectivity Configuration (NCC)
############################################

resource "databricks_mws_network_connectivity_config" "ncc" {
  provider = databricks.account
  name     = coalesce(var.ncc_name, "ncc-${var.prefix}")
  region   = var.region
}

############################################
# Bind NCC to workspace
############################################

resource "databricks_mws_ncc_binding" "ncc_binding" {
  provider = databricks.account

  network_connectivity_config_id = databricks_mws_network_connectivity_config.ncc.network_connectivity_config_id
  workspace_id                   = local.workspace_id

  lifecycle {
    precondition {
      condition     = local.workspace_id != null
      error_message = "workspace_id could not be resolved. Set create_new_workspace=true, or provide existing_workspace_id, or provide existing_workspace_name that matches an existing workspace in the Databricks account."
    }
  }
}

############################################
# Optional: AWS NCC private endpoint rule (non-S3, e.g. RDS, custom VPCE service)
############################################

resource "databricks_mws_ncc_private_endpoint_rule" "aws_private_endpoint" {
  count    = var.create_private_endpoint_rule ? 1 : 0
  provider = databricks.account

  network_connectivity_config_id = databricks_mws_network_connectivity_config.ncc.network_connectivity_config_id
  endpoint_service               = var.endpoint_service
  domain_names                   = var.domain_names

  lifecycle {
    precondition {
      condition     = var.endpoint_service != null && length(var.domain_names) > 0
      error_message = "When create_private_endpoint_rule=true, you must set endpoint_service and at least one value in domain_names."
    }
  }
}
