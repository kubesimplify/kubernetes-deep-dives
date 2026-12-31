#!/bin/sh
# Graceful shutdown demo: a rollout that loses requests, and the preStop hook that stops it.
# You need docker, kind and kubectl. It takes about five minutes.
# The numbers differ from run to run: it is a race. Without the hook some requests are refused; with it, none should be.
# Clean up at the end with: kind delete cluster --name shutdown-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name shutdown-demo >/dev/null 2>&1 || true

cat <<YAML | kind create cluster --name shutdown-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl create namespace gs
until kubectl -n gs get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it
kubectl -n gs apply -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 4
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers:
      - name: web
        image: nginx:1.28
        readinessProbe: {httpGet: {path: /, port: 80}, periodSeconds: 1}
---
apiVersion: v1
kind: Service
metadata: {name: web}
spec: {selector: {app: web}, ports: [{port: 80}]}
---
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  nodeName: shutdown-demo-worker
  terminationGracePeriodSeconds: 1
  containers: [{name: c, image: busybox:1.37.0, command: [sleep, "99999"]}]
YAML
kubectl -n gs rollout status deployment web --timeout=300s
kubectl -n gs wait --for=condition=Ready pod/client --timeout=300s

settle() { kubectl -n gs rollout status deployment web --timeout=300s >/dev/null; while [ "$(kubectl -n gs get pods -l app=web --no-headers | wc -l | tr -d ' ')" != "4" ]; do sleep 1; done; sleep 3; }
# The client sends requests to the Service one after the other for $1 seconds; after 5 seconds the Deployment is restarted.
run() {
  settle
  ( sleep 5; kubectl -n gs rollout restart deployment web >/dev/null; kubectl -n gs rollout status deployment web --timeout=300s >/dev/null ) &
  kubectl -n gs exec client -- sh -c 'end=$(( $(date +%s) + '$1' )); n=0; ref=0; slow=0; while [ $(date +%s) -lt $end ]; do n=$((n+1)); e=$(wget -T 2 -O /dev/null http://web/ 2>&1) || { case "$e" in *refused*) ref=$((ref+1));; *) slow=$((slow+1));; esac; }; usleep 2000; done; echo "  requests: $n   connection refused: $ref   timed out: $slow"'
  wait
}

echo; echo "== 1. The Deployment as most people write it (no preStop hook): rollout restart while the client is sending"
run 30

echo; echo "== 2. The same Deployment with a preStop hook that waits 5 seconds before the container gets its signal"
kubectl -n gs patch deployment web --type=strategic -p '{"spec":{"template":{"spec":{"containers":[{"name":"web","lifecycle":{"preStop":{"exec":{"command":["sleep","5"]}}}}]}}}}'
run 45

echo; echo "Why: when a Pod is deleted, its container is told to stop and the Pod is taken out of the Service AT THE SAME TIME."
echo "The hook keeps the container serving until every node has stopped sending to it."
echo "Done. Clean up with: kind delete cluster --name shutdown-demo"
