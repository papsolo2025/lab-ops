# Runbook: SonarQube down - database authentication

**Alert:** blackbox probe of SonarQube (tools server, port 9000) is failing. Defined in lab-platform/alerts/tools-rules.yaml.

**Impact:** pipelines fail at the quality-gate stage. Code already deployed is NOT affected.

**Why this one is sneaky:** SonarQube's container has a restart policy. When it can't log in to its database it stops itself cleanly (exit code 0), Docker restarts it, and it stops again. From outside it always looks "Up", just never for long. On Dec 10 it did this 1,792 times over 12 hours before anyone noticed.

## Diagnose
```bash
ssh ubuntu@<tools-ip>
docker ps --format '{{.Names}}  {{.Status}}'   # "Up 3 seconds" while everything else is "Up 5 hours" = crash loop
docker inspect -f 'restarts={{.RestartCount}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}' <sonarqube-container>
docker logs --tail 200 <sonarqube-container> 2>&1 | grep -iE 'password authentication failed|FATAL|ERROR' | tail -5
```
If the logs say `password authentication failed for user "sonar"`, this runbook applies. Anything else (Elasticsearch `vm.max_map_count`, disk, memory) is a different cause: read the logs.

## Root cause
One Ansible variable, `SONAR_DB_PASSWORD`, feeds two settings:
- `POSTGRES_PASSWORD` for the database container
- `SONAR_JDBC_PASSWORD` for SonarQube

The Postgres image only reads `POSTGRES_PASSWORD` the **first time** it initialises its data volume. After that the password lives inside the database. If the variable changes later (a different value typed at an Ansible run), SonarQube gets the new password but the database user keeps the old one.

## Fix
Set the database user's password to the value SonarQube now uses (the current `SONAR_DB_PASSWORD`). `\password` prompts for it, so it never appears in shell history, the process list or logs:
```bash
docker exec -it <sonarqube-db-container> psql -U sonar -d sonarqube
\password sonar
\q
docker restart <sonarqube-container>
```
Do NOT fix it by deleting the database volume: that wipes all SonarQube projects and history.

## Verify
```bash
# SonarQube takes 1-3 minutes to start; repeat until it says UP
curl -s http://<tools-ip>:9000/api/system/status                      # expect "status":"UP"
docker inspect -f 'restarts={{.RestartCount}}' <sonarqube-container>  # stays the same over several minutes
```
Then re-run the failed pipeline, confirm the quality gate runs, and that the alert has resolved.

## Afterwards
- Keep ONE source of truth for `SONAR_DB_PASSWORD` (Ansible Vault or Secrets Manager). Never type it fresh at each run.
- To rotate the password on purpose: change it in the database first (`\password`), then in the source of truth, then re-run Ansible.
- Lesson: changing a secret in configuration does not change it in a system that already stored it.
- History: lab-ops/postmortems/2026-12-10-ci-pipeline-outage.md
