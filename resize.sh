#!/bin/sh
# In-place Pod resize demo: more CPU for a running Pod, without a new Pod and without a restart.
# You need docker, kind, and kubectl v1.32 or newer; Kubernetes v1.33 or newer in the cluster (stable since v1.35).
# It takes about two minutes. Clean up at the end with: kind delete cluster --name resize-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name resize-demo >/dev/null 2>&1 || true

kind create cluster --name resize-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"}
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl create namespace resize
until kubectl -n resize get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it

kubectl -n resize apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: app}
spec:
  terminationGracePeriodSeconds: 1
  containers:
  - name: app
    image: busybox:1.37.0
    command: [sh, -c, "(while :; do :; done) & while :; do :; done"]
    resources: {requests: {cpu: 500m, memory: 64Mi}, limits: {cpu: 500m, memory: 64Mi}}
YAML
kubectl -n resize wait --for=condition=Ready pod/app --timeout=300s
show() { kubectl -n resize get pod app -o jsonpath='{"  restarts: "}{.status.containerStatuses[0].restartCount}{"   started: "}{.status.containerStatuses[0].state.running.startedAt}{"   IP: "}{.status.podIP}{"\n  container: "}{.status.containerStatuses[0].containerID}{"\n  cpu limit in the spec: "}{.spec.containers[0].resources.limits.cpu}{"   running with: "}{.status.containerStatuses[0].resources.limits.cpu}{"\n"}'; }
used() { a=$(kubectl -n resize exec app -- sh -c 'grep usage_usec /sys/fs/cgroup/cpu.stat' | awk '{print $2}'); sleep 10; b=$(kubectl -n resize exec app -- sh -c 'grep usage_usec /sys/fs/cgroup/cpu.stat' | awk '{print $2}'); echo "  CPU it really uses (10 seconds): $(( (b - a) / 10000 )) millicores"; }

echo; echo "== 1. Before: a Pod with a CPU limit of 500m (the app has two busy loops and wants two CPUs)"
show; echo "  cpu.max in the container: $(kubectl -n resize exec app -- cat /sys/fs/cgroup/cpu.max)"; used

echo; echo "== 2. Resize the running Pod: 500m -> 2 CPUs"
kubectl -n resize patch pod app --subresource resize --patch '{"spec":{"containers":[{"name":"app","resources":{"requests":{"cpu":"2"},"limits":{"cpu":"2"}}}]}}'
i=0; until [ "$(kubectl -n resize exec app -- cat /sys/fs/cgroup/cpu.max | cut -d' ' -f1)" = "200000" ] || [ $i -ge 30 ]; do sleep 1; i=$((i + 1)); done
echo "  the kubelet applied it after about $i s"

echo; echo "== 3. After: the same container, the same IP, no restart"
show; echo "  cpu.max in the container: $(kubectl -n resize exec app -- cat /sys/fs/cgroup/cpu.max)"; used
kubectl -n resize get events --sort-by=.lastTimestamp | grep -i resize | cut -c1-110 || true

echo; echo "Done. Clean up with: kind delete cluster --name resize-demo"
