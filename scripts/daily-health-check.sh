#!/usr/bin/env bash
# DAILY: the "morning health check" - cluster, pods, alerts, servers, app golden signals.
source "$(dirname "$0")/lib.sh"
require kubectl jq aws
start_report daily-health-check
setup_kube

section "Kubernetes nodes"
kubectl get nodes -o wide | tee -a "$REPORT_FILE"
not_ready=$(kubectl get nodes --no-headers | awk '$2 != "Ready"' | wc -l)
if (( not_ready == 0 )); then ok "all nodes Ready"; else fail "$not_ready node(s) not Ready"; fi

section "Pods that are not Running/Completed"
bad_pods=$(kubectl get pods -A --no-headers | grep -Ev 'Running|Completed' || true)
if [[ -z "$bad_pods" ]]; then ok "no unhealthy pods"; else out "$bad_pods"; fail "unhealthy pods found"; fi

section "Pods with more than 5 restarts"
restarts=$(kubectl get pods -A -o json | jq -r '.items[]
  | {ns: .metadata.namespace, pod: .metadata.name, r: ([.status.containerStatuses[]?.restartCount] | add // 0)}
  | select(.r > 5) | "\(.ns)/\(.pod) restarts=\(.r)"')
if [[ -z "$restarts" ]]; then ok "no pods restarting repeatedly"; else out "$restarts"; warn "pods restarting"; fi

prom_connect || warn "Prometheus unreachable (port-forward failed): alert and metric checks have no data"

section "Firing alerts"
alerts=$(prom_query 'ALERTS{alertstate="firing", alertname!~"Watchdog|InfoInhibitor"}' \
  | jq -r '.data.result[].metric | "\(.severity // "-")\t\(.alertname)\t\(.namespace // .name // .instance // "")"' | sort -u)
if [[ -z "$alerts" ]]; then ok "no alerts firing"; else out "$alerts"; warn "$(echo "$alerts" | wc -l) alert(s) firing"; fi

section "EC2 servers (node_exporter)"
prom_query 'up{job="ec2-node-exporter"}' | jq -r '.data.result[] | "\(.metric.name)\tup=\(.value[1])"' | tee -a "$REPORT_FILE"
while IFS=$'\t' read -r name pct; do
  [[ -z "$name" ]] && continue
  if (( pct >= 85 )); then warn "$name disk ${pct}% full"; else ok "$name disk ${pct}%"; fi
done < <(prom_query '100 * (1 - node_filesystem_avail_bytes{job="ec2-node-exporter",mountpoint="/"} / node_filesystem_size_bytes{job="ec2-node-exporter",mountpoint="/"})' \
         | jq -r '.data.result[] | "\(.metric.name)\t\(.value[1] | tonumber | floor)"')

section "orders-api in prod (last hour)"
rps=$(prom_value 'sum(rate(http_requests_total{namespace="prod",route!~"/health.*"}[1h]))')
err=$(prom_value 'sum(rate(http_requests_total{namespace="prod",route!~"/health.*",status=~"5.."}[1h])) / sum(rate(http_requests_total{namespace="prod",route!~"/health.*"}[1h]))')
p95=$(prom_value 'histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{namespace="prod",route!~"/health.*"}[1h])))')
out "requests/sec: ${rps:-no data}   error ratio: ${err:-no data}   p95 seconds: ${p95:-no data}"
if [[ -z "$rps" ]]; then warn "no traffic data for prod orders-api"
elif awk -v e="${err:-0}" 'BEGIN{exit !(e > 0.01)}'; then warn "error ratio above 1%"
else ok "error ratio within target"; fi

section "Docker containers on lab servers (via SSM; postmortem 2026-12-10 action 2)"
region="${AWS_REGION:-us-west-2}"
fmt='{{.Name}} {{.State.Status}} restarts={{.RestartCount}} started={{.State.StartedAt}}'
for server in tools jenkins; do
  id=$(aws ec2 describe-instances --region "$region" \
        --filters "Name=tag:Name,Values=devops-lab-$server" "Name=instance-state-name,Values=running" \
        --query 'Reservations[0].Instances[0].InstanceId' --output text)
  if [[ -z "$id" || "$id" == "None" ]]; then warn "$server: not running, containers not checked"; continue; fi
  cmd_id=$(aws ssm send-command --region "$region" --instance-ids "$id" \
        --document-name AWS-RunShellScript --comment "daily-health-check docker status" \
        --parameters "$(jq -cn --arg f "$fmt" '{commands: ["docker ps -aq | xargs -r docker inspect --format \"" + $f + "\""]}')" \
        --query Command.CommandId --output text)
  aws ssm wait command-executed --region "$region" --command-id "$cmd_id" --instance-id "$id" || true
  result=$(aws ssm get-command-invocation --region "$region" --command-id "$cmd_id" --instance-id "$id" \
        --query StandardOutputContent --output text)
  if [[ -z "$result" ]]; then out "$server: no containers"; continue; fi
  while read -r name state restarts started; do
    n=${restarts#restarts=}
    if [[ "$state" != "running" ]]; then warn "$server ${name#/} is $state"
    elif (( n > 0 )); then warn "$server ${name#/} has restarted $n times (last start ${started#started=})"
    else ok "$server ${name#/} running, 0 restarts"; fi
  done <<< "$result"
done

section "Workloads in the default namespace (should be none)"
stray=$(kubectl get deploy,statefulset,daemonset,pods -n default --no-headers 2>/dev/null || true)
if [[ -n "$stray" ]]; then warn "workloads found in default (deployed without -n?)"; out "$stray"
else ok "default namespace has no workloads"; fi

section "orders-api image per environment"
images=$(kubectl get deploy -A -l app.kubernetes.io/name=orders-api \
          -o jsonpath='{range .items[*]}{.metadata.namespace}={.spec.template.spec.containers[0].image}{"\n"}{end}')
out "$images"
if (( $(awk -F: 'NF{print $NF}' <<< "$images" | sort -u | wc -l) > 1 )); then warn "orders-api versions differ between environments (normal mid-promotion)"
else ok "all environments run the same orders-api version"; fi

section "TLS certificates (hosts in CERT_HOSTS, if set)"
for host in ${CERT_HOSTS:-}; do
  end=$(echo | openssl s_client -connect "$host:443" -servername "$host" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
  if [[ -z "$end" ]]; then warn "$host: could not read certificate"; continue; fi
  days=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
  if (( days < 30 )); then warn "$host certificate expires in $days days"; else ok "$host certificate: $days days left"; fi
done

finish "Daily health check"
