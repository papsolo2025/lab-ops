#!/usr/bin/env bash
# lab-ready.sh - one command each morning: sync the repos, start the lab, fix your IP,
# wait until everything is healthy, and print the URLs. Run from your laptop.
#
#   ./cost/lab-ready.sh            # full morning routine
#   ./cost/lab-ready.sh --no-start # lab already running: skip starting, still check everything
#
# Settings (environment variables):
#   LAB_ROOT     default: ~/devops-lab/devops-lab-starter-kit
#   AWS_REGION   default: us-west-2
#   CLUSTER_NAME default: devops-lab
set -euo pipefail

main() {
  local here start=true
  here="$(cd "$(dirname "$0")" && pwd)"
  for arg in "$@"; do
    case "$arg" in
      --no-start) start=false ;;
      -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
      *) echo "unknown option: $arg"; exit 1 ;;
    esac
  done

  LAB_ROOT="${LAB_ROOT:-$HOME/devops-lab/devops-lab-starter-kit}"
  REGION="${AWS_REGION:-us-west-2}"
  CLUSTER="${CLUSTER_NAME:-devops-lab}"
  export LAB_ROOT AWS_REGION="$REGION" CLUSTER_NAME="$CLUSTER"
  problems=0

  # ------------------------------------------------------------ 1. tools + AWS login
  say "1/6 Tools and AWS login"
  for cmd in git aws kubectl helm terraform curl jq; do
    command -v "$cmd" >/dev/null || stop "$cmd is not installed"
  done
  aws sts get-caller-identity --query Account --output text >/dev/null 2>&1 \
    || stop "AWS login missing or expired. Log in again (aws configure / aws sso login), then re-run."
  ok "tools present, AWS login valid"

  # ------------------------------------------------------------ 2. sync every repo
  say "2/6 Sync every repo with GitHub (main, fast-forward only)"
  for repo in "$LAB_ROOT"/lab-*/; do
    [[ -d "$repo/.git" ]] || continue
    name=$(basename "$repo")
    if [[ -n "$(git -C "$repo" status --porcelain)" ]]; then
      warn "$name: has uncommitted changes - left alone (run: git -C $repo status)"; continue
    fi
    branch=$(git -C "$repo" rev-parse --abbrev-ref HEAD)
    if [[ "$branch" != "main" ]]; then
      git -C "$repo" switch --quiet main || { warn "$name: could not switch from $branch to main"; continue; }
    fi
    if out=$(git -C "$repo" pull --ff-only --quiet 2>&1); then
      ahead=$(git -C "$repo" rev-list --count origin/main..HEAD)
      if [[ "$ahead" -gt 0 ]]; then warn "$name: $ahead commit(s) not pushed yet (git push)"
      else ok "$name: on main, same as GitHub"; fi
    else
      warn "$name: pull failed - ${out%%$'\n'*}"
    fi
  done

  # ------------------------------------------------------------ 3. start + IP check
  if [[ "$start" == true ]]; then
    say "3/6 Start the lab (and fix your home IP if it changed)"
    "$here/lab-start.sh"
  else
    say "3/6 Skipping start (--no-start); checking your home IP only"
    my_ip=$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]' || true)
    allowed=$(sed -nE 's/^my_ip_cidr *= *"([^"]+)\/32".*/\1/p' \
      "$LAB_ROOT/lab-terraform/envs/lab/personal.auto.tfvars" 2>/dev/null || true)
    if [[ -n "$my_ip" && "$my_ip" != "$allowed" ]]; then
      echo "    Your IP changed: lab allows ${allowed:-<not set>}, you are now $my_ip"
      "$here/update-my-ip.sh" "$my_ip" || warn "update-my-ip.sh stopped - read its message above"
    else
      ok "home IP ${my_ip:-unknown} matches the lab allow-list"
    fi
  fi

  # ------------------------------------------------------------ 4. Kubernetes ready
  say "4/6 Kubernetes: nodes and key workloads"
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null
  for _ in $(seq 1 60); do            # up to 10 minutes for the nodes to register
    [[ $(kubectl get nodes --no-headers 2>/dev/null | wc -l) -ge 2 ]] && break
    sleep 10
  done
  if kubectl wait --for=condition=Ready nodes --all --timeout=10m >/dev/null 2>&1; then
    ok "$(kubectl get nodes --no-headers | wc -l) node(s) Ready"
  else
    warn "nodes not Ready after 10 minutes (kubectl get nodes)"
  fi
  for target in "monitoring deploy/monitoring-grafana" "prod deploy/orders-api"; do
    read -r ns obj <<<"$target"
    if kubectl -n "$ns" rollout status "$obj" --timeout=5m >/dev/null 2>&1; then ok "$ns/$obj running"
    else warn "$ns/$obj not ready (kubectl -n $ns get pods)"; fi
  done
  bad=$(kubectl get pods -A --no-headers 2>/dev/null | grep -vE 'Running|Completed' || true)
  if [[ -z "$bad" ]]; then ok "all pods Running/Completed"
  else warn "pods not healthy:"; while IFS= read -r line; do echo "      $line"; done <<<"$bad"; fi

  # ------------------------------------------------------------ 5. tool servers answer
  say "5/6 Tool servers answer from your laptop"
  jenkins_ip=$(server_ip jenkins)
  tools_ip=$(server_ip tools)
  check_url "Jenkins"   "http://$jenkins_ip:8080/login"
  check_url "Nexus"     "http://$tools_ip:8081/service/rest/v1/status"
  check_url "SonarQube" "http://$tools_ip:9000/api/system/status"

  # ------------------------------------------------------------ 6. summary
  say "6/6 Your URLs for today"
  alb=$(kubectl -n monitoring get ingress -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
  echo "    Jenkins:   http://$jenkins_ip:8080"
  echo "    Nexus:     http://$tools_ip:8081"
  echo "    SonarQube: http://$tools_ip:9000"
  [[ -n "$alb" ]] && echo "    Grafana:   http://$alb/grafana" && echo "    App:       http://$alb/"
  echo
  if [[ "$problems" -eq 0 ]]; then echo "READY - start working."
  else echo "$problems warning(s) above - fix those first, or re-run in a few minutes."; fi
}

say()  { printf '\n==> %s\n' "$*"; }
ok()   { echo "    OK    $*"; }
warn() { echo "    WARN  $*"; problems=$((problems + 1)); }
stop() { printf '\nSTOP: %s\n' "$*" >&2; exit 1; }

server_ip() {   # public IP of the running lab server whose Name tag contains $1
  aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Project,Values=devops-lab" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[?Tags[?Key=='Name' && contains(Value, '$1')]].PublicIpAddress | [] | [0]" \
    --output text
}

check_url() {   # tools can take a few minutes after boot: retry for up to 5 minutes
  local name=$1 url=$2
  for _ in $(seq 1 30); do
    if curl -fsS --max-time 5 -o /dev/null "$url"; then ok "$name answers"; return; fi
    sleep 10
  done
  warn "$name not answering at $url (server still booting, or your IP isn't allowed yet)"
}

# Wrapped in main so Bash reads the whole file before running it:
# step 2 may pull a newer version of this very script.
main "$@"
