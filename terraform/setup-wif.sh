#!/usr/bin/env bash

# Update the attribute condition to use the correct org ID
gcloud iam workload-identity-pools providers update-oidc "terraform-cloud" \
  --project=project-2ebacf4c-df2d-4e62-b11 \
  --location="global" \
  --workload-identity-pool="terraform-pool" \
  --attribute-mapping="google.subject=assertion.sub,attribute.terraform_workspace_id=assertion.terraform_workspace_id,attribute.terraform_organization_id=assertion.terraform_organization_id" \
  --attribute-condition="assertion.terraform_organization_id=='org-Cz8mo2pReqaUYwLT'" \
  --issuer-uri="https://app.terraform.io"
