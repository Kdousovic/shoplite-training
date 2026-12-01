#!/bin/bash
# Deploys the whole ShopLite stack from an empty account. Safe to re-run.
# Run from Git Bash, at the repo root:  ALERT_EMAIL=you@example.com bash scripts/redeploy-all.sh
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-default}"
export AWS_REGION="us-east-1"
export AWS_PAGER=""
export MSYS_NO_PATHCONV=1
ENVIRONMENT="dev"
OWNER="Khalil"
REPO="Kdousovic/shoplite-training"
IMAGE_TAG="v2"

: "${ALERT_EMAIL:?Set ALERT_EMAIL=you@example.com before running}"

# On Windows SAM is sam.cmd, which Bash only finds through cmd.exe
if ! command -v sam > /dev/null 2>&1; then
  sam() { cmd.exe /c sam "$@"; }
fi

step() { echo; echo "=== $* ==="; }

# deploy <stack> <template> [Key=Value ...]  (Environment and Owner are added)
deploy() {
  local stack="$1" template="$2"
  shift 2
  aws cloudformation deploy \
    --stack-name "$stack" \
    --template-file "$template" \
    --capabilities CAPABILITY_IAM \
    --no-fail-on-empty-changeset \
    --parameter-overrides "Environment=$ENVIRONMENT" "Owner=$OWNER" "$@"
}

output() {
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text | tr -d '\r'
}

step "Checks"
aws sts get-caller-identity > /dev/null 2>&1 || aws login
echo "Account: $(aws sts get-caller-identity --query Account --output text)"
docker info > /dev/null 2>&1 || { echo "Start Docker Desktop first."; exit 1; }

CONNECTION_ARN="${CONNECTION_ARN:-$(aws codeconnections list-connections \
  --query "Connections[?ConnectionStatus=='AVAILABLE' && ProviderType=='GitHub'].ConnectionArn | [0]" \
  --output text | tr -d '\r')}"
[ "$CONNECTION_ARN" != "None" ] || { echo "No AVAILABLE GitHub connection found."; exit 1; }
echo "Connection: $CONNECTION_ARN"

step "Secrets and parameters (created only if missing)"
for name in "shoplite/$ENVIRONMENT/web/flask-secret-key" "shoplite/$ENVIRONMENT/catalog/api-token"; do
  # A secret scheduled for deletion still "exists" but cannot be read: restore it
  aws secretsmanager restore-secret --secret-id "$name" > /dev/null 2>&1 || true
  if ! aws secretsmanager describe-secret --secret-id "$name" > /dev/null 2>&1; then
    aws secretsmanager create-secret --name "$name" --secret-string "$(openssl rand -hex 32)" > /dev/null
    echo "Created $name"
  fi
done
PAGE_SIZE_PARAM="/shoplite/$ENVIRONMENT/catalog/page-size"
aws ssm get-parameter --name "$PAGE_SIZE_PARAM" > /dev/null 2>&1 \
  || aws ssm put-parameter --name "$PAGE_SIZE_PARAM" --type String --value 10 > /dev/null
TOKEN_ARN=$(aws secretsmanager describe-secret \
  --secret-id "shoplite/$ENVIRONMENT/catalog/api-token" --query ARN --output text | tr -d '\r')

step "1/7 Network, shared, web servers"
bash scripts/deploy.sh

step "2/7 Reviews service"
(
  cd reviews
  sam build --use-container
  # SAM CLI may not read "aws login" sessions: hand it temporary credentials
  creds=$(aws configure export-credentials --format env | tr -d '')
  eval "$creds"
  unset AWS_PROFILE
  sam deploy --no-confirm-changeset --no-fail-on-empty-changeset
)

step "3/7 ECR and catalog image"
deploy shoplite-ecr infra/ecr.yaml
REPO_URI=$(output shoplite-ecr CatalogRepositoryUri)
# Tags are immutable: push only if the tag does not exist yet
if ! aws ecr describe-images --repository-name "shoplite-$ENVIRONMENT-catalog" \
    --image-ids imageTag="$IMAGE_TAG" > /dev/null 2>&1; then
  aws ecr get-login-password | docker login --username AWS --password-stdin "${REPO_URI%%/*}"
  docker build --platform linux/amd64 --provenance=false \
    --build-arg APP_VERSION="$IMAGE_TAG" -t "$REPO_URI:$IMAGE_TAG" catalog/
  docker push "$REPO_URI:$IMAGE_TAG"
fi

step "4/7 Catalog on Fargate"
deploy shoplite-ecs-catalog infra/ecs-catalog.yaml "ApiTokenSecretArn=$TOKEN_ARN"

step "5/7 Catalog URL parameter"
CATALOG_URL=$(output shoplite-ecs-catalog CatalogUrl)
aws ssm put-parameter --name "/shoplite/$ENVIRONMENT/catalog/api-url" \
  --type String --value "$CATALOG_URL" --overwrite > /dev/null

step "6/7 Observability"
# Before the pipelines, so that a failing first run is reported
deploy shoplite-observability infra/observability.yaml "AlertEmail=$ALERT_EMAIL"

step "7/7 Pipelines"
deploy shoplite-pipeline-reviews reviews/codepipeline.yaml \
  "ConnectionArn=$CONNECTION_ARN" "FullRepositoryId=$REPO"
deploy shoplite-pipeline-catalog infra/pipeline-catalog.yaml \
  "ConnectionArn=$CONNECTION_ARN" "FullRepositoryId=$REPO"
deploy shoplite-pipeline-web infra/pipeline-web.yaml \
  "ConnectionArn=$CONNECTION_ARN" "FullRepositoryId=$REPO" "ApprovalEmail=$ALERT_EMAIL"

step "Done"
echo "Web:     http://$(output shoplite-app-ec2 LoadBalancerDNS)"
echo "Catalog: $CATALOG_URL/products"
echo "Reviews: $(output shoplite-reviews ApiUrl)/reviews?productId=1"
