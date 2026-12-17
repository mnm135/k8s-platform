locals {
  aws_made_policies = {
    managed_account_security = {
      id          = "p-8e9qbscv"
      name        = "ManagedAccountSecurityControlPolicy"
      description = "ManagedAccountSecurityControlPolicy"
      type        = "SERVICE_CONTROL_POLICY"
      file        = "aws-managed-account-security.json"
    }
    region_restriction = {
      id          = "p-f6tcuu4q"
      name        = "AdvancedModeRegionRestrictionSecurityControlPolicy"
      description = "AdvancedModeRegionRestrictionSecurityControlPolicy"
      type        = "SERVICE_CONTROL_POLICY"
      file        = "aws-region-restriction.json"
    }
    data_perimeter = {
      id          = "p-02pojfy3fo"
      name        = "ManagedAccountResourceControlPolicy"
      description = "ManagedAccountResourceControlPolicy"
      type        = "RESOURCE_CONTROL_POLICY"
      file        = "aws-managed-account-data-perimeter.json"
    }
  }
}

resource "aws_organizations_policy" "aws_made" {
  for_each = local.aws_made_policies

  name        = each.value.name
  description = each.value.description
  type        = each.value.type
  content     = jsonencode(jsondecode(file("${path.module}/policies/imported/${each.value.file}")))

  skip_destroy = true
}

resource "aws_organizations_policy_attachment" "aws_made_root" {
  for_each = local.aws_made_policies

  policy_id    = aws_organizations_policy.aws_made[each.key].id
  target_id    = local.root_id
  skip_destroy = true
}
data "aws_iam_policy_document" "protect_security_services" {
  statement {
    sid    = "DenyCloudTrailTampering"
    effect = "Deny"
    actions = [
      "cloudtrail:DeleteTrail",
      "cloudtrail:PutEventSelectors",
      "cloudtrail:StopLogging",
      "cloudtrail:UpdateTrail",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "DenyGuardDutyTampering"
    effect = "Deny"
    actions = [
      "guardduty:DeleteDetector",
      "guardduty:DisassociateFromAdministratorAccount",
      "guardduty:DisassociateFromMasterAccount",
      "guardduty:UpdateDetector",
    ]
    resources = ["*"]
  }
}

resource "aws_organizations_policy" "protect_security_services" {
  name        = "ProtectSecurityServices"
  description = "Workloads accounts cannot stop CloudTrail or disable GuardDuty (k8s-platform foundation)."
  type        = "SERVICE_CONTROL_POLICY"
  content     = data.aws_iam_policy_document.protect_security_services.minified_json
}

resource "aws_organizations_policy_attachment" "protect_security_services_workloads" {
  policy_id = aws_organizations_policy.protect_security_services.id
  target_id = aws_organizations_organizational_unit.workloads.id
}
