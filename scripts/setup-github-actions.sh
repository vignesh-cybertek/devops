#!/usr/bin/env bash
# Run this once to create a GCP service account for GitHub Actions CI/CD
# and add its key as a GitHub secret.
#
# Prerequisites:
#   gcloud CLI authenticated
#   gh CLI authenticated (gh auth login)

set -euo pipefail

PROJECT_ID="project-2ebacf4c-df2d-4e62-b11"
SA_NAME="github-actions-cicd"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
REPO="vignesh-cybertek/devops"
KEY_FILE="/tmp/github-actions-sa-key.json"

echo "Creating service account..."
gcloud iam service-accounts create "$SA_NAME" \
  --display-name="GitHub Actions CI/CD" \
  --project="$PROJECT_ID"

echo "Granting Artifact Registry write permission..."
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/artifactregistry.writer"

echo "Granting Storage Object Viewer (for Cloud Build cache)..."
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/storage.objectViewer"

echo "Creating service account key..."
gcloud iam service-accounts keys create "$KEY_FILE" \
  --iam-account="$SA_EMAIL"

echo "Adding key as GitHub secret GCP_SA_KEY..."
gh secret set GCP_SA_KEY \
  --repo="$REPO" \
  --body="$(cat $KEY_FILE)"

echo "Cleaning up local key file..."
rm "$KEY_FILE"

echo ""
echo "Done. GitHub Actions can now push images to Artifact Registry."
echo "Service account: $SA_EMAIL"
