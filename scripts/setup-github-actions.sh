#!/usr/bin/env bash
# Run this once to configure Workload Identity Federation for GitHub Actions.
# No service account key is created — authentication is keyless via OIDC.
#
# Prerequisite: gcloud CLI authenticated
#   gcloud auth login
#   gcloud config set project project-2ebacf4c-df2d-4e62-b11

set -euo pipefail

PROJECT_ID="project-2ebacf4c-df2d-4e62-b11"
SA_EMAIL="github-actions-cicd@${PROJECT_ID}.iam.gserviceaccount.com"
POOL="terraform-pool"
REPO="vignesh-cybertek/devops"

echo "Step 1 — Creating GitHub OIDC provider in existing WIF pool..."
gcloud iam workload-identity-pools providers create-oidc github-actions \
  --project="$PROJECT_ID" \
  --location=global \
  --workload-identity-pool="$POOL" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
  --attribute-condition="assertion.repository=='${REPO}'"

echo ""
echo "Step 2 — Allowing GitHub Actions to impersonate the service account..."
POOL_RESOURCE=$(gcloud iam workload-identity-pools describe "$POOL" \
  --project="$PROJECT_ID" \
  --location=global \
  --format="value(name)")

gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/${POOL_RESOURCE}/attribute.repository/${REPO}"

echo ""
echo "Step 3 — Fetching the provider resource name for the workflow..."
PROVIDER=$(gcloud iam workload-identity-pools providers describe github-actions \
  --project="$PROJECT_ID" \
  --location=global \
  --workload-identity-pool="$POOL" \
  --format="value(name)")

echo ""
echo "============================================================"
echo "Setup complete. No GitHub secrets needed — authentication is keyless."
echo ""
echo "WIF_PROVIDER value (already set in deploy.yaml):"
echo "  $PROVIDER"
echo ""
echo "WIF_SA value (already set in deploy.yaml):"
echo "  $SA_EMAIL"
echo "============================================================"
