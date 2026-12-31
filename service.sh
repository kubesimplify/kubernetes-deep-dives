#!/bin/sh
# Service demo: where a ClusterIP really goes. No machine and no Pod has that address: it is a rule on every node.
# You need docker, kind and kubectl. It takes about three minutes.
# Clean up at the end with: kind delete cluster --name svc-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name svc-demo >/dev/null 2>&1 || true

cat <<YAML | kind create cluster --name svc-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s
N=svc-demo-worker; NODES="svc-demo-control-plane svc-demo-worker svc-demo-worker2 svc-demo-worker3"

kubectl create namespace shop
until kubectl -n shop get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it
kubectl -n shop apply -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 3
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      topologySpreadConstraints: [{maxSkew: 1, topologyKey: kubernetes.io/hostname, whenUnsatisfiable: DoNotSchedule, labelSelector: {matchLabels: {app: web}}}]          # one Pod on every worker
      containers: [{name: nginx, image: nginx:1.28}]
YAML
kubectl -n shop rollout status deployment web --timeout=300s
kubectl -n shop expose deployment web --port=80
CIP=$(kubectl -n shop get service web -o jsonpath='{.spec.clusterIP}')

echo; echo "== 1. The Service and its Pods"
kubectl -n shop get service web
kubectl -n shop get pods -o wide
kubectl -n shop get endpointslices

echo; echo "== 2. Is $CIP the address of anything? (ip addr on every node)"
for n in $NODES; do echo "  $n: $(docker exec $n sh -c "ip -o addr | grep -c '$CIP' || true") interfaces have it"; done

echo; echo "== 3. The rules that kube-proxy wrote on $N (iptables-save -t nat)"
echo "kube-proxy $(kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' | grep '^mode')"
SVC=""; i=0          # kube-proxy writes the rules a moment after the Service has endpoints
until [ -n "$SVC" ] || [ $i -ge 30 ]; do sleep 1; i=$((i + 1)); SVC=$(docker exec $N iptables-save -t nat | grep -- "-d $CIP/32" | grep -o 'KUBE-SVC-[A-Z0-9]*' | head -1); done
docker exec $N iptables-save -t nat | grep -E -- "-A KUBE-SERVICES .*$CIP|-A $SVC " | cut -c1-200
for sep in $(docker exec $N iptables-save -t nat | grep -- "-A $SVC " | grep -o 'KUBE-SEP-[A-Z0-9]*'); do docker exec $N iptables-save -t nat | grep -- "-A $sep " | grep DNAT | cut -c1-160; done
echo "the same chain exists on every node: $(for n in $NODES; do printf '%s=%s rules  ' $n "$(docker exec $n iptables-save -t nat | grep -c -- "-A $SVC ")"; done)"

echo; echo "== 4. One request from a Pod on $N, and what the kernel remembers of it (conntrack)"
kubectl -n shop apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  nodeName: $N
  terminationGracePeriodSeconds: 1
  containers: [{name: c, image: busybox:1.37.0, command: [sleep, "99999"]}]
YAML
kubectl -n shop wait --for=condition=Ready pod/client --timeout=300s
echo "the client has the IP $(kubectl -n shop get pod client -o jsonpath='{.status.podIP}')"
kubectl -n shop exec client -- wget -qO- http://$CIP | grep title
docker exec $N conntrack -L -d $CIP 2>/dev/null | cut -c1-220 | head -2
echo "(read it as: the client sent to $CIP; the answer comes from a Pod IP, and the kernel turns it back into $CIP)"

echo; echo "== 5. Twenty requests: which Pod answered? (the access logs of the three Pods)"
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do kubectl -n shop exec client -- wget -qO /dev/null http://web; done
for p in $(kubectl -n shop get pods -l app=web -o name); do echo "  $p ($(kubectl -n shop get $p -o jsonpath='{.status.podIP}')): $(kubectl -n shop logs $p | grep -c 'GET / ') requests"; done

echo; echo "Done. Clean up with: kind delete cluster --name svc-demo"
