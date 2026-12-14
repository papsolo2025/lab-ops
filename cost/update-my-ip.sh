#!/usr/bin/env bash
# update-my-ip.sh - point every lab allow-list at your current public IP, safely.
#
# Updates, in order:
#   1. Terraform: my_ip_cidr  -> security groups (SSH, Jenkins, Nexus, SonarQube, nginx)
#                               + EKS public endpoint
#   2. Grafana Ingress        -> ALB allow-list for /grafana   (helm upgrade, reuse values)
#   3. orders-api Ingress     -> ALB allow-list for the app    (helm upgrade, reuse values)
#
# Safety rails (the lessons from 2026-12-12):
#   - refuses to run unless lab-terraform is on an up-to-date, clean main
#   - saves the plan and refuses to apply if it destroys or replaces anything
#   - shows the plan summary and asks before applying (skip with --yes)
#   - Kubernetes changes go through Helm, never kubectl edit/annotate (no field-ownership conflicts)
#
# Usage:
#   ./update-my-ip.sh               # detect your IP, update everything
#   ./update-my-ip.sh 203.0.113.7   # use a given IP
#   ./update-my-ip.sh --yes         # don't ask before terraform apply
#   ./update-my-ip.sh --skip-app    # leave the orders-api Ingress alone
#
# Settings (environment variables):
#   LAB_ROOT   default: ~/devops-lab/devops-lab-starter-kit
#   APP_NS     default: prod
set -euo pipefail

LAB_ROOT="${LAB_ROOT:-$HOME/devops-lab/devops-lab-starter-kit}"
TF_DIR="$LAB_ROOT/lab-terraform/envs/lab"
APP_CHART="$LAB_ROOT/lab-app/helm/orders-api"
APP_NS="${APP_NS:-prod}"
CLUSTER="${CLUSTER:-devops-lab}"
ASSUME_YES=false
SKIP_APP=false
IP=""

for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=true ;;
    --skip-app) SKIP_APP=true ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) IP="$arg" ;;
  esac
done

say()  { printf '\n==> %s\n' "$*"; }
die()  { printf '\nSTOP: %s\n' "$*" >&2; exit 1; }

for cmd in curl git terraform aws kubectl helm jq; do
  command -v "$cmd" >/dev/null || die "$cmd is not installed"
done

# ---------------------------------------------------------------- 0. which IP?
if [[ -z "$IP" ]]; then
  IP=$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')
fi
[[ "$IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "'$IP' doesn't look like an IPv4 address"
CIDR="$IP/32"
say "Your public IP: $CIDR"

cd "$TF_DIR" || die "can't find $TF_DIR (set LAB_ROOT)"
[[ -f personal.auto.tfvars ]] || die "personal.auto.tfvars not found in $TF_DIR"
if ls personal.auto.tfvars.bak* >/dev/null 2>&1; then
  die "found personal.auto.tfvars.bak* in $TF_DIR (contains your IP; not git-ignored). Delete it first: rm $TF_DIR/personal.auto.tfvars.bak*"
fi

current=$(sed -nE 's/^my_ip_cidr *= *"([^"]+)".*/\1/p' personal.auto.tfvars)
live=$(aws eks describe-cluster --name "$CLUSTER" \
        --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text 2>/dev/null || echo "unknown")
echo "    in personal.auto.tfvars: ${current:-<not set>}"
echo "    live on the EKS endpoint: $live"

# ------------------------------------------------- 1. git guard (apply from main only)
say "Checking lab-terraform is on an up-to-date, clean main"
branch=$(git rev-parse --abbrev-ref HEAD)
[[ "$branch" == "main" ]] || die "on branch '$branch'. Run: git checkout main && git pull --ff-only"
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || die "uncommitted changes in lab-terraform: commit or stash them first"
git fetch --quiet origin
behind=$(git rev-list --count HEAD..origin/main)
[[ "$behind" -eq 0 ]] || die "main is $behind commit(s) behind GitHub. Run: git pull --ff-only"
echo "    OK: main, clean, up to date"

# ------------------------------------------------------------- 2. terraform
if [[ "$current" == "$CIDR" && "$live" == "$CIDR" ]]; then
  say "Terraform already uses $CIDR: nothing to change there"
else
  say "Setting my_ip_cidr = $CIDR"
  backup_dir="${XDG_STATE_HOME:-$HOME/.local/state}/devops-lab"
  mkdir -p "$backup_dir" && chmod 700 "$backup_dir"
  backup="$backup_dir/personal.auto.tfvars.$(date +%Y%m%d-%H%M%S).bak"
  cp personal.auto.tfvars "$backup" && chmod 600 "$backup"
  echo "    backup (outside the repo): $backup"
  if grep -q '^my_ip_cidr' personal.auto.tfvars; then
    sed -i -E "s|^my_ip_cidr *=.*|my_ip_cidr = \"$CIDR\"|" personal.auto.tfvars
  else
    echo "my_ip_cidr = \"$CIDR\"" >> personal.auto.tfvars
  fi
  grep '^my_ip_cidr' personal.auto.tfvars

  say "terraform plan"
  set +e
  terraform plan -out tfplan -no-color -detailed-exitcode > plan.txt 2>&1
  rc=$?
  set -e
  case "$rc" in
    0) echo "    No changes" ;;
    2) ;;
    *) tail -30 plan.txt; die "terraform plan failed (full output in $TF_DIR/plan.txt)" ;;
  esac

  if [[ "$rc" -eq 2 ]]; then
    echo "    Resources that would change:"
    grep -E '^  # .* (will be|must be)' plan.txt | sed 's/^  # /      /' || true
    grep -E '^Plan:' plan.txt
    if grep -qE 'will be destroyed|must be replaced' plan.txt; then
      die "the plan destroys or replaces something. An IP change should only update in place. Read $TF_DIR/plan.txt before doing anything else."
    fi
    if [[ "$ASSUME_YES" != true ]]; then
      read -r -p "Apply these changes? [y/N] " answer
      [[ "$answer" =~ ^[Yy]$ ]] || die "not applied (plan saved as tfplan)"
    fi
    say "terraform apply"
    terraform apply tfplan
  fi
fi

# ------------------------------------------------------ 3. wait for kubectl access
say "Waiting for kubectl to reach the cluster"
for _ in $(seq 1 12); do
  if kubectl get --raw /readyz >/dev/null 2>&1; then echo "    OK"; break; fi
  sleep 10
done
kubectl get --raw /readyz >/dev/null 2>&1 || die "still can't reach the EKS API. Check the endpoint allow-list with: aws eks describe-cluster --name $CLUSTER"

# ------------------------------------------------------------- 4. Grafana ALB rule
say "Grafana Ingress allow-list -> $CIDR"
kps_chart=$(helm list -n monitoring -f '^monitoring$' -o json | jq -r '.[0].chart // empty')
[[ -n "$kps_chart" ]] || die "Helm release 'monitoring' not found in namespace monitoring"
kps_version="${kps_chart#kube-prometheus-stack-}"
helm upgrade monitoring prometheus-community/kube-prometheus-stack \
  --namespace monitoring --version "$kps_version" --reuse-values \
  --set-string grafana.ingress.annotations."alb\.ingress\.kubernetes\.io/inbound-cidrs"="$CIDR" \
  --wait --timeout 10m >/dev/null
echo "    OK: monitoring release updated (chart $kps_version, other values kept)"

# ---------------------------------------------------------- 5. orders-api ALB rule
if [[ "$SKIP_APP" == true ]]; then
  say "Skipping the orders-api Ingress (--skip-app)"
elif ! helm status orders-api -n "$APP_NS" >/dev/null 2>&1; then
  say "orders-api isn't deployed in $APP_NS: nothing to update"
else
  say "orders-api Ingress allow-list -> $CIDR"
  [[ -d "$APP_CHART" ]] || die "chart not found at $APP_CHART (set LAB_ROOT, or use --skip-app)"
  helm upgrade orders-api "$APP_CHART" --namespace "$APP_NS" --reuse-values \
    --set-string ingress.inboundCidrs="$CIDR" --wait --timeout 5m >/dev/null
  echo "    OK: orders-api release updated (same image, other values kept)"
  echo "    Note: the next Jenkins deploy to $APP_NS uses values-prod.yaml again."
  echo "          Until the pipeline reads the IP from a Jenkins variable, re-run this script after deploys."
fi

# ------------------------------------------------------------------- 6. summary
say "Done. Everything now allows $CIDR"
echo "    EKS endpoint: $(aws eks describe-cluster --name "$CLUSTER" --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text)"
kubectl get ingress -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,ALLOWED:.metadata.annotations.alb\\.ingress\\.kubernetes\\.io/inbound-cidrs --no-headers | sed 's/^/    /'
echo "    tfplan and plan.txt are local working files: never commit them."
echo "    Reminder: Terraform changes go through a PR and are applied from main."
