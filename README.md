# ShopLite

A small demo online shop used to practise DevOps on AWS: infrastructure as code, CI/CD, three deployment strategies, security scanning and observability. The application is deliberately simple. The focus is on how it is built, shipped and monitored.

## Architecture

| Service | Code | Runs on | Deployment strategy |
|---|---|---|---|
| **Web**: Flask storefront with a product list, cart and reviews | `web/` | EC2 Auto Scaling group (2 to 3 instances) behind an ALB, Apache and gunicorn | CodeDeploy in-place, one instance at a time |
| **Catalog**: Flask product API (`GET /products`) | `catalog/` | ECS Fargate behind its own ALB | CodeDeploy blue/green with a test listener on port 8080 |
| **Reviews**: serverless API (`GET` and `POST /reviews`) | `reviews/` | API Gateway, Lambda and DynamoDB (AWS SAM) | Lambda canary, 10% for 5 minutes, with a pre-traffic smoke test |

```mermaid
flowchart LR
    user([User]) --> alb[Web ALB]
    alb --> web[Web app on EC2]
    web --> calb[Catalog ALB] --> catalog[Catalog on Fargate]
    web --> api[API Gateway] --> fn[Lambda] --> db[(DynamoDB)]
```

The web app finds the two APIs through SSM Parameter Store. If the catalog API is unavailable, it falls back to a built-in product list. If the reviews API is unavailable, it hides the reviews section.

The network is a VPC with two public and two private subnets across two Availability Zones. EC2 instances and Fargate tasks run in the private subnets and reach the internet through a single NAT gateway.

## CI/CD

Each service has its own CodePipeline, triggered by pushes to `main` that touch its folder.

- **Web:** source, build (flake8, unit tests, coverage report), security scan, manual approval, deploy, integration tests.
- **Catalog:** source, Docker build and push to ECR, blue/green deploy.
- **Reviews:** source, `sam build` and `sam package`, CloudFormation deploy.

The web pipeline's security scan runs `cfn-lint` and `checkov` on `infra/`, `bandit` on the web and catalog code, and `pip-audit` on the web dependencies. Skipped checks and the reasons for them are listed in `.checkov.yaml`.

## Observability and safety nets

- JSON application logs in CloudWatch Logs.
- Alarms on web 5xx, catalog 5xx and reviews Lambda errors, used to roll back deployments.
- E-mail alert through EventBridge and SNS when a pipeline fails.
- A CloudWatch dashboard for alarms, load balancer traffic and Lambda activity.

## Repository layout

```
infra/       CloudFormation templates (network, shared, EC2, ECR, ECS, pipelines, observability)
web/         Storefront, tests, CodeBuild and CodeDeploy files
catalog/     Catalog API, Dockerfile, ECS task definition and deployment files
reviews/     SAM application and its pipeline
scripts/     Deploy and teardown scripts
```

## Run locally

Requires Python 3.12. The commands use a Bash shell.

```bash
# Catalog API on http://127.0.0.1:8080
cd catalog
pip install -r requirements.txt
python app.py

# In a second terminal: storefront on http://127.0.0.1:5000
cd web
pip install -r requirements.txt
FLASK_SECRET_KEY=dev CATALOG_API_URL=http://127.0.0.1:8080 python app.py
```

The reviews section stays hidden unless `REVIEWS_API_URL` is set.

Unit tests:

```bash
cd web
pip install -r requirements.txt -r requirements-dev.txt
FLASK_SECRET_KEY=test pytest tests
```

## Deploy to AWS

> **Cost:** this creates billable resources, including a NAT gateway, two load balancers, EC2 instances and a Fargate task. Tear everything down when you are done.

### Prerequisites

- AWS CLI, AWS SAM CLI and Docker.
- An AWS CLI profile named `shoplite`. Region `us-east-1`, environment `dev`. Several files assume these values.
- Secrets Manager secrets `shoplite/dev/web/flask-secret-key` and `shoplite/dev/catalog/api-token`.
- SSM parameter `/shoplite/dev/catalog/page-size`.
- A CodeConnections connection to your GitHub fork.
- Your own value for `OWNER` in `scripts/deploy.sh`, used to tag resources.

### Order

1. Base infrastructure (network, artifacts bucket, web servers):
   ```bash
   ./scripts/deploy.sh
   ```
2. Reviews service:
   ```bash
   cd reviews && sam build && sam deploy --profile shoplite
   ```
3. Deploy `infra/ecr.yaml`, then build the catalog image and push it with tag `v2`.
4. Deploy `infra/ecs-catalog.yaml` with `ApiTokenSecretArn`.
5. Store the catalog URL (the `CatalogUrl` stack output) in the SSM parameter `/shoplite/dev/catalog/api-url`.
6. Deploy the pipelines (`infra/pipeline-web.yaml`, `infra/pipeline-catalog.yaml`, `reviews/codepipeline.yaml`) with `ConnectionArn` and `FullRepositoryId`. The web pipeline also needs `ApprovalEmail`.
7. Deploy `infra/observability.yaml` with `AlertEmail`.

Templates that take an `Owner` parameter need it set. Templates that create IAM roles need `--capabilities CAPABILITY_IAM`.

### Teardown

- `scripts/reset.sh` removes all ShopLite stacks, including reviews data, ECR images and artifacts. It reads your AWS settings (such as `AWS_PROFILE` and `AWS_REGION`) from a local `env.sh` file, which is not committed. Copy `env.sh.example` to create it.
- `scripts/destroy.sh` removes only the base stacks created by `deploy.sh`.

Both keep the secrets. Run them from the repository root.

## Known limitations

This is a learning project, not a production setup.

- HTTP only: there is no domain or TLS certificate.
- `POST /reviews` has no authentication.
- `/boom` on the web and catalog services raises an error on purpose, to test logs and alarms. It is publicly reachable.
- The catalog test listener (port 8080) is open to the internet.
- The `prod` environment is accepted by the templates, but scripts and some config files are set to `dev`.
