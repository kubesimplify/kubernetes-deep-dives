#!/bin/sh
# Scheduler demo: filter, score, bind. The scheduler logs every step for one Pod.
# You need docker, kind and kubectl. It takes about three minutes.
# Clean up at the end with: kind delete cluster --name sched-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name sched-demo >/dev/null 2>&1 || true

cat <<YAML | kind create cluster --name sched-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s

# Make the scheduler talk: --v=10. It is a static Pod, so the kubelet restarts it when its file changes.
docker exec sched-demo-control-plane sed -i 's#    - --leader-elect=true#    - --leader-elect=true\n    - --v=10#' /etc/kubernetes/manifests/kube-scheduler.yaml
echo "waiting for the scheduler to come back ..."
until kubectl -n kube-system get pod kube-scheduler-sched-demo-control-plane -o jsonpath='{.spec.containers[0].command}{" "}{.status.containerStatuses[0].ready}' 2>/dev/null | grep -q -- '--v=10.* true'; do sleep 3; done

# Fill the nodes differently: worker 90% requested, worker2 50%, worker3 empty.
CPUS=$(kubectl get node sched-demo-worker -o jsonpath='{.status.allocatable.cpu}')
kubectl create namespace sched
until kubectl -n sched get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it
for spec in "full:sched-demo-worker:$((CPUS * 900))m" "half:sched-demo-worker2:$((CPUS * 500))m"; do
  name=${spec%%:*}; rest=${spec#*:}; node=${rest%%:*}; cpu=${rest#*:}
  kubectl -n sched apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  nodeName: $node
  terminationGracePeriodSeconds: 1
  containers: [{name: app, image: busybox:1.37.0, command: [sleep, "99999"], resources: {requests: {cpu: "$cpu"}}}]
YAML
done
kubectl -n sched wait --for=condition=Ready pod/full pod/half --timeout=300s
sleep 3

echo; echo "== The nodes before the new Pod"
for n in sched-demo-control-plane sched-demo-worker sched-demo-worker2 sched-demo-worker3; do
  echo "  $n: cpu requested $(kubectl describe node $n | grep -A5 'Allocated resources' | grep cpu | awk '{print $2, $3}')  taints: $(kubectl get node $n -o jsonpath='{.spec.taints[*].key}')"
done

echo; echo "== A Pod that requests $((CPUS * 200))m CPU and names no node"
kubectl -n sched apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: web}
spec:
  terminationGracePeriodSeconds: 1
  containers: [{name: app, image: busybox:1.37.0, command: [sleep, "99999"], resources: {requests: {cpu: "$((CPUS * 200))m"}}}]
YAML
kubectl -n sched wait --for=condition=Ready pod/web --timeout=300s
kubectl -n sched get pod web -o wide

echo; echo "== What the scheduler did for it (its own log)"
echo "-- 1. filter: nodes that cannot run the Pod"
kubectl -n kube-system logs kube-scheduler-sched-demo-control-plane | grep 'sched/web' | grep -E "untolerated" | sed -E 's/^[IWE][0-9]+ //; s/ +1 [a-z_]+\.go:[0-9]+\]//' | cut -c1-200 || true
echo "   (the full node is dropped by the NodeResourcesFit filter; it does not log at this level. A Pod that may only go there shows the reason:)"
kubectl -n sched apply -f - <<YAML >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: only-worker}
spec:
  nodeSelector: {kubernetes.io/hostname: sched-demo-worker}
  containers: [{name: app, image: busybox:1.37.0, command: [sleep, "99999"], resources: {requests: {cpu: "$((CPUS * 200))m"}}}]
YAML
sleep 4; kubectl -n sched describe pod only-worker | grep FailedScheduling | tail -1 | cut -c1-200 || true
echo "-- 2. score: the nodes that are left"
kubectl -n kube-system logs kube-scheduler-sched-demo-control-plane | grep 'sched/web' | grep -E "Plugin scored node|final score" | sed -E 's/^[IWE][0-9]+ //; s/ +1 [a-z_]+\.go:[0-9]+\]//' | cut -c1-170 || true
echo "-- 3. bind: the name of the winner is written into the Pod"
kubectl -n kube-system logs kube-scheduler-sched-demo-control-plane | grep 'sched/web' | grep -E "Attempting to bind|Successfully bound" | sed -E 's/^[IWE][0-9]+ //; s/ +1 [a-z_]+\.go:[0-9]+\]//' | cut -c1-200 || true
echo "spec.nodeName of the Pod: $(kubectl -n sched get pod web -o jsonpath='{.spec.nodeName}')"
echo "-- and the kubelet of that node started it:"
kubectl -n sched describe pod web | sed -n '/^Events:/,$p' | cut -c1-150

echo; echo "Done. Clean up with: kind delete cluster --name sched-demo"
