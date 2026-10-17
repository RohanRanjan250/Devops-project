#!/usr/bin/env bash
# Bring a Kubernetes cluster (kind locally, or EKS) to the full ClinicFlow demo state:
#   ingress-nginx, metrics-server (for the HPA), kube-prometheus-stack, Argo CD,
#   and the ClinicFlow Argo CD Application (which deploys the Helm chart from GitHub).
# Safe to re-run.  Usage: scripts/cluster-up.sh
set -euo pipefail
cd "$(dirname "$0")/.."

INGRESS_NGINX=controller-v1.15.1
METRICS_SERVER=v0.9.1
KPS_CHART=92.11.0
ARGOCD=v3.6.1

step() { printf '\n==> %s\n' "$*"; }

step "ingress-nginx ($INGRESS_NGINX)"
if kubectl get nodes -l ingress-ready=true -o name | grep -q .; then
  provider=kind      # hostPort-based controller for kind
else
  provider=aws       # LoadBalancer Service on EKS
fi
kubectl apply -f "https://raw.githubusercontent.com/kubernetes/ingress-nginx/$INGRESS_NGINX/deploy/static/provider/$provider/deploy.yaml" >/dev/null
kubectl -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=300s

step "metrics-server ($METRICS_SERVER)"
kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/$METRICS_SERVER/components.yaml" >/dev/null
if [ "$provider" = kind ]; then   # kind kubelets use self-signed certs
  kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls ||
    kubectl -n kube-system patch deploy metrics-server --type=json \
      -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi
kubectl -n kube-system rollout status deploy/metrics-server --timeout=180s

step "kube-prometheus-stack ($KPS_CHART)"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update prometheus-community >/dev/null
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version "$KPS_CHART" -n monitoring --create-namespace \
  -f monitoring/kube-prometheus-stack-values.yaml --wait --timeout 10m >/dev/null

step "Argo CD ($ARGOCD)"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -n argocd --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD/manifests/install.yaml" >/dev/null
# check Git every 30s instead of the default 3 minutes, so a release shows up quickly in a demo
kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"timeout.reconciliation":"30s"}}' >/dev/null
kubectl -n argocd rollout restart statefulset/argocd-application-controller >/dev/null
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

step "ClinicFlow (Argo CD Application -> helm/clinicflow on GitHub)"
kubectl apply -f k8s/namespace.yaml >/dev/null
# a release installed by hand with `helm install` would fight Argo CD over the same objects
if helm status clinicflow -n clinicflow >/dev/null 2>&1; then
  echo "removing the manually installed helm release so Argo CD can own the app"
  helm uninstall clinicflow -n clinicflow
fi
kubectl apply -f gitops/argocd-application.yaml
until [ "$(kubectl -n argocd get application clinicflow -o jsonpath='{.status.health.status}' 2>/dev/null)" = Healthy ]; do sleep 5; done
kubectl -n clinicflow get pods

cat <<EOF

Done.
  App:        kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 8089:80
              then http://clinicflow.local:8089  (add "127.0.0.1 clinicflow.local" to /etc/hosts)
  Argo CD:    kubectl -n argocd port-forward svc/argocd-server 8443:443   -> https://localhost:8443
              user admin, password:
              kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
  Grafana:    kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3001:80  (admin / clinicflow-admin)
  Prometheus: kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
EOF
