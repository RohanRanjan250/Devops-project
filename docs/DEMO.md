# ClinicFlow — live demo script

About 12 minutes. The pipeline from push to new pods takes roughly 3 minutes, so start the
change (step 3) early and show the other parts while it runs.

## Before the session (15 min ahead)

```bash
open -a Docker                       # kind runs inside Docker Desktop
kubectl config use-context kind-devops-heros
scripts/cluster-up.sh                # idempotent: ingress, metrics-server, Prometheus/Grafana, Argo CD, app

# one terminal per port-forward (leave them running)
kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 8089:80
kubectl -n argocd port-forward svc/argocd-server 8443:443
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3001:80
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090

BASE=http://localhost:8089 HOST_HEADER=clinicflow.local scripts/seed-demo.sh "$(date +%F)"
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
git pull                             # CI pushes "Release <sha>" commits to main
```

`/etc/hosts` needs `127.0.0.1 clinicflow.local`. Browser tabs to have open:
- the app: http://clinicflow.local:8089
- Argo CD: https://localhost:8443
- GitHub Actions: https://github.com/RohanRanjan250/Devops-project/actions
- GHCR packages: https://github.com/RohanRanjan250?tab=packages
- Grafana: http://localhost:3001 (admin / clinicflow-admin)
- Prometheus targets: http://localhost:9090/targets

## The demo

| # | Show | What to say |
|---|---|---|
| 1 | App at `clinicflow.local:8089`: book a patient, then try the same doctor and slot again | The database's unique constraint blocks double-booking, and the API returns 409. Note the **build badge** in the header. |
| 2 | `/api/docs` is not exposed through the Ingress, so open Swagger with `kubectl -n clinicflow port-forward svc/backend 8000` → http://localhost:8000/docs | 4+ REST endpoints, plus health, ready and metrics. |
| 3 | **Make the change**: edit the subtitle in `frontend/src/main.jsx` ("Book, check in and close out…"), then `git commit -am "Reword appointments subtitle" && git push` | This is the start of the GitOps loop. |
| 4 | Actions tab: `test` job running pytest (17 tests) and the frontend build | Tests fail → pipeline stops → no image is built. |
| 5 | `build-scan-push` job: the Trivy steps | HIGH/CRITICAL with an available fix fails the build. Result: 0 fixable (see README M6). |
| 6 | GHCR packages page: new tag = commit SHA | No `latest` tag, so every running pod traces back to one commit. |
| 7 | `release` job → the new `Release <sha> [skip ci]` commit on GitHub | CI only writes to Git. It has no cluster credentials. |
| 8 | Argo CD UI: app goes `OutOfSync` → `Syncing` → `Synced / Healthy` | Argo CD pulls from Git (it checks every 30 s here). |
| 9 | `kubectl -n clinicflow get pods -w` | Rolling update: new pods become Ready before old ones stop. |
| 10 | Refresh the app: the badge shows the new short SHA, plus the new subtitle | **Deployment updated with no manual command.** |
| 11 | `kubectl get pods,svc,ingress -n clinicflow` and the Argo CD resource tree | 2+ replicas each, ClusterIP Services, `/` → frontend, `/api` → backend. `helm list` is empty here, and that's expected: Argo CD renders the chart itself (`helm template`) and applies the result, so no Helm release object exists. The manual `helm upgrade --install` path is in README M8 (screenshot 10). |
| 12 | HPA: `URL=http://clinicflow.local:8089 scripts/load-test.sh 8 120`, then `kubectl get hpa -n clinicflow -w` | CPU above 60% → 2 → 4 → 6 replicas. |
| 13 | Prometheus targets (backend pods `UP`), then the Grafana "ClinicFlow" dashboard | Request rate, p95 latency, errors, bookings per specialty. |
| 14 | `terraform/` code + the AWS screenshots (README "Running on AWS") | VPC with 2 public + 2 private subnets, EKS 1.35, managed node group, 59 resources. Why Sydney: the org SCP allows only ap-southeast-2. |
| 15 | Failure: `kubectl apply -f troubleshooting/broken-service.yaml`, then `kubectl get endpoints`, `get pods --show-labels`, fix it | No matching labels → no endpoints → no traffic. |

Extra GitOps points to show if there's time:
- **self-heal**: `kubectl -n clinicflow scale deploy frontend --replicas=5`. Argo CD puts it back to 2.
- **rollback**: put the previous SHA in `helm/clinicflow/values-release.yaml`, commit and push. Argo CD rolls back.

## Likely questions

- **Why GitOps instead of `helm upgrade` from CI?** The cluster pulls, so GitHub never needs a
  kubeconfig, and it works for a cluster that isn't reachable from the internet (my kind cluster).
  Git history is the deployment history, and a rollback is a revert.
- **Why SHA tags?** `latest` changes under you. A SHA always points at one build, from one commit.
- **Why `ignore-unfixed` in Trivy?** A gate that fails on CVEs with no patch would block every
  build without making anything safer. Fixable ones still fail it.
- **Why no `replicas` in the backend Deployment?** The HPA owns that number. If Git also set it,
  Argo CD would undo every scale-up.
- **Why the advisory lock in Alembic?** Two replicas starting at once both ran the migration and
  collided. The lock makes one wait for the other.
- **Postgres in Kubernetes vs RDS?** A StatefulSet with a PVC is fine for a demo. In production I'd
  use RDS (backups, Multi-AZ, patching handled by AWS).

## If something goes wrong

- Pipeline green but Argo CD still shows the old SHA: press **Refresh** in Argo CD, or run
  `kubectl -n argocd annotate application clinicflow argocd.argoproj.io/refresh=normal --overwrite`.
- New pods stuck in `ImagePullBackOff`: the GHCR package must be public (Package settings → visibility).
- `git push` rejected: CI pushed a release commit. Run `git pull --rebase` and push again.
