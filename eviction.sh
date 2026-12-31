#!/bin/sh
# Eviction demo: when a node runs low on memory, the kubelet first evicts the Pods that use more than they requested.
# You need docker, kind, kubectl and python3. It takes about four minutes.
# kind switches memory eviction off, so this script gives the kubelet of the worker a threshold just under the memory
# that is free, and then starts one more Pod that pushes the node below it.
# Clean up at the end with: kind delete cluster --name evict-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
need python3 https://www.python.org/downloads/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name evict-demo >/dev/null 2>&1 || true

cat <<YAML | kind create cluster --name evict-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s
N=evict-demo-worker
stats() { kubectl get --raw /api/v1/nodes/$N/proxy/stats/summary; }
avail() { stats | python3 -c "import sys, json; print(json.load(sys.stdin)['node']['memory']['availableBytes'] // 2**20)"; }
usage() { stats | python3 -c "
import sys, json
for p in json.load(sys.stdin)['pods']:
    if p['podRef']['namespace'] == 'qos': print('  %-11s uses %4d Mi' % (p['podRef']['name'], p['memory']['workingSetBytes'] // 2**20))"; }
pod() {          # name, megabytes it holds, resources
  kubectl -n qos apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  nodeName: $N
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
  - name: app
    image: busybox:1.37.0
    command: [sh, -c, "dd if=/dev/zero of=/mem/x bs=1M count=$2 2>/dev/null; sleep 99999"]
    resources: $3
    volumeMounts: [{name: mem, mountPath: /mem}]
  volumes: [{name: mem, emptyDir: {medium: Memory}}]
YAML
}
kubectl create namespace qos
until kubectl -n qos get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it

echo; echo "== 1. Three Pods that hold memory"
pod besteffort 600 "{}"
pod burstable 500 "{requests: {memory: 100Mi}}"
pod guaranteed 300 "{requests: {cpu: 100m, memory: 400Mi}, limits: {cpu: 100m, memory: 400Mi}}"
kubectl -n qos wait --for=condition=Ready pod --all --timeout=300s
echo "waiting 45 seconds for the kubelet to measure them ..."; sleep 45
kubectl -n qos get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,REQUEST:.spec.containers[0].resources.requests.memory,STATUS:.status.phase
usage

echo; echo "== 2. Tell the kubelet to keep free what is free now, minus 100Mi"
A=$(avail); T=$((A - 100))
echo "free now: ${A}Mi -> evictionHard memory.available=${T}Mi"
docker exec $N sh -c "cp /var/lib/kubelet/config.yaml /var/lib/kubelet/config.yaml.before && sed -i 's/^evictionHard:/evictionHard:\n  memory.available: ${T}Mi/' /var/lib/kubelet/config.yaml && systemctl restart kubelet"
sleep 25
echo "MemoryPressure: $(kubectl get node $N -o jsonpath='{.status.conditions[?(@.type=="MemoryPressure")].status}')"

echo; echo "== 3. One more Pod takes 900Mi. It requests 1Gi, so it stays inside its request."
pod newcomer 900 "{requests: {cpu: 100m, memory: 1Gi}, limits: {cpu: 100m, memory: 1Gi}}"
last=""; i=0
while [ $i -lt 60 ]; do
  s="$(kubectl -n qos get pods --no-headers 2>/dev/null | awk '{printf "%s=%s ", $1, $3}')| MemoryPressure=$(kubectl get node $N -o jsonpath='{.status.conditions[?(@.type=="MemoryPressure")].status}')"
  if [ "$s" != "$last" ]; then echo "  t=${i}s  $s"; last="$s"; fi
  sleep 1; i=$((i + 1))
done

echo; echo "== 4. Who was evicted, and why (the kubelet writes it into the Pod)"
kubectl -n qos get pods
for p in besteffort burstable guaranteed newcomer; do m=$(kubectl -n qos get pod $p -o jsonpath='{.status.reason}{": "}{.status.message}'); [ "$m" != ": " ] && echo "  $p -> $m"; done
echo; echo "The two Pods that used more than they requested went. The two that stayed inside their requests are still running,"
echo "also the one that uses the most memory."

docker exec $N sh -c "mv /var/lib/kubelet/config.yaml.before /var/lib/kubelet/config.yaml && systemctl restart kubelet"
echo; echo "Done. Clean up with: kind delete cluster --name evict-demo"
