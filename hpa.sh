#!/bin/sh
# HPA demo: why a HorizontalPodAutoscaler does not scale a Pod that has no CPU request.
# You need docker, kind and kubectl. It takes about five minutes.
# Clean up at the end with: kind delete cluster --name hpa-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name hpa-demo >/dev/null 2>&1 || true

kind create cluster --name hpa-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"}
kubectl wait --for=condition=Ready nodes --all --timeout=300s

# The HPA reads CPU usage from the metrics API; metrics-server provides it. (In kind it needs --kubelet-insecure-tls.)
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deployment metrics-server --type=json -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
kubectl -n kube-system rollout status deployment metrics-server --timeout=300s

echo; echo "== 1. An app that burns a full CPU, with NO CPU request, and an HPA with a target of 50%"
kubectl create namespace hpa
kubectl -n hpa apply -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      terminationGracePeriodSeconds: 1
      containers:
      - name: web
        image: busybox:1.37.0
        command: [sh, -c, "while :; do :; done"]
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: web}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  minReplicas: 1
  maxReplicas: 4
  metrics:
  - type: Resource
    resource: {name: cpu, target: {type: Utilization, averageUtilization: 50}}
YAML
kubectl -n hpa rollout status deployment web --timeout=300s
echo "waiting 100 seconds, so that the HPA has looked a few times ..."; sleep 100
kubectl -n hpa top pods || true
kubectl -n hpa get hpa web
kubectl -n hpa describe hpa web | grep -E "ScalingActive|missing request" | head -3 || true

echo; echo "== 2. The same app with a CPU request of 200m (and a limit of 400m, so that it uses exactly 400m)"
kubectl -n hpa set resources deployment web --requests=cpu=200m --limits=cpu=400m
kubectl -n hpa rollout status deployment web --timeout=300s
echo "waiting for the HPA (up to four minutes) ..."
i=0; until [ "$(kubectl -n hpa get deployment web -o jsonpath='{.status.readyReplicas}')" = "4" ] || [ $i -ge 80 ]; do sleep 3; i=$((i + 1)); done
sleep 20
kubectl -n hpa get hpa web
kubectl -n hpa top pods || true
kubectl -n hpa describe hpa web | grep "SuccessfulRescale" | tail -2 || true

echo; echo "The Pod uses 400m of a 200m request: 200%. Target 50%: ceil(1 x 200 / 50) = 4 Pods."
echo "Done. Clean up with: kind delete cluster --name hpa-demo"
