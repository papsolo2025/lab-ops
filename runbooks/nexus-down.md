# Runbook: Nexus down

**Alert:** blackbox probe of Nexus (tools server, port 8081) is failing. Defined in lab-platform/alerts/tools-rules.yaml.

**Impact:** every pipeline fails at the unit-test stage, because pip downloads packages through the Nexus PyPI proxy. Helm charts and artifacts in Nexus are unavailable. Production is NOT affected (running pods already have their images).

**Typical symptom in Jenkins:** pip fails with `Connection refused` to 10.20.0.43:8081.
- `Connection refused` = the server is reachable but nothing listens on 8081 -> the service is down. Go to "Diagnose".
- A timeout instead = network (security group, server stopped). Check the tools server and its SG first.

## Diagnose
```bash
# Is the tools server running? (the nightly stop also stops it)
aws ec2 describe-instances --filters Name=tag:Name,Values=devops-lab-tools --query 'Reservations[].Instances[].State.Name' --output text

ssh ubuntu@<tools-ip>
docker ps -a --filter name=nexus --format '{{.Names}}  {{.Status}}'
#   Exited (143) = stopped by SIGTERM (someone or something stopped it), not a crash
#   Exited (137) = killed, often out of memory: check `dmesg -T | grep -i oom`
#   Restarting / "Up 5 seconds" = crash-looping: read the logs
docker logs --tail 100 nexus
df -h /            # Nexus refuses to start when the disk is nearly full
free -m
```

## Fix
- Container stopped: `docker start nexus` (reuses the same container and data volume; nothing is lost). Nexus takes 2-3 minutes to start.
- Disk full: run the Nexus cleanup task or `docker system prune` (not volumes), then start it.
- Out of memory: the tools server also runs SonarQube; check both containers' memory before resizing.
- Configuration drift: re-run Ansible `site.yml --limit role_tools` to restore the known-good setup.

## Verify
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://<tools-ip>:8081/service/rest/v1/status          # expect 200
curl -s -o /dev/null -w '%{http_code}\n' http://<tools-ip>:8081/service/rest/v1/status/writable # expect 200
```
Then re-run the failed pipeline, confirm it passes the unit-test stage, and that the alert has resolved.

## Afterwards
- Find out WHY it stopped (Exited 143 means something stopped it).
- While you're on the box, check SonarQube too (`docker ps` uptime). One outage can hide another: on Dec 10, SonarQube had been crash-looping for 12 hours.
- Write a short postmortem if builds were blocked; improve this runbook if anything was missing.
- History: lab-ops/postmortems/2026-12-10-ci-pipeline-outage.md
