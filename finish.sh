#!/usr/bin/env bash
# Project Bedrock - finishing script. Run from the repo root in Git Bash.
#
#   bash finish.sh check        read-only checks of the whole exam + writes grading.json
#   bash finish.sh monitoring   installs Prometheus + Grafana (Stage 7)
#   bash finish.sh pr           makes a branch for the pull-request test (Stage 6)
#   bash finish.sh commit       commits the exam files and pushes to main
#
# It never runs terraform apply or terraform destroy.

REGION=us-east-1
CLUSTER=project-bedrock-cluster
NS=online-boutique
DEV_USER=bedrock-dev-view
PASS=0
FAIL=0

ok()    { echo "  [PASS] $*"; PASS=$((PASS+1)); }
bad()   { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
note()  { echo "  [INFO] $*"; }
title() { echo; echo "=== $* ==="; }

[ -e .git ] && [ -d terraform ] || { echo "Run this from the repo root (the folder with terraform/ and .git)."; exit 1; }
for t in aws kubectl terraform helm git; do
  command -v "$t" >/dev/null || { echo "Missing tool: $t"; exit 1; }
done

# ---------------------------------------------------------------- check
do_check() {
  ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null | tr -d '\r')
  [ -n "$ACCOUNT" ] || { echo "AWS login not working. Try: aws sts get-caller-identity"; exit 1; }
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
  git fetch -q origin 2>/dev/null

  title "1. Required files (STD-01)"
  missing=0
  for f in README.md submission.json grading.json architecture.png \
    terraform/backend.tf terraform/providers.tf terraform/variables.tf terraform/vpc.tf \
    terraform/eks.tf terraform/ecr.tf terraform/elasticache.tf terraform/secrets.tf \
    terraform/iam.tf terraform/budget.tf terraform/outputs.tf terraform/emulator.tfvars \
    src helm-chart helm/values-eks.yaml k8s/ingress.yaml monitoring/kps-values.yaml \
    evidence/emulator-apply.txt evidence/emulator-replan.txt evidence/grafana-boutique.png \
    .github/workflows/terraform.yml .github/workflows/deploy.yml; do
    [ -e "$f" ] || { bad "missing: $f"; missing=1; }
  done
  [ $missing = 0 ] && ok "all required paths exist"

  if [ -f submission.json ]; then
    for k in student_id full_name aws_account_id github_repo store_url; do
      grep -q "\"$k\"" submission.json || bad "submission.json has no $k"
    done
    grep -q "YOUR FULL NAME" submission.json && bad "submission.json still says YOUR FULL NAME"
    grep -q "$ACCOUNT" submission.json && ok "submission.json account id matches" \
      || bad "submission.json aws_account_id is not $ACCOUNT"
  fi

  title "2. Terraform outputs and plan"
  (cd terraform && terraform output -json) > .grading.tmp 2>/dev/null
  n=$(grep -c '"sensitive": *false' .grading.tmp)
  s=$(grep -c '"sensitive": *true' .grading.tmp)
  if [ "$n" = 8 ] && [ "$s" = 0 ]; then
    mv .grading.tmp grading.json; ok "grading.json written (8 outputs, none sensitive)"
  else
    rm -f .grading.tmp; bad "found $n non-sensitive and $s sensitive outputs (need exactly 8 and 0)"
  fi
  (cd terraform && terraform plan -detailed-exitcode -input=false -no-color) > .plan.log 2>&1
  rc=$?
  if [ $rc = 0 ]; then ok "terraform plan: No changes"
  elif [ $rc = 2 ]; then bad "terraform plan wants changes (do NOT apply; send me this):"; tail -30 .plan.log
  else bad "terraform plan error:"; tail -15 .plan.log; fi
  rm -f .plan.log

  title "3. AWS resources"
  got=$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
    --query 'cluster.[status,version,upgradePolicy.supportType,accessConfig.authenticationMode]' --output text | tr -d '\r' | tr '\t' ' ')
  [ "$got" = "ACTIVE 1.37 STANDARD API" ] && ok "cluster: $got" || bad "cluster is '$got' (need ACTIVE 1.37 STANDARD API)"
  got=$(aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name bedrock-nodes --region "$REGION" \
    --query 'nodegroup.[status,amiType,instanceTypes[0],scalingConfig.minSize,scalingConfig.desiredSize,scalingConfig.maxSize]' --output text | tr -d '\r' | tr '\t' ' ')
  [ "$got" = "ACTIVE AL2023_x86_64_STANDARD t3.medium 2 3 3" ] && ok "node group: $got" || bad "node group is '$got'"
  VPC=$(cd terraform && terraform output -raw vpc_id 2>/dev/null | tr -d '\r')
  got=$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$VPC" "Name=state,Values=available" --query 'length(NatGateways)' --output text | tr -d '\r')
  [ "$got" = 1 ] && ok "exactly one NAT gateway" || bad "NAT gateways available: $got (need 1)"
  got=$(aws elasticache describe-cache-clusters --cache-cluster-id bedrock-cart-redis \
    --query 'CacheClusters[0].[CacheClusterStatus,Engine,CacheNodeType,NumCacheNodes,TransitEncryptionEnabled]' --output text | tr -d '\r' | tr '\t' ' ')
  [ "$got" = "available redis cache.t4g.micro 1 False" ] && ok "redis: $got" || bad "redis is '$got'"
  got=$(aws ecr describe-repositories --region "$REGION" \
    --query 'length(repositories[?starts_with(repositoryName, `project-bedrock/`)])' --output text | tr -d '\r')
  [ "$got" = 11 ] && ok "11 ECR repositories" || bad "ECR repositories: $got (need 11)"
  aws secretsmanager describe-secret --secret-id project-bedrock/cart-redis --region "$REGION" >/dev/null 2>&1 \
    && ok "secret project-bedrock/cart-redis exists" || bad "secret missing"
  got=$(aws budgets describe-budget --account-id "$ACCOUNT" --budget-name bedrock-budget \
    --query 'Budget.BudgetLimit.Amount' --output text 2>/dev/null | tr -d '\r')
  case "$got" in 20*) ok "budget limit $got";; *) bad "budget bedrock-budget not found or limit is '$got'";; esac

  title "4. Application (APP and IMG checks)"
  bad_deploys=$(kubectl get deploy -n $NS -o jsonpath='{range .items[*]}{.metadata.name}={.status.readyReplicas}/{.spec.replicas}{"\n"}{end}' \
    | tr -d '\r' | awk -F'[=/]' 'NF>=3 && $2!=$3')
  count=$(kubectl get deploy -n $NS --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$count" = 11 ] && [ -z "$bad_deploys" ] && ok "11 deployments, all replicas ready" || bad "deployments: $count; not ready: $bad_deploys"
  kubectl get deploy redis-cart -n $NS >/dev/null 2>&1 && bad "redis-cart deployment exists" || ok "no redis-cart deployment"
  REDIS_EP=$(cd terraform && terraform output -raw redis_endpoint 2>/dev/null | tr -d '\r')
  addr=$(kubectl get deploy cartservice -n $NS -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="REDIS_ADDR")].value}' | tr -d '\r')
  [ "$addr" = "$REDIS_EP:6379" ] && ok "cartservice REDIS_ADDR matches redis_endpoint:6379" || bad "REDIS_ADDR is '$addr'"
  lbs=$(kubectl get svc -n $NS -o jsonpath='{range .items[*]}{.spec.type}{"\n"}{end}' | tr -d '\r' | grep -c LoadBalancer)
  [ "$lbs" = 0 ] && ok "no LoadBalancer service" || bad "$lbs LoadBalancer service(s) in $NS"
  [ "$(kubectl get deploy aws-load-balancer-controller -n kube-system -o jsonpath='{.status.readyReplicas}' | tr -d '\r')" -ge 1 ] 2>/dev/null \
    && ok "load balancer controller ready" || bad "load balancer controller not ready"
  kubectl get sa aws-load-balancer-controller -n kube-system -o jsonpath='{.metadata.annotations}' | grep -q 'role-arn' \
    && bad "controller service account has a role-arn annotation" || ok "no role-arn annotation (Pod Identity)"
  PREFIX=$(cd terraform && terraform output -raw ecr_repository_prefix 2>/dev/null | tr -d '\r')
  IMGS=$(kubectl get pods -n $NS -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | tr -d '\r')
  [ "$(echo "$IMGS" | grep -vc "^$PREFIX/")" = 0 ] && ok "all images come from $PREFIX" || bad "some images are not from the ECR prefix"
  tags=$(echo "$IMGS" | sed 's/.*://' | sort -u)
  if [ "$(echo "$tags" | wc -l | tr -d ' ')" = 1 ] && [ "${#tags}" = 40 ]; then
    ok "one 40-character tag on every image"
    git merge-base --is-ancestor "$tags" origin/main 2>/dev/null && ok "tag is a commit on main" || bad "tag $tags is not a commit on origin/main"
  else
    bad "image tags are not one 40-character SHA: $tags"
  fi
  ALB=$(kubectl get ingress boutique-ingress -n $NS -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' | tr -d '\r')
  [ -n "$ALB" ] && ok "ingress address: $ALB" || bad "ingress has no address"
  grep -q "$ALB" submission.json 2>/dev/null && ok "store_url matches the ingress" || bad "store_url in submission.json does not match $ALB"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "http://$ALB/_healthz")
  [ "$code" = 200 ] && ok "/_healthz returns 200" || bad "/_healthz returned $code"

  title "5. Monitoring"
  np=$(kubectl get pods -n monitoring --no-headers 2>/dev/null | wc -l | tr -d ' ')
  nr=$(kubectl get pods -n monitoring --no-headers 2>/dev/null | grep -c Running)
  [ "$np" -gt 0 ] && [ "$np" = "$nr" ] && ok "all $np monitoring pods Running" || bad "monitoring pods: $nr running of $np (run: bash finish.sh monitoring)"
  grep -q 'initialDelaySeconds: *120' monitoring/kps-values.yaml 2>/dev/null && grep -q '512Mi' monitoring/kps-values.yaml 2>/dev/null \
    && ok "kps-values.yaml has delay 120 and 512Mi" || bad "kps-values.yaml missing delay 120 or 512Mi"

  title "6. Developer access (Stage 5)"
  pol=$(aws iam list-attached-user-policies --user-name $DEV_USER --query 'AttachedPolicies[].PolicyName' --output text | tr -d '\r')
  inl=$(aws iam list-user-policies --user-name $DEV_USER --query 'length(PolicyNames)' --output text | tr -d '\r')
  [ "$pol" = "ReadOnlyAccess" ] && [ "$inl" = 0 ] && ok "only ReadOnlyAccess attached" || bad "policies: '$pol', inline: $inl"
  aws iam get-login-profile --user-name $DEV_USER >/dev/null 2>&1 && ok "console login profile exists" || bad "no console login profile"
  aws eks list-associated-access-policies --cluster-name "$CLUSTER" --region "$REGION" \
    --principal-arn "arn:aws:iam::$ACCOUNT:user/$DEV_USER" --query 'associatedAccessPolicies[].policyArn' --output text 2>/dev/null \
    | grep -q AmazonEKSViewPolicy && ok "access entry has AmazonEKSViewPolicy" || bad "no AmazonEKSViewPolicy access entry"
  kubectl get cm aws-auth -n kube-system -o yaml 2>/dev/null | grep -q "$DEV_USER" && bad "aws-auth mentions the user" || ok "aws-auth does not mention the user"
  if aws configure list-profiles 2>/dev/null | tr -d '\r' | grep -qx dev; then
    aws sts get-caller-identity --profile dev --query Arn --output text | grep -q "user/$DEV_USER" && ok "dev profile is $DEV_USER" || bad "dev profile is not $DEV_USER"
    aws secretsmanager describe-secret --secret-id project-bedrock/cart-redis --profile dev --region "$REGION" >/dev/null 2>&1 \
      && ok "dev can describe the secret" || bad "dev cannot describe the secret"
    aws secretsmanager get-secret-value --secret-id project-bedrock/cart-redis --profile dev --region "$REGION" >/dev/null 2>&1 \
      && bad "dev CAN read the secret value (must be denied)" || ok "get-secret-value is denied"
    KC=.dev-kubeconfig
    aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" --profile dev --kubeconfig "$KC" >/dev/null 2>&1
    KUBECONFIG=$KC kubectl get pods -A >/dev/null 2>&1 && ok "dev can list pods in all namespaces" || bad "dev cannot list pods"
    for c in "create deployments -n $NS" "delete pods -n $NS" "get secrets -n $NS"; do
      r=$(KUBECONFIG=$KC kubectl auth can-i $c 2>/dev/null | tr -d '\r')
      [ "$r" = no ] && ok "can-i $c = no" || bad "can-i $c = '$r' (must be no)"
    done
    rm -f "$KC"
  else
    note "No 'dev' AWS profile on this laptop yet. To make one (the secret never goes in Git):"
    note "  aws iam create-access-key --user-name $DEV_USER"
    note "  aws configure --profile dev      (paste the key, region us-east-1)"
    note "Save the key ID and secret for the submission form, then run this check again."
  fi

  title "7. Repository hygiene"
  git log --all -p 2>/dev/null | grep -qE '(AKIA|ASIA)[A-Z0-9]{16}' && bad "AWS access key found in git history!" || ok "no AWS keys in history"
  git ls-files | grep -E '\.tfstate|emulator_override' >/dev/null && bad "state or emulator_override file is committed" || ok "no state files committed"
  if [ -n "$REDIS_EP" ]; then
    hits=$(git log --all --oneline -S "$REDIS_EP" -- . ':!grading.json' 2>/dev/null | wc -l | tr -d ' ')
    [ "$hits" = 0 ] && ok "redis endpoint only appears in grading.json" || bad "redis endpoint appears in $hits other commit(s)"
  fi
  for w in terraform deploy; do
    f=.github/workflows/$w.yml
    [ -f $f ] || continue
    grep -q 'id-token: *write' $f && grep -q 'role-to-assume' $f && ! grep -q 'aws-access-key-id' $f \
      && ok "$f: OIDC set up, no access keys" || bad "$f: needs id-token: write, role-to-assume, and no aws-access-key-id"
  done
  grep -q '### Terraform plan' .github/workflows/terraform.yml 2>/dev/null && ok "terraform.yml posts '### Terraform plan'" || bad "terraform.yml has no '### Terraform plan' comment"
  grep -q 'environment: *production' .github/workflows/terraform.yml 2>/dev/null && ok "terraform.yml apply uses environment production" || bad "terraform.yml has no 'environment: production'"
  got=$(grep '^## ' README.md 2>/dev/null | tr -d '\r' | grep -xE '## (Architecture|Prerequisites|Rehearsal on the AWS Emulator|Deploy|Pipeline|Teardown)' | tr '\n' '|')
  [ "$got" = "## Architecture|## Prerequisites|## Rehearsal on the AWS Emulator|## Deploy|## Pipeline|## Teardown|" ] \
    && ok "README has the six headings in order" || bad "README headings wrong or out of order"

  echo
  echo "RESULT: $PASS passed, $FAIL failed"
  echo "Manual items this script cannot do: Grafana screenshot, merged PR with plan comment, emulator evidence, Google Form."
}

# ----------------------------------------------------------- monitoring
do_monitoring() {
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
  mkdir -p monitoring
  if [ ! -f monitoring/kps-values.yaml ]; then
    cat > monitoring/kps-values.yaml <<'EOF'
grafana:
  livenessProbe:
    httpGet:
      path: /api/health
      port: 3000
    initialDelaySeconds: 120
    timeoutSeconds: 30
    failureThreshold: 10
  resources:
    requests:
      memory: 256Mi
    limits:
      memory: 512Mi
EOF
    echo "Created monitoring/kps-values.yaml"
  fi
  grep -q 'initialDelaySeconds: *120' monitoring/kps-values.yaml && grep -q '512Mi' monitoring/kps-values.yaml \
    || { echo "monitoring/kps-values.yaml must set Grafana liveness delay 120 and memory limit 512Mi"; exit 1; }

  helm upgrade --install kps oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack \
    -n monitoring --create-namespace -f monitoring/kps-values.yaml --wait --timeout 10m \
    || { echo; echo "Helm failed. If a release is stuck: helm uninstall kps -n monitoring   then run this again."; exit 1; }

  echo; kubectl get pods -n monitoring
  PW=$(kubectl get secret kps-grafana -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d)
  echo
  echo "Grafana is starting a port-forward on http://localhost:3000"
  echo "  user: admin     password: $PW"
  echo "In Grafana: Dashboards > Kubernetes / Compute Resources / Namespace (Pods)"
  echo "Pick namespace online-boutique, make sure the 11 pods show, then take a screenshot"
  echo "and save it as evidence/grafana-boutique.png in this repo."
  kubectl port-forward -n monitoring svc/kps-grafana 3000:80 >/dev/null 2>&1 &
  PF=$!
  read -r -p "Press Enter when the screenshot is saved..." _
  kill $PF 2>/dev/null
  [ -f evidence/grafana-boutique.png ] && echo "Found evidence/grafana-boutique.png" || echo "evidence/grafana-boutique.png is still missing"
}

# ------------------------------------------------------------------- pr
do_pr() {
  git checkout -b pr-plan-test || exit 1
  echo "# pipeline test $(date +%s)" >> terraform/outputs.tf
  git add terraform/outputs.tf
  git commit -m "Test: terraform plan comment on pull request"
  git push -u origin pr-plan-test
  git checkout main
  echo
  echo "Now open this link, create the pull request, and wait for the '### Terraform plan' comment:"
  echo "  https://github.com/JanetChisom/Third-Semster-Project/pull/new/pr-plan-test"
  echo "Then merge it. The apply job on main waits for your approval on the 'production' environment: approve it."
}

# --------------------------------------------------------------- commit
do_commit() {
  if git log --all -p 2>/dev/null | grep -qE '(AKIA|ASIA)[A-Z0-9]{16}'; then
    echo "STOP: an AWS access key is in your git history. Tell me before pushing anything."; exit 1
  fi
  touch .gitignore
  for l in emulator_override.tf 'emulator.tfstate*' .terraform-emulator/ .dev-kubeconfig; do
    grep -qxF "$l" .gitignore || echo "$l" >> .gitignore
  done
  for p in .gitignore README.md submission.json grading.json architecture.png monitoring evidence; do
    [ -e "$p" ] && git add "$p"
  done
  git commit -m "Add exam deliverables" || echo "(nothing new to commit)"
  git push origin main
}

case "${1:-check}" in
  check) do_check ;;
  monitoring) do_monitoring ;;
  pr) do_pr ;;
  commit) do_commit ;;
  *) echo "Usage: bash finish.sh [check|monitoring|pr|commit]" ;;
esac