# Postmortem: CI/CD pipeline outage that masked a 12-hour SonarQube outage

- **Date:** 2026-12-10
- **Author:** Solomon Atta
- **Status:** Resolved
- **Severity:** SEV-3 (internal tooling; no customer impact)
- **Format:** Blameless

## Summary

At 20:21, the Nexus container on the tools server stopped. Every pipeline build then failed at the unit-test stage, because pip could not download packages through Nexus's PyPI proxy. While restoring Nexus, we found a second, older outage: SonarQube had been crash-looping since about 09:00 (1,792 restarts). Its database password no longer matched the one stored in its Postgres database. After both were fixed, the first pipeline re-run failed at the dev deploy because of Helm field-ownership conflicts left by earlier manual `kubectl` changes. All three issues were resolved by 21:21, verified by a green pipeline run through dev, staging and prod.

## Impact

| Area | Impact | Duration |
| --- | --- | --- |
| CI/CD (all builds) | Blocked at unit tests; no deployments possible | 20:21 – 21:21 (about 60 min) |
| SonarQube | Unavailable; any build would have failed the quality gate | ~09:00 – 21:05 (about 12 h), undetected |
| Dev deployments | Helm upgrade rejected (field-ownership conflict) | 21:12 – 21:17 |
| Customers / prod | **None.** Prod kept serving the previous release throughout | — |

## Timeline (local time, UTC-7)

| Time | Event |
| --- | --- |
| ~09:00 | Week 1 checkpoint: `site.yml` run with `SONAR_DB_PASSWORD`. The value differed from the Day 3 value. Ansible updated the Compose file (`changed=2` on tools) and recreated the SonarQube and Postgres containers |
| ~09:00 → | SonarQube fails database login on every start, exits, and Docker restarts it (about every 24 s). **No alert fires** |
| 20:21 | Nexus container stopped (`docker stop`, exit code 143) |
| 20:29 | Pipeline run fails at **Unit tests**: `Connection refused` to `10.20.0.43:8081` |
| ~20:25 | Investigation starts in Kubernetes (nodes, pods, staging). Cluster healthy, ruled out |
| 20:33 | Console output read: pip cannot reach Nexus on port 8081. "Connection refused" points to the service, not the network |
| 20:34 | `docker ps -a` on tools: **nexus Exited (143)**. SonarQube shows "Up 3 seconds", noted as an anomaly |
| 20:36 | `docker start nexus` |
| 20:37 | SonarQube confirmed crash-looping: "Up 35 seconds" three minutes later |
| 20:52 | `docker inspect`: **1,792 restarts**, exit 0, not OOM |
| 20:54 | SonarQube logs: `password authentication failed for user "sonar"` |
| 20:55 | Nexus health endpoint returns **200**. **Nexus restored** |
| 20:59 | Postgres `sonar` user password set to match the configured value (`\password`, inside the container) |
| 21:05 | SonarQube `/api/system/status` returns **UP**. **SonarQube restored** |
| 21:12 | Pipeline re-run: unit tests and quality gate pass. **Deploy: dev fails**: server-side apply conflict with field manager `kubectl` on the container image. Helm rolls back automatically |
| 21:14 | `managedFields` show `kubectl` owning the image and memory fields (left by earlier manual drill changes and `rollout undo`) |
| 21:15 | Helm manifest re-applied server-side as `helm` with `--force-conflicts`: ownership **shared**, not transferred (values identical) |
| 21:17 | `kubectl` managed-fields entry removed with a guarded JSON patch (`test` + `remove`) |
| 21:18 – 21:21 | Pipeline **green**: dev → staging → (approved) → prod, release `4e71159-5`. **All services restored** |

## Root causes

1. **Nexus stopped, with nothing to restart it or raise an alert.** A deliberate `docker stop` (exit 143 = SIGTERM) left the container down. The Compose restart policy does not restart a container that was stopped on purpose.
2. **SonarQube's database password drifted from what the database had stored.** One variable, `SONAR_DB_PASSWORD`, feeds both `POSTGRES_PASSWORD` (database) and `SONAR_JDBC_PASSWORD` (application). The official Postgres image uses `POSTGRES_PASSWORD` **only when it first initialises its data volume**. When the morning's run supplied a different value, the application side changed but the database user did not.
3. **Out-of-band changes left field-ownership residue.** Manual `kubectl` edits in earlier drills made `kubectl` a field manager of the Deployment. `rollout undo` restored the values but not the ownership. Helm 4 uses server-side apply and refused to overwrite fields owned by another manager.

## Detection

- **Nexus** was detected only because a build failed: in effect, reported by a user. No alert fired.
- **SonarQube** was found **by chance**, while investigating Nexus, about 12 hours after it broke. It would have stayed hidden until the next build reached the quality gate.
- **Why no alerts:** Prometheus monitors the tools server's **host** (node_exporter), not the **services** on it. There are no health probes for Nexus or SonarQube, and nothing watches Docker restart counts. Docker's restart policy kept "fixing" SonarQube, so it never looked down from the outside.

## What went well

- **The pipeline failed fast.** It stopped at the first broken stage; nothing untested was built or deployed.
- **Safety nets worked.** `helm --rollback-on-failure` restored dev automatically after the conflict. Prod was never affected.
- **Reading the error type found the layer.** "Connection refused" (service), not a timeout (network) or 401/403 (identity), pointed straight at the Nexus port.
- **An anomaly outside the incident was noticed and followed up** ("Up 3 seconds"), which uncovered the 12-hour SonarQube outage.
- **Evidence before action** at each step: `docker inspect`, logs, `managedFields`, and a guarded JSON patch.
- **Nexus data survived:** `docker start` reused the existing container and volume.
- **Every fix was verified end to end** with a full pipeline run.

## What didn't go well

- **No monitoring of the CI toolchain's services.** Two outages; zero alerts.
- **A 12-hour silent outage**, hidden by Docker's restart policy and by the fact that no builds ran.
- **Time spent in the wrong layer first** (Kubernetes) despite a symptom that pointed at CI.
- **No single source of truth for the SonarQube database password.** The value used in the morning did not match Day 3.
- **The first `--force-conflicts` fix did not work** as expected (shared ownership instead of transfer) and needed a second step.

## Action items

| # | Action | Type | Owner | Due |
| --- | --- | --- | --- | --- |
| 1 | Add Prometheus **blackbox probes** for Nexus (`/service/rest/v1/status`) and SonarQube (`/api/system/status`), with alerts | Detect | Solomon | 2026-12-11 |
| 2 | Extend `daily-health-check` to report **Docker container status and restart counts** on the tools server | Detect | Solomon | 2026-12-11 |
| 3 | Store `SONAR_DB_PASSWORD` in **one place** (Secrets Manager or Ansible Vault) and document that changing it requires `ALTER USER` in Postgres; consider an Ansible task that syncs it | Prevent | Solomon | 2026-12-12 |
| 4 | Update `runbooks/` for **Nexus down** and **SonarQube DB auth failure**, including the checks used tonight | Respond | Solomon | 2026-12-11 |
| 5 | Add a runbook for **Helm server-side-apply conflicts** (inspect `managedFields`, remove the foreign manager entry) | Respond | Solomon | 2026-12-11 |
| 6 | Reduce out-of-band changes: read-only human access to shared namespaces; evaluate **Argo CD self-heal** (Phase 2) | Prevent | Solomon | 2026-12-31 |
| 7 | Fix `trivy config` so it actually scans the Helm chart (`--helm-set`); it currently skips the chart | Prevent | Solomon | 2026-12-12 |

## Lessons learned

- **Changing a secret in configuration does not change it in a system that already stored it.** Rotation must update every side.
- **Undoing a manual change restores the value, not the ownership.** With server-side apply, out-of-band edits can block later automated deploys.
- **A restart policy can hide a failure.** A service that is "up" most of the time can still be down for users.
- **Monitor services, not just hosts.** A healthy server can run broken applications.
- **One failure can mask another.** Verify the whole path after a fix, not just the part that broke.

## Appendix: earlier drills today (dev namespace)

| Drill | Symptom | Root cause | Fix |
| --- | --- | --- | --- |
| Crash loop | Rollout stuck | Out-of-band container `command` override → exit 1 | `kubectl rollout undo`; verified with `kubectl diff` against Helm |
| OOM | Pod keeps restarting | Memory limit changed to 20Mi (Git: 256Mi) → OOMKilled, exit 137 | `rollout undo`; verified with `kubectl diff` |
| Bad image | Deployment never finishes | Image changed to a non-existent tag in another registry → ErrImagePull / ImagePullBackOff | `rollout undo` |

In all three, `maxUnavailable: 0` kept the old pod serving, so dev stayed available.
