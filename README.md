# Project Bedrock

InnovateMart's first production deployment of the Online Boutique shop (microservices-demo v0.10.7) on Amazon EKS, with infrastructure as code, a managed Redis cart, images in ECR, traffic through an Application Load Balancer, GitHub Actions pipelines and Prometheus/Grafana monitoring.

## Architecture

![Project Bedrock architecture](architecture.png)

- **Network:** VPC `project-bedrock-vpc` (10.0.0.0/16) with 2 public and 2 private subnets across us-east-1a and us-east-1b, one internet gateway and exactly one NAT gateway.
- **Compute:** EKS cluster `project-bedrock-cluster` (version 1.37, standard support) with the managed node group `bedrock-nodes` (3 x t3.medium, Amazon Linux 2023) in the private subnets. Authentication mode is `API`; control plane logs (api, audit, authenticator) go to CloudWatch.
- **Application:** the 11 Online Boutique services, installed with the app's own Helm chart as release `onlineboutique` in the `online-boutique` namespace.
- **Data:** the cart service uses ElastiCache for Redis (`bedrock-cart-redis`) instead of the in-cluster Redis pod. The connection string is stored in Secrets Manager as `project-bedrock/cart-redis`.
- **Images:** 11 ECR repositories named `project-bedrock/<service>`, built for linux/amd64 and tagged with the full Git commit SHA.
- **Traffic:** Internet, then an ALB created by the AWS Load Balancer Controller from `boutique-ingress`, then the `frontend` service. The controller gets its AWS permissions from EKS Pod Identity (role `bedrock-lbc`).
- **Access:** the read-only IAM user `bedrock-dev-view` is mapped into Kubernetes with an EKS access entry and `AmazonEKSViewPolicy`.
- **Delivery:** GitHub Actions authenticates to AWS with OIDC (role `bedrock-github-actions`). No AWS keys are stored.
- **Monitoring:** kube-prometheus-stack (release `kps`, namespace `monitoring`).

## Prerequisites

- An AWS account, working as an IAM user or SSO role (not root), with MFA on root.
- Tools: Git, Docker, Terraform 1.11 or later, AWS CLI v2, kubectl, Helm 3, jq.
- Region `us-east-1`.
- A Terraform state bucket created by hand (the only resource made outside Terraform):

```bash
aws s3api create-bucket --bucket bedrock-tfstate-<student-id> --region us-east-1
aws s3api put-bucket-versioning --bucket bedrock-tfstate-<student-id> \
  --versioning-configuration Status=Enabled
aws s3api put-public-access-block --bucket bedrock-tfstate-<student-id> \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```

- A monthly budget `bedrock-budget` ($20, email alert at 80%), managed in `terraform/budget.tf`.
- A GitHub environment named `production` with a required reviewer.

## Rehearsal on the AWS Emulator

Before spending money, the Terraform is applied to the local AWS Emulator.

1. Start the emulator (Docker on Windows and macOS) and point the shell at it:

```bash
docker run --rm -d --name aws-emulator --memory=2g -p 127.0.0.1:9297:9297 \
  -e HOME="$HOME" -v "$HOME/.aws/emulator:$HOME/.aws/emulator" \
  aws-emulator -p 9297 --telemetry off

unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
export AWS_ENDPOINT_URL=https://127.0.0.1:9297
export AWS_SHARED_CREDENTIALS_FILE=~/.aws/emulator/9297/emulator_credentials
export AWS_CONFIG_FILE=~/.aws/emulator/9297/config
export AWS_CA_BUNDLE=~/.aws/emulator/9297/ca.pem
export AWS_REGION=us-east-1
```

2. The `use_emulator` variable (default `false`) switches the AWS provider to the emulator endpoints through a dynamic `endpoints` block, and skips the budget (`count = var.use_emulator ? 0 : 1`).
3. A local-only file `terraform/emulator_override.tf` replaces the S3 backend with a local one. It is git-ignored together with `emulator.tfstate*` and `.terraform-emulator/`.
4. Apply twice and save the evidence:

```bash
cd terraform
export TF_DATA_DIR=.terraform-emulator
terraform init
terraform apply -auto-approve -var-file=emulator.tfvars -no-color | tee ../evidence/emulator-apply.txt
terraform plan -var-file=emulator.tfvars -no-color | tee ../evidence/emulator-replan.txt
```

The evidence files are `evidence/emulator-apply.txt` (ends with "Apply complete!") and `evidence/emulator-replan.txt` (contains "No changes.").

## Deploy

1. Create the infrastructure from a laptop (the first apply creates the GitHub OIDC role, so it cannot come from the pipeline):

```bash
cd terraform
terraform init
terraform apply
```

2. Connect kubectl:

```bash
aws eks update-kubeconfig --name project-bedrock-cluster --region us-east-1
kubectl get nodes
```

3. Build and deploy by running the `deploy` workflow (Actions, then deploy, then Run workflow). It builds the 11 images, installs the AWS Load Balancer Controller, installs the shop with Helm, applies the Ingress and checks the ALB health endpoint.
4. The manual equivalent of the shop install:

```bash
PREFIX=$(terraform -chdir=terraform output -raw ecr_repository_prefix)
TAG=$(git rev-parse HEAD)
REDIS=$(aws secretsmanager get-secret-value --secret-id project-bedrock/cart-redis \
  --query SecretString --output text)
helm upgrade --install onlineboutique ./helm-chart -n online-boutique --create-namespace \
  -f helm/values-eks.yaml --set images.repository="$PREFIX" --set images.tag="$TAG" \
  --set cartDatabase.connectionString="$REDIS" --wait --timeout 10m
kubectl apply -f k8s/ingress.yaml
```

5. Monitoring:

```bash
helm upgrade --install kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack \
  -n monitoring --create-namespace -f monitoring/kps-values.yaml --wait --timeout 10m
kubectl port-forward -n monitoring svc/kps-grafana 3000:80
```

The Grafana liveness probe delay is 120 seconds and its memory limit is 512Mi, because Grafana runs database migrations on first start.

## Pipeline

**`.github/workflows/terraform.yml`**
- Runs on pull requests and on pushes to `main` that change `terraform/**`.
- Authenticates with `aws-actions/configure-aws-credentials` and `role-to-assume` (OIDC, `id-token: write`).
- On pull requests it runs `terraform fmt -check`, `terraform validate` and `terraform plan`, then posts the plan as a pull request comment that starts with `### Terraform plan`.
- On push to `main` it runs `terraform apply -auto-approve` in a job that uses the `production` environment, which needs a reviewer's approval.

**`.github/workflows/deploy.yml`**
- Runs on pushes to `main` that change `src/**`, `helm/**` or `k8s/**`, and on manual dispatch.
- A job matrix builds all 11 images in parallel for linux/amd64 and pushes them to ECR tagged with the commit SHA.
- The deploy job reads the Redis connection string from Secrets Manager, installs the AWS Load Balancer Controller, runs the Helm install, applies `k8s/ingress.yaml`, and ends with a check that fails the run unless `http://<ALB>/_healthz` returns 200.

**OIDC trust:** the role `bedrock-github-actions` trusts only `token.actions.githubusercontent.com`, requires `aud = sts.amazonaws.com`, and limits `sub` to this repository. It has an EKS access entry with `AmazonEKSClusterAdminPolicy` so the workflow can run Helm and kubectl.

## Teardown

Do steps 1 to 3 at the end of every work session. Do all four only after the grade is published.

1. Delete the Ingress, then wait until the ALB is gone from the EC2 console. Skipping this leaves the ALB and its security groups behind, and they block VPC deletion.

```bash
kubectl delete -f k8s/ingress.yaml
```

2. Uninstall the Helm releases:

```bash
helm uninstall kps -n monitoring
helm uninstall onlineboutique -n online-boutique
helm uninstall aws-load-balancer-controller -n kube-system
```

3. Destroy the infrastructure:

```bash
cd terraform
terraform destroy
```

4. Delete the access key of `bedrock-dev-view` if Terraform did not, then empty and delete the state bucket.