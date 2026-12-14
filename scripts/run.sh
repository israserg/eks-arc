#!/usr/bin/env bash
# Prepares the current shell for Terraform and kubectl on this project.
#
# Use "source", not "bash", so the settings stay in your shell:
#   source scripts/run.sh
#
# It does NOT set the GitHub token. Set that yourself in the same shell:
#   export TF_VAR_github_token='<your token>'

# Remove old exported credentials. They override the profile and expire after 15 minutes.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

# Remove variables left over from the GCP project. TF_VAR_region would silently override this
# project's "region" variable (eu-north-1) with a GCP region.
unset GCP_ZONE GCP_REGION TF_VAR_region TF_VAR_zone

# "tf" profile (see ~/.aws/config) fetches fresh credentials from your "aws login" session
# whenever Terraform needs them, so long applies do not expire halfway through.
export AWS_PROFILE=tf
export AWS_REGION=eu-north-1

# This file must be sourced, otherwise the exports above vanish when it exits.
if ! (return 0 2>/dev/null); then
  echo "Run this as:  source scripts/run.sh   (not: bash scripts/run.sh)" >&2
  exit 1
fi

echo "AWS_PROFILE=$AWS_PROFILE  AWS_REGION=$AWS_REGION"

# Check the sign-in. If the session is gone, start "aws login" (it opens a browser or prints a URL
# to approve, so it cannot run unattended), then check again.
if ! arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null); then
  echo "AWS sign-in not valid. Starting: aws login --profile default"
  AWS_PROFILE=default aws login --profile default
  arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null) || arn=""
fi
if [ -n "$arn" ]; then
  echo "AWS identity: $arn"
else
  echo "AWS sign-in still not valid. Run: aws login --profile default" >&2
fi

# Report whether the secrets are set, without printing them.
for v in TF_VAR_github_token TF_VAR_jenkins_admin_password; do
  if [ -n "${!v:-}" ]; then
    echo "$v: set"
  else
    echo "$v: NOT set (needed for plan/apply: export $v='...')"
  fi
done

# Optional, for long applies: run "aws_keepalive &" in the same shell. It asks for the identity
# every 5 minutes, so the login session keeps being refreshed. Stop it with: kill %1
aws_keepalive() {
  while sleep 300; do aws sts get-caller-identity >/dev/null 2>&1 || echo "[keepalive] session expired: run aws login in another terminal" >&2; done
}

unset arn v
