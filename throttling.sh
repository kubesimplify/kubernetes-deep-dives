#!/bin/sh
# CPU throttling demo: what a CPU limit really does. The same app with and without a limit.
# You need docker, kind and kubectl. It takes about two minutes. Your machine needs three free CPUs.
# Clean up at the end with: kind delete cluster --name throttle-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name throttle-demo >/dev/null 2>&1 || true

kind create cluster --name throttle-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"}
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl create namespace cpu
until kubectl -n cpu get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it

echo; echo "== Two Pods run the same program: two loops that never stop (each wants a whole CPU)"
for spec in "limited|{requests: {cpu: 500m}, limits: {cpu: 500m}}" "free|{requests: {cpu: 500m}}"; do
  name=${spec%%|*}; res=${spec#*|}
  kubectl -n cpu apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $name}
spec:
  terminationGracePeriodSeconds: 1
  containers:
  - name: app
    image: busybox:1.37.0
    command: [sh, -c, "(while :; do :; done) & while :; do :; done"]
    resources: $res
YAML
done
kubectl -n cpu wait --for=condition=Ready pod/limited pod/free --timeout=300s
sleep 5

for p in limited free; do
  echo; echo "== $p: resources = $(kubectl -n cpu get pod $p -o jsonpath='{.spec.containers[0].resources}')"
  echo "cpu.max (budget in microseconds, per period of 100000): $(kubectl -n cpu exec $p -- cat /sys/fs/cgroup/cpu.max)"
  # both readings are taken inside the container, exactly 10 seconds apart (two kubectl calls would add their own time)
  r=$(kubectl -n cpu exec $p -- sh -c 'cat /sys/fs/cgroup/cpu.stat; echo ----; sleep 10; cat /sys/fs/cgroup/cpu.stat')
  a=$(echo "$r" | sed '/^----$/,$d'); b=$(echo "$r" | sed '1,/^----$/d')
  val() { echo "$1" | awk -v k="$2" '$1 == k {print $2}'; }
  used=$(( ($(val "$b" usage_usec) - $(val "$a" usage_usec)) / 10000 ))
  echo "in 10 seconds: used $used millicores; periods $(( $(val "$b" nr_periods) - $(val "$a" nr_periods) )), throttled in $(( $(val "$b" nr_throttled) - $(val "$a" nr_throttled) )) of them"
done

echo; echo "The limited Pod spends its 50 ms in the first 25 ms of every period (two threads), then both threads wait."
echo "Done. Clean up with: kind delete cluster --name throttle-demo"
