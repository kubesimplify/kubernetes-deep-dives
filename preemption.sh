#!/bin/sh
# Preemption demo: on a full node, a Pod with a higher priority takes the place of a Pod with a lower one.
# You need docker, kind and kubectl. It takes about two minutes.
# Clean up at the end with: kind delete cluster --name preempt-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name preempt-demo >/dev/null 2>&1 || true

cat <<YAML | kind create cluster --name preempt-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s
N=preempt-demo-worker
CPUS=$(kubectl get node $N -o jsonpath='{.status.allocatable.cpu}'); CPU="$((CPUS * 400))m"          # each Pod requests 40% of the node
kubectl create namespace bank
until kubectl -n bank get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it
kubectl create priorityclass critical --value=1000000 --description="must run"

echo; echo "== 1. Two batch Pods (priority 0) fill the node: each requests 40% of its CPUs"
kubectl -n bank apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: batch}
spec:
  replicas: 2
  selector: {matchLabels: {app: batch}}
  template:
    metadata: {labels: {app: batch}}
    spec:
      terminationGracePeriodSeconds: 5
      containers: [{name: app, image: busybox:1.37.0, command: [sleep, "99999"], resources: {requests: {cpu: "$CPU"}}}]
YAML
kubectl -n bank rollout status deployment batch --timeout=300s
kubectl -n bank get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,CPU:.spec.containers[0].resources.requests.cpu,STATUS:.status.phase,NODE:.spec.nodeName
echo "CPU requested on $N: $(kubectl describe node $N | grep -A5 'Allocated resources' | grep cpu | awk '{print $2, $3}')"

echo; echo "== 2. A Pod with priorityClassName critical that needs the same 40%"
kubectl -n bank apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: payments}
spec:
  priorityClassName: critical
  terminationGracePeriodSeconds: 1
  containers: [{name: app, image: busybox:1.37.0, command: [sleep, "99999"], resources: {requests: {cpu: "$CPU"}}}]
YAML
sleep 1
echo "right after: payments is $(kubectl -n bank get pod payments -o jsonpath='{.status.phase}'), nominatedNodeName=$(kubectl -n bank get pod payments -o jsonpath='{.status.nominatedNodeName}')"
kubectl -n bank get pods
kubectl -n bank wait --for=condition=Ready pod/payments --timeout=300s
sleep 3

echo; echo "== 3. Who runs now"
kubectl -n bank get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority,STATUS:.status.phase,NODE:.spec.nodeName
echo; kubectl -n bank get events --sort-by=.lastTimestamp | grep -E "Preempted|Killing" | cut -c1-200 || true
echo; echo "The Deployment made a new batch Pod. It has no room, and it may not preempt anyone:"
P=$(kubectl -n bank get pods -l app=batch --field-selector=status.phase=Pending -o name | head -1)
[ -n "$P" ] && kubectl -n bank describe $P | grep FailedScheduling | tail -1 | cut -c1-260

echo; echo "Done. Clean up with: kind delete cluster --name preempt-demo"
