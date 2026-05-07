############################################
# S3 private endpoint rule in NCC for the external-location bucket.
#
# Note: enabled is intentionally set to false here because the Databricks API
# ignores enabled=true at create time for S3 rules. Actual enabling is done by
# null_resource.enable_s3_rule below, after the bucket policy is in place.
# lifecycle.ignore_changes=[enabled] prevents Terraform from fighting with
# the null_resource on subsequent applies.
############################################

resource "databricks_mws_ncc_private_endpoint_rule" "s3" {
  provider = databricks.account

  network_connectivity_config_id = databricks_mws_network_connectivity_config.ncc.network_connectivity_config_id
  endpoint_service               = "com.amazonaws.${var.region}.s3"
  resource_names                 = [var.external_location_bucket_name]
  enabled                        = false

  lifecycle {
    ignore_changes = [enabled]
  }
}

############################################
# Wait for AWS to provision the VPC endpoint, then re-read the NCC to fetch the populated vpc_endpoint_id.
# The Databricks API returns the rule before the underlying VPC endpoint is provisioned, so the resource's
# vpc_endpoint_id attribute is null at create-time. The NCC data source re-reads after the wait.
############################################

resource "time_sleep" "wait_for_vpc_endpoint" {
  depends_on      = [databricks_mws_ncc_private_endpoint_rule.s3]
  create_duration = "90s"

  triggers = {
    rule_id = databricks_mws_ncc_private_endpoint_rule.s3.rule_id
  }
}

data "databricks_mws_network_connectivity_config" "ncc_refreshed" {
  provider = databricks.account
  name     = databricks_mws_network_connectivity_config.ncc.name

  depends_on = [time_sleep.wait_for_vpc_endpoint]
}

locals {
  ncc_aws_private_endpoint_rules = flatten([
    for ec in data.databricks_mws_network_connectivity_config.ncc_refreshed.egress_config : [
      for tr in ec.target_rules : tr.aws_private_endpoint_rules
    ]
  ])

  matching_vpc_endpoint_ids = [
    for r in local.ncc_aws_private_endpoint_rules :
    r.vpc_endpoint_id if r.rule_id == databricks_mws_ncc_private_endpoint_rule.s3.rule_id
  ]

  # Resolve the vpce_id, propagating unknown through plan time.
  #
  # The trick: rule.vpc_endpoint_id is "(known after apply)" at plan during create — UNKNOWN.
  # coalesce() short-circuits left to right and stops at the first non-null value, but it
  # cannot determine null-ness of an unknown value, so it returns UNKNOWN at plan time.
  # That unknown propagates through aws_iam_policy_document.json and the bucket policy
  # resource, which means the bucket policy is committed with the real vpce_id at apply.
  #
  # At apply time, rule.vpc_endpoint_id is null (Databricks API doesn't populate it on
  # create response). coalesce falls through to the data source lookup, which by then
  # has read fresh egress_config containing the rule with its real vpce_id.
  s3_vpc_endpoint_id = coalesce(
    databricks_mws_ncc_private_endpoint_rule.s3.vpc_endpoint_id,
    one(local.matching_vpc_endpoint_ids)
  )
}

############################################
# Bucket policy allowing the Databricks-created VPC endpoint.
#
# Why this is structured the way it is:
# - data.databricks_mws_network_connectivity_config.ncc_refreshed is deferred to apply
#   via depends_on, so local.s3_vpc_endpoint_id only has a real value at apply time.
# - At plan time the chain resolves to null (Terraform treats deferred nested blocks
#   as empty lists, not unknown), so coalesce() supplies a placeholder that satisfies
#   aws_iam_policy_document's null check during plan.
# - aws_iam_policy_document also has depends_on on the NCC data source, which makes
#   its .json output "(known after apply)" so the bucket policy resource doesn't
#   commit a placeholder value to its plan. At apply time, the data source re-evaluates
#   with the real vpc_endpoint_id.
############################################

data "aws_s3_bucket_policy" "existing" {
  count  = var.merge_existing_bucket_policy ? 1 : 0
  bucket = var.external_location_bucket_name
}

data "aws_iam_policy_document" "allow_databricks_s3_vpce" {
  source_policy_documents = var.merge_existing_bucket_policy ? [data.aws_s3_bucket_policy.existing[0].policy] : []

  statement {
    sid    = "AllowDatabricksServerlessViaVpce"
    effect = "Allow"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = ["s3:*"]

    resources = [
      "arn:aws:s3:::${var.external_location_bucket_name}",
      "arn:aws:s3:::${var.external_location_bucket_name}/*"
    ]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceVpce"
      values   = [local.s3_vpc_endpoint_id]
    }
  }

  depends_on = [data.databricks_mws_network_connectivity_config.ncc_refreshed]
}

resource "aws_s3_bucket_policy" "allow_databricks_s3_vpce" {
  bucket = var.external_location_bucket_name
  policy = data.aws_iam_policy_document.allow_databricks_s3_vpce.json
}

############################################
# Enable the rule via Databricks REST API.
# Required because the API ignores enabled=true at create-time for S3 rules.
# Runs after the bucket policy is in place so traffic flows immediately on enable.
# Requires: curl, jq.
############################################

resource "null_resource" "enable_s3_rule" {
  triggers = {
    rule_id = databricks_mws_ncc_private_endpoint_rule.s3.rule_id
  }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    # CLIENT_ID/CLIENT_SECRET are read from DATABRICKS_CLIENT_ID/DATABRICKS_CLIENT_SECRET
    # env vars (inherited from the parent process). ACCOUNT_ID/NCC_ID/RULE_ID need to be
    # passed via the environment block because they come from Terraform state/config.
    environment = {
      ACCOUNT_ID = var.databricks_account_id
      NCC_ID     = databricks_mws_network_connectivity_config.ncc.network_connectivity_config_id
      RULE_ID    = databricks_mws_ncc_private_endpoint_rule.s3.rule_id
    }
    command = <<-EOT
      set -uo pipefail

      if [ -z "$${DATABRICKS_CLIENT_ID:-}" ] || [ -z "$${DATABRICKS_CLIENT_SECRET:-}" ]; then
        echo "[enable_s3_rule] DATABRICKS_CLIENT_ID and DATABRICKS_CLIENT_SECRET must be exported in your shell" >&2
        exit 1
      fi

      TOKEN=$(curl -s -X POST -u "$DATABRICKS_CLIENT_ID:$DATABRICKS_CLIENT_SECRET" \
        "https://accounts.cloud.databricks.com/oidc/accounts/$ACCOUNT_ID/v1/token" \
        -d 'grant_type=client_credentials&scope=all-apis' | jq -r '.access_token // empty')

      if [ -z "$TOKEN" ]; then
        echo "[enable_s3_rule] Failed to get OAuth token" >&2
        exit 1
      fi

      RULE_URL="https://accounts.cloud.databricks.com/api/2.0/accounts/$ACCOUNT_ID/network-connectivity-configs/$NCC_ID/private-endpoint-rules/$RULE_ID"

      # Wait for connection_state=ESTABLISHED. The Databricks API rejects PATCH enabled=true
      # until the underlying VPC endpoint connection is approved by AWS, which usually
      # takes 1-5 minutes after the bucket policy is in place. Poll up to 10 minutes.
      STATE="UNKNOWN"
      for i in $(seq 1 60); do
        STATE=$(curl -s -H "Authorization: Bearer $TOKEN" "$RULE_URL" | jq -r '.connection_state // "UNKNOWN"')
        echo "[enable_s3_rule] connection_state=$STATE (attempt $i/60)" >&2
        if [ "$STATE" = "ESTABLISHED" ]; then
          break
        fi
        if [ "$STATE" = "REJECTED" ] || [ "$STATE" = "DISCONNECTED" ] || [ "$STATE" = "EXPIRED" ]; then
          echo "[enable_s3_rule] connection_state=$STATE is terminal, cannot enable rule" >&2
          exit 1
        fi
        sleep 10
      done

      if [ "$STATE" != "ESTABLISHED" ]; then
        echo "[enable_s3_rule] connection_state did not reach ESTABLISHED after ~10 minutes (last: $STATE)" >&2
        exit 1
      fi

      # PATCH enabled=true. Retry on transient network errors (curl exit 56 etc).
      TMP=$(mktemp)
      for attempt in 1 2 3 4 5; do
        echo "[enable_s3_rule] PATCH attempt $attempt" >&2
        HTTP=$(curl -s -o "$TMP" -w '%%{http_code}' -X PATCH \
          -H "Authorization: Bearer $TOKEN" \
          -H "Content-Type: application/json" \
          "$RULE_URL?update_mask=enabled" \
          -d '{"enabled": true}')
        CURL_RC=$?
        BODY=$(cat "$TMP" 2>/dev/null || echo "")
        echo "[enable_s3_rule] curl_rc=$CURL_RC http=$HTTP body=$BODY" >&2
        if [ "$CURL_RC" = "0" ] && [ "$HTTP" = "200" ]; then
          ENABLED=$(echo "$BODY" | jq -r '.enabled // false')
          if [ "$ENABLED" = "true" ]; then
            echo "[enable_s3_rule] rule enabled successfully" >&2
            rm -f "$TMP"
            exit 0
          fi
        fi
        sleep 5
      done

      rm -f "$TMP"
      echo "[enable_s3_rule] failed to enable rule after 5 attempts" >&2
      exit 1
    EOT
  }

  depends_on = [
    aws_s3_bucket_policy.allow_databricks_s3_vpce,
    time_sleep.wait_for_vpc_endpoint,
  ]
}
