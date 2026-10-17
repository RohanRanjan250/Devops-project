# ClinicFlow — Clinic Appointment Desk

**Rohan Ranjan · 24BCS10428 · DevOps Final Capstone Project**

ClinicFlow is the front-desk system of a small multi-specialty clinic. Receptionists book patients
with a doctor for a time slot, check them in when they arrive, mark the visit completed, or cancel
it. A doctor can never be double-booked: the database enforces one appointment per doctor per
slot, and the API answers `409 Conflict`. The dashboard shows the day's schedule, live counts per
status, and each doctor's load.

On top of the application sits the full DevOps chain from the course: tests → Docker → GitHub
Actions CI/CD with a Trivy security gate → images in GHCR → GitOps release with Argo CD →
Terraform for AWS (VPC + EKS) → Kubernetes via Helm (Ingress, HPA, probes, PVC) → Prometheus +
Grafana with HTTP and business metrics.

| | |
|---|---|
| Repository | https://github.com/RohanRanjan250/Devops-project |
| Green pipeline run | https://github.com/RohanRanjan250/Devops-project/actions/runs/46066427242 |
| Presentation | [slides (.pptx)](Presentation%20and%20Video/ClinicFlow-presentation.pptx) · [video walkthrough (.mov)](Presentation%20and%20Video/ClinicFlow-presentation-video.mov) |
| Images (GHCR) | `ghcr.io/rohanranjan250/clinicflow-backend`, `ghcr.io/rohanranjan250/clinicflow-frontend` (tag = commit SHA) |

![ClinicFlow dashboard](docs/screenshots/03-app-dashboard.png)

---

## Architecture

```text
 Developer ── git push ──> GitHub (RohanRanjan250/Devops-project)
                               │
                               ▼  GitHub Actions  (.github/workflows/ci-cd.yml)
                ┌──────────────┴───────────────────────────────────────────┐
                │ test:    pytest (17 tests, SQLite) + npm ci && vite build │
                │ build:   docker build backend + frontend                  │
                │ scan:    Trivy  HIGH/CRITICAL (fixable) -> fail            │
                │ push:    ghcr.io/rohanranjan250/clinicflow-*:<commit sha> │
                │ release: commit <sha> into helm/.../values-release.yaml   │
                └──────────────┬───────────────────────────────────────────┘
                               ▼  (Git is the source of truth)
   Argo CD (in the cluster) polls the repo ──> renders helm/clinicflow ──> syncs the cluster
                               │
   Terraform ──> AWS: VPC (2 public + 2 private subnets, NAT) + EKS (managed node group)
                               │   (or a local kind cluster)
                               ▼  Helm chart helm/clinicflow
        Ingress (nginx)  clinicflow.local
          ├── /      ──> frontend  Service ──> React build on nginx-unprivileged (x2)
          └── /api   ──> backend   Service ──> FastAPI (x2..6, HPA on CPU)
                                                   │
                                                   ▼
                                     postgres StatefulSet + PVC (Alembic migrations)
        ServiceMonitor ──> Prometheus ──> Grafana dashboard (ConfigMap, auto-loaded)
```

## Repository layout

```text
backend/            FastAPI app, SQLAlchemy models, Alembic migrations, pytest suite
frontend/           React + Vite single-page app, nginx config, multi-stage Dockerfile
docker-compose.yml  postgres + backend + frontend, with healthchecks
.github/workflows/  CI/CD pipeline
terraform/          AWS VPC + EKS (terraform-aws-modules)
k8s/                namespace
helm/clinicflow/    chart: deployments, services, ingress, HPA, StatefulSet, ServiceMonitor, dashboard
gitops/             Argo CD Application (deploys the chart from this repo)
monitoring/         kube-prometheus-stack values
scripts/            cluster bootstrap, load test, demo data seeding
troubleshooting/    deliberately broken manifests (lab)
Presentation and Video/  presentation deck and video
docs/screenshots/   evidence for every module below
```

---

## M1 — Application (FastAPI + PostgreSQL + React)

| Method | Endpoint | Purpose |
|---|---|---|
| GET | `/health` | liveness (process is up) |
| GET | `/ready` | readiness (database reachable) |
| GET | `/metrics` | Prometheus metrics |
| GET | `/api/version` | commit SHA of the running build (shown in the UI header) |
| GET / POST | `/api/doctors` | list / add doctors |
| GET | `/api/appointments?status_filter=` | schedule, optionally filtered |
| GET | `/api/appointments/{id}` | one appointment |
| POST | `/api/appointments` | book. `409` if the doctor's slot is taken, `404` for an unknown doctor |
| PUT | `/api/appointments/{id}` | reschedule / change status (`BOOKED → CHECKED_IN → COMPLETED`, or `CANCELLED`) |
| DELETE | `/api/appointments/{id}` | remove |
| GET | `/api/appointments/stats` | counts per status + doctors on duty |

Schema is managed by **Alembic**: `0001` creates `doctors` and `appointments` (with the
`uq_doctor_slot` unique constraint), and `0002` seeds the four doctors. The container runs
`alembic upgrade head` before starting Uvicorn. Migrations take a PostgreSQL advisory lock, so
several replicas starting at once don't race (I hit that race on Kubernetes, see M8).

![Booking conflict](docs/screenshots/04-booking-conflict.png)

The booking form shows the API's `409` when a receptionist tries a slot that's already taken.

![Swagger](docs/screenshots/05-swagger.png)

## M2 — Testing

`backend/tests/` has **17 tests across the health, doctors, appointments and metrics endpoints**:
booking, double-booking rejection, same slot with a different doctor allowed, unknown doctor
404, phone validation, status transitions and filtering, invalid status 422, delete, stats, the
business metric, and the build version. `conftest.py` overrides `get_db` with an in-memory SQLite engine per test,
so tests never touch PostgreSQL.

```bash
cd backend && pip install -r requirements-dev.txt && pytest -v
```

![pytest](docs/screenshots/01-pytest.png)

## M3 — Git & GitHub

Public repo: **https://github.com/RohanRanjan250/Devops-project**. Commits are small and describe
the change. `.gitignore` excludes `.env`, `__pycache__`, `node_modules`, `.venv`, Terraform state
and `*.tfvars`.

![commit history](docs/screenshots/18-git-log.png)

## M4 — Docker

- `backend/Dockerfile`: `python:3.12-slim`, removes pip/setuptools after installing deps (less
  attack surface), runs as **uid 10001**
- `frontend/Dockerfile`: **multi-stage**. `node:22-alpine` builds, and the runtime is
  `nginxinc/nginx-unprivileged` (uid 101, port 8080) with `apk upgrade`
- `docker-compose.yml`: Postgres healthcheck → backend waits for `service_healthy` → frontend
  waits for a healthy backend

```bash
docker compose up --build       # http://localhost:3000  (API: http://localhost:8000/docs)
BASE=http://localhost:8000 scripts/seed-demo.sh
```

![compose](docs/screenshots/02-compose-api.png)

## M5 — CI/CD (GitHub Actions)

`.github/workflows/ci-cd.yml` runs on every push to `main` (and on PRs):
1. **test**: pytest fails the build on any failing test, then `npm ci && npm run build`
2. **build-scan-push**: builds both images, runs the Trivy gate on both, then pushes to
   **GHCR tagged with the commit SHA** (never `latest`). Images are published for amd64 (the
   EKS `t3` nodes) and arm64 (kind on an Apple-silicon Mac) with `docker buildx`.
3. **release** (GitOps, the way this project deploys): writes the commit SHA into
   `helm/clinicflow/values-release.yaml` and commits it as `Release <sha> [skip ci]`. Argo CD,
   running inside the cluster, sees the new commit and rolls the Deployments to the new images
   (see M8). CI never needs cluster credentials, and the cluster never needs to be reachable from
   GitHub, which is why this also works with a kind cluster on a laptop. Two safety checks: if
   `main` already has a newer commit, the older run doesn't release (so a slow run can't roll
   production back), and a re-run that changes nothing makes no commit. A push made with
   `GITHUB_TOKEN` doesn't start another workflow run, so there is no loop.
4. **deploy** (push-based alternative): `helm upgrade --install` with the SHA tags. It runs only
   when a `KUBE_CONFIG_DATA` secret is configured, and otherwise exits cleanly. Use either this
   or Argo CD on a given cluster, not both.

The first runs failed for real reasons, and I fixed them in the repo:
`aquasecurity/trivy-action@0.28.0` no longer exists (Trivy re-published its action tags with a
`v` prefix in 2026, so it's now pinned to the v0.36.0 commit SHA), and image references must be
lowercase (`RohanRanjan250` → `rohanranjan250`).

![actions run](docs/screenshots/07-github-actions-run.png)

![actions history](docs/screenshots/07b-github-actions-history.png)

![GHCR package](docs/screenshots/08-ghcr-backend.png)

## M6 — DevSecOps (Trivy)

The pipeline runs Trivy on **both** images with `severity: HIGH,CRITICAL`, `ignore-unfixed: true`,
`exit-code: 1`. Any HIGH or CRITICAL vulnerability that already has a fix fails the job, and
nothing gets pushed.

![trivy](docs/screenshots/06-trivy.png)

**What the scan says:** I pulled the exact images CI published and scanned them with the same
gate. Both pass with **0 fixable HIGH/CRITICAL**. The frontend has **no known vulnerabilities at
all** (Alpine packages upgraded at build time, only static files plus nginx). The backend still
lists 44 HIGH in Debian base packages, but none of them has a patched version yet, so there is
nothing to upgrade to. Those are exactly what `ignore-unfixed` skips, and they'll disappear on a
rebuild once Debian ships fixes. In TaskBoard, the same gate *failed* (old starlette, old nginx
base), so choosing current dependencies and base images was what made this pass.

## M7 — Terraform (AWS VPC + EKS)

`terraform/` builds everything in **ap-southeast-2 (Sydney)**:
- a VPC `10.30.0.0/16` across 2 AZs, with **2 public subnets** (tagged `kubernetes.io/role/elb`,
  NAT gateway) and **2 private subnets** (worker nodes, tagged `internal-elb`)
- an **EKS 1.35** cluster with a managed node group: 3 × `t3.medium` on Amazon Linux 2023,
  min 2 / max 4
- the EKS add-ons CoreDNS, kube-proxy, VPC CNI and the **EBS CSI driver**. The EBS CSI driver
  also creates the default gp3 StorageClass that the Postgres PVC needs, since EKS no longer
  ships a default StorageClass.

Variables live in `variables.tf`, and `terraform.tfvars.example` shows them. No credentials are in
the repo.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
terraform init && terraform plan -out=tfplan
terraform apply tfplan                                            # ~12 min
aws eks update-kubeconfig --region ap-southeast-2 --name clinicflow-eks
terraform destroy          # when done - NAT gateway + nodes cost money
```

`fmt` and `validate` pass. `plan` shows **59 to add**, `apply` added **59**, and `destroy`
removed all 59. The full run, with the app deployed on EKS, is under
[Running on AWS](#running-on-aws-eks-in-sydney) below.

![terraform plan](docs/screenshots/09-terraform-plan.png)

![terraform apply](docs/screenshots/19-terraform-apply-aws.png)

## M8 — Kubernetes + Helm

```bash
scripts/cluster-up.sh     # ingress-nginx, metrics-server, Prometheus/Grafana, Argo CD, then the app via Argo CD
```

The app is delivered by **Argo CD** (`gitops/argocd-application.yaml`). Argo CD watches `main`
and renders `helm/clinicflow` with `values.yaml` + `values-release.yaml` (the image SHA from CI).
It has `automated` sync with `prune` and `selfHeal`, so a `kubectl edit` on the cluster gets
reverted to what Git says. Rolling back is a Git change: put an older SHA in
`values-release.yaml` and commit. `cluster-up.sh` sets Argo CD to check Git every 30 seconds
(the default is 3 minutes) so a release shows up quickly during a demo.

Installing the chart by hand still works (without Argo CD):

```bash
kubectl apply -f k8s/namespace.yaml
helm upgrade --install clinicflow ./helm/clinicflow -n clinicflow -f helm/clinicflow/values-release.yaml   # images from GHCR
helm upgrade --install clinicflow ./helm/clinicflow -n clinicflow -f helm/clinicflow/values-dev.yaml       # local kind images
```

The chart (`helm/clinicflow`) contains:
- backend and frontend Deployments (2 replicas each, readiness and liveness probes, resource
  limits, `runAsNonRoot`)
- ClinicFlow's ClusterIP Services `backend:8000` and `frontend:80`
- an Ingress: `/` → frontend, `/api` → backend
- Postgres as a StatefulSet with a PVC, credentials in a Secret
- an HPA on the backend (2–6 replicas, 60% CPU). When the HPA is on, the backend Deployment
  leaves out `replicas`, so the HPA alone owns the replica count. Otherwise every Argo CD sync
  would reset it to 2 in the middle of a scale-up.
- a ServiceMonitor and the Grafana dashboard ConfigMap

The backend has an init container that waits for Postgres. When I first deployed, one backend pod
restarted: both replicas ran `alembic upgrade head` at the same moment and collided on
`alembic_version`. The advisory lock in `alembic/env.py` fixed it. Three fresh installs with 4
replicas each then had 0 restarts and ran the migrations once.

![k8s + helm](docs/screenshots/10-k8s-helm.png)

![ingress](docs/screenshots/11-ingress.png)

![app via ingress](docs/screenshots/12-app-via-ingress.png)

**HPA:** 3 in-cluster load generators plus a "receptionist bot" booking random slots took the
backend from 2 → 4 → 6 replicas within 15 seconds.

![hpa](docs/screenshots/13-hpa.png)

## M9 — Observability (Prometheus + Grafana)

```bash
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  -n monitoring --create-namespace -f monitoring/kube-prometheus-stack-values.yaml
```

- `/metrics` exposes HTTP metrics (`prometheus-fastapi-instrumentator`) **and a business
  counter** `clinicflow_appointments_total{event, specialty}`: booked, checked_in, completed,
  cancelled, rejected_double_booking.
- The chart's **ServiceMonitor** makes Prometheus scrape every backend pod. All 6 HPA replicas
  are `UP`.
- The **Grafana dashboard** ships inside the chart as a ConfigMap labelled `grafana_dashboard: "1"`.
  The Grafana sidecar loads it automatically, with no manual import. Panels: pods up, req/s,
  p95 latency, 5xx ratio, bookings in the last hour, HPA replicas, requests per endpoint,
  p50/p95/p99, appointment events per minute, bookings per specialty, CPU per pod, 4xx/5xx rate.

![monitoring cli](docs/screenshots/14-monitoring-cli.png)

![prometheus targets](docs/screenshots/15-prometheus-targets.png)

![grafana](docs/screenshots/16-grafana-dashboard.png)

## Troubleshooting labs

![troubleshooting](docs/screenshots/17-troubleshooting.png)

`troubleshooting/broken-image.yaml` gives `ImagePullBackOff`, and `describe` Events show the tag
was never published. `troubleshooting/broken-service.yaml` gives a Service with no endpoints: the
selector says `app=back-end` while the pods are `app=backend`, and the targetPort is 8080 where
the backend listens on 8000. Fixing both gives 6 endpoints and `/health` = UP.

## M10 — Live demo: commit → pipeline → deployment update

```text
edit code ── git push ──> Actions: test → build → Trivy → push :<sha> → release commit
                                                                          │
   browser header shows "build <sha>"  <── rolling update  <── Argo CD sees the commit (≤30 s)
```

1. Bring the cluster up with `scripts/cluster-up.sh` and open the app, Argo CD and the Actions tab.
2. Make a visible change (for example the subtitle in `frontend/src/main.jsx`), commit and push to `main`.
3. Actions runs `test` → `build-scan-push` → `release`. The release job pushes a
   `Release <sha> [skip ci]` commit that sets the new image SHA in `values-release.yaml`.
4. Argo CD goes `OutOfSync` → `Synced / Healthy`, and `kubectl -n clinicflow get pods -w` shows the
   rolling update (new pods Ready before the old ones stop).
5. Refresh the app: the **build** badge in the header now shows the new SHA, along with the change.

The badge comes from `/api/version`, which the chart sets from the image tag, so it always shows
which commit is serving the page. There is no manual `helm` or `kubectl` step anywhere in the loop.
The M5 screenshot shows a run of this loop, with the release job, and the EKS screenshots show
Argo CD deploying that release.

Extra GitOps behaviour that can be shown live:
- **Self-heal:** `kubectl -n clinicflow scale deploy frontend --replicas=5`. Argo CD puts it back to 2.
- **Rollback:** put an older SHA in `helm/clinicflow/values-release.yaml` and push. Argo CD rolls back.
- **HPA:** `URL=http://clinicflow.local:8089 scripts/load-test.sh 8 120`, then `kubectl get hpa -n clinicflow -w`.
- **Troubleshooting:** apply `troubleshooting/broken-service.yaml`, find the missing endpoints, fix it.

---

## Running on AWS (EKS in Sydney)

**Why Sydney.** My AWS account is part of an AWS Organizations setup whose service control
policy (SCP) denies EC2, EKS, KMS and CloudWatch Logs in every region except one. The first
attempts used `ap-south-1` (Mumbai), then `us-east-1`, `us-west-2` and `eu-west-1`. Every one
failed with `... with an explicit deny in a service control policy`, even with
`AdministratorAccess`, because an SCP deny overrides IAM. A read-only sweep of all 17 enabled
regions (`ec2 describe-vpcs`, `eks list-clusters`, `kms list-keys`, `logs describe-log-groups`)
showed that **ap-southeast-2 is the only region where all of them are allowed**, so that is now
the default region. Two more fixes came from running for real:
- EKS no longer offers 1.31, so the cluster is now 1.35.
- Amazon Linux 2 node images don't exist for EKS 1.33 and later, so the node group uses AL2023.

**1. Infrastructure.** `terraform apply` created the VPC, the subnets, the NAT gateway, the EKS
cluster and the node group (screenshot in M7). This is the result in the AWS Console:

![AWS console VPC](docs/screenshots/25-aws-console-vpc.png)

![AWS console subnets](docs/screenshots/26-aws-console-subnets.png)

![AWS console EKS](docs/screenshots/27-aws-console-eks.png)

![EKS worker nodes in EC2](docs/screenshots/28-aws-console-eks-nodes.png)

**2. Application.** `scripts/cluster-up.sh` is the same script I use on kind. It detects EKS and
installs the AWS flavour of ingress-nginx, which gets an AWS load balancer. It also installs
metrics-server, kube-prometheus-stack and Argo CD. Argo CD then pulled `helm/clinicflow` from
GitHub `main` and deployed the image SHA that the CI release job had just committed. Postgres
got its volume from EBS (`ebs-csi-default-sc`).

![EKS kubectl](docs/screenshots/20-eks-kubectl.png)

The app through the AWS load balancer. The header shows the running build:

![app on EKS](docs/screenshots/21-eks-app.png)

![Argo CD on EKS](docs/screenshots/22-eks-argocd.png)

![Prometheus targets on EKS](docs/screenshots/23-eks-prometheus-targets.png)

![Grafana on EKS](docs/screenshots/24-eks-grafana.png)

**3. Teardown.** First I deleted what Kubernetes had created in AWS outside Terraform: the
Argo CD app, the Postgres PVC (which deletes its EBS volume) and the ingress Service (which
deletes the load balancer). Left in place, they would block deleting the VPC and keep costing
money. Then `terraform destroy` removed all 59 resources, and a final check found nothing
billable left in the region.

![terraform destroy](docs/screenshots/29-terraform-destroy.png)

The whole run (about an hour with the cluster up) cost under US$1: EKS control plane, 3 small
nodes, NAT gateway and the load balancer.
