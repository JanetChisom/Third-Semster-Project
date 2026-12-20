#!/usr/bin/env bash
# Run this in the EMULATOR terminal, from the repo root:
#   bash emulator-run.sh
# It refuses to run against your real AWS account.

ACCT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null | tr -d '\r')
if [ "$ACCT" != "000000000000" ]; then
  echo "STOP: AWS account is '$ACCT', not 000000000000."
  echo "This terminal is not pointed at the emulator. Nothing was changed."
  exit 1
fi
echo "Emulator account confirmed (000000000000)."

[ -d terraform ] || { echo "Run this from the repo root."; exit 1; }
cd terraform || exit 1
mkdir -p ../evidence

# git-ignore the local-only files
for l in emulator_override.tf 'emulator.tfstate*' .terraform-emulator/; do
  grep -qxF "$l" ../.gitignore 2>/dev/null || echo "$l" >> ../.gitignore
done

# always remove the override and the local state when the script ends
cleanup() {
  rm -f emulator_override.tf emulator.tfstate emulator.tfstate.backup
  echo "Cleaned up emulator_override.tf and emulator state."
}
trap cleanup EXIT

rm -f emulator.tfstate emulator.tfstate.backup
rm -rf .terraform-emulator

# reuse the AWS provider already downloaded for real AWS (avoids a slow download)
if [ -d .terraform/providers ]; then
  mkdir -p .terraform-emulator
  cp -r .terraform/providers .terraform-emulator/providers
  echo "Reusing the provider already on this laptop."
else
  echo "No local provider found; init will try to download it."
fi

cat > emulator_override.tf <<'EOF'
terraform {
  backend "local" {
    path = "emulator.tfstate"
  }
}
EOF

export TF_DATA_DIR=.terraform-emulator

echo "== terraform init =="
terraform init -input=false || { echo "init failed"; exit 1; }

echo "== terraform apply (emulator) =="
terraform apply -auto-approve -input=false -var-file=emulator.tfvars -no-color | tee ../evidence/emulator-apply.txt
if ! grep -q "Apply complete!" ../evidence/emulator-apply.txt; then
  echo
  echo "APPLY DID NOT FINISH. Send me the last 30 lines of the output above."
  exit 1
fi

echo "== terraform plan (second run, must say No changes.) =="
terraform plan -input=false -var-file=emulator.tfvars -no-color | tee ../evidence/emulator-replan.txt
if ! grep -q "No changes." ../evidence/emulator-replan.txt; then
  echo
  echo "REPLAN SHOWS CHANGES. Send me the plan output above."
  exit 1
fi

echo
echo "DONE: evidence/emulator-apply.txt and evidence/emulator-replan.txt are ready."
grep -q "project-bedrock-cluster" ../evidence/emulator-apply.txt \
  && echo "emulator-apply.txt mentions project-bedrock-cluster (EMU-03 ok)" \
  || echo "WARNING: emulator-apply.txt does not mention project-bedrock-cluster"