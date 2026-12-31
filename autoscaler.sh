#!/bin/sh
# Cluster Autoscaler demo: it adds a node for Pods that are Pending, not because a node is busy.
# You need docker, kind, kubectl, helm and python3. No cloud account: the new nodes are simulated by kwok
# (they join the cluster and "run" Pods, but they are not real machines).
# Clean up at the end with: kind delete cluster --name ca-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
need helm https://helm.sh/docs/intro/install/
need python3 https://www.python.org/downloads/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name ca-demo >/dev/null 2>&1 || true


cat <<YAML | kind create cluster --name ca-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s

# kwok plays the kubelet for simulated nodes.
KWOK=v0.8.0
kubectl apply -f "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/kwok.yaml"
kubectl apply -f "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/stage-fast.yaml"
kubectl -n kube-system rollout status deploy/kwok-controller --timeout=180s

# The node group "pool-a": every new node is a copy of a worker of this cluster.
kubectl get node ca-demo-worker -o json | python3 -c '
import json, sys
n = json.load(sys.stdin); st = n["status"]
node = {"apiVersion": "v1", "kind": "Node",
        "metadata": {"name": "pool-a", "annotations": {}, "labels": {"kubernetes.io/arch": n["metadata"]["labels"]["kubernetes.io/arch"], "kubernetes.io/os": "linux", "kwok-nodegroup": "pool-a"}},
        "spec": {}, "status": {"allocatable": st["allocatable"], "capacity": st["capacity"], "conditions": st["conditions"], "nodeInfo": st["nodeInfo"], "phase": "Running"}}
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [node]}, indent=1))' > /tmp/ca-demo-templates.yaml
cat > /tmp/ca-demo-config.yaml <<'YAML'
apiVersion: v1alpha1
readNodesFrom: configmap
nodegroups:
  fromNodeLabelKey: "kwok-nodegroup"
nodes: {}
configmap:
  name: kwok-provider-templates
kwok:
  install: false
YAML

# Cluster Autoscaler 1.36 with its kwok provider. The waiting times are shortened for the demo
# (defaults: scale-down-unneeded-time 10m, scale-down-delay-after-add 10m).
helm repo add autoscaler https://kubernetes.github.io/autoscaler >/dev/null
helm repo update autoscaler >/dev/null
helm upgrade -i ca autoscaler/cluster-autoscaler --version 9.59.0 -n kube-system \
  --set cloudProvider=kwok --set image.tag=v1.36.2 --set autoDiscovery.clusterName=kind \
  --set extraArgs.scan-interval=10s --set extraArgs.scale-down-unneeded-time=1m \
  --set extraArgs.scale-down-delay-after-add=30s --set extraArgs.scale-down-delay-after-delete=10s
kubectl -n kube-system create configmap kwok-provider-templates --from-file=templates=/tmp/ca-demo-templates.yaml --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system create configmap kwok-provider-config --from-file=config=/tmp/ca-demo-config.yaml --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system rollout restart deploy/ca-kwok-cluster-autoscaler
kubectl -n kube-system rollout status deploy/ca-kwok-cluster-autoscaler --timeout=240s
echo "waiting for the autoscaler to start ..."
until kubectl -n kube-system get configmap cluster-autoscaler-status >/dev/null 2>&1; do sleep 3; done
kubectl create namespace shop

echo; echo "== 1. A busy node is no reason to scale: one Pod uses every CPU of a worker and requests almost nothing"
CPUS=$(kubectl get node ca-demo-worker -o jsonpath='{.status.allocatable.cpu}')
kubectl -n shop apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: burn}
spec:
  nodeName: ca-demo-worker
  terminationGracePeriodSeconds: 1
  containers:
  - name: burn
    image: busybox:1.37.0
    command: [sh, -c, "for i in \$(seq 1 $CPUS); do (while :; do :; done) & done; wait"]
    resources: {requests: {cpu: 100m}}
YAML
kubectl -n shop wait --for=condition=Ready pod/burn --timeout=120s
sleep 30
echo "CPU in use on ca-demo-worker ($CPUS CPUs = ${CPUS}00%):"; docker stats --no-stream --format '  {{.Name}} {{.CPUPerc}}' ca-demo-worker
echo "CPU requested on ca-demo-worker: $(kubectl describe node ca-demo-worker | grep -A5 'Allocated resources' | grep cpu | awk '{print $2, $3}')"
echo "Pending Pods: $(kubectl get pods -A --field-selector=status.phase=Pending --no-headers 2>/dev/null | wc -l | tr -d ' ')"
kubectl -n kube-system logs deploy/ca-kwok-cluster-autoscaler --tail=80 | grep "No unschedulable pods" | tail -1
kubectl get nodes
kubectl -n shop delete pod burn

echo; echo "== 2. Pods that do not fit: each Pod requests 40% of a node, so two fit on a worker and a third does not"
REQ="$((CPUS * 400))m"
kubectl -n shop apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: api}
spec:
  replicas: 4
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      terminationGracePeriodSeconds: 1
      tolerations: [{key: kwok-provider, operator: Exists, effect: NoSchedule}]
      containers:
      - name: api
        image: busybox:1.37.0
        command: [sleep, "99999"]
        resources: {requests: {cpu: "$REQ"}}
YAML
kubectl -n shop rollout status deploy/api --timeout=180s
kubectl -n shop scale deployment api --replicas=6
sleep 4
kubectl -n shop get pods -o wide
echo "waiting for the autoscaler to add a node ..."
kubectl -n shop wait --for=condition=Ready pod -l app=api --timeout=240s
kubectl get nodes
kubectl -n shop get pods -o wide
kubectl get events -A --sort-by=.lastTimestamp | grep -E "TriggeredScaleUp|ScaledUpGroup" | tail -3
kubectl -n kube-system logs deploy/ca-kwok-cluster-autoscaler --tail=2000 | grep -E "Estimated [0-9]+ nodes needed" | tail -1

echo; echo "== 3. The node is empty again: after the waiting time the autoscaler removes it"
kubectl -n shop scale deployment api --replicas=4
echo "waiting (about 90 seconds) ..."
i=0; until [ "$(kubectl get nodes --no-headers | wc -l | tr -d ' ')" = "3" ] || [ $i -ge 60 ]; do sleep 4; i=$((i + 1)); done
kubectl get nodes
kubectl get events -A --sort-by=.lastTimestamp | grep -E "ScaleDown" | tail -3

echo; echo "Done. Clean up with: kind delete cluster --name ca-demo"
