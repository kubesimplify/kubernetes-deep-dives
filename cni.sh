#!/bin/sh
# CNI demo: how a Pod gets its IP. A plugin on the node hands it out, not the API server.
# (kind uses its own small CNI, kindnet, with the standard plugins ptp and host-local. Other CNIs do the same job in other ways.)
# You need docker, kind and kubectl. It takes about two minutes.
# Clean up at the end with: kind delete cluster --name cni-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name cni-demo >/dev/null 2>&1 || true

cat <<YAML | kind create cluster --name cni-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s
N=cni-demo-worker

echo; echo "== 1. Every node owns a range of Pod addresses"
kubectl get nodes -o custom-columns=NAME:.metadata.name,PODCIDR:.spec.podCIDR

echo; echo "== 2. The CNI configuration and the plugins on $N"
until docker exec $N sh -c 'ls /etc/cni/net.d/*.conflist' >/dev/null 2>&1; do sleep 2; done
docker exec $N ls /etc/cni/net.d/
docker exec $N sh -c 'cat /etc/cni/net.d/*.conflist' | grep -E '"type"|"subnet"'
echo "plugins in /opt/cni/bin: $(docker exec $N ls /opt/cni/bin | tr '\n' ' ')"
STATE=/run/cni-ipam-state/kindnet
echo "addresses that are handed out on this node: $(docker exec $N sh -c "ls $STATE 2>/dev/null | grep -E '^[0-9]' | tr '\n' ' '")"

echo; echo "== 3. Start a Pod on $N"
kubectl create namespace net
until kubectl -n net get serviceaccount default >/dev/null 2>&1; do sleep 1; done          # a new namespace gets its default ServiceAccount a moment later; a Pod needs it
kubectl -n net apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: web}
spec:
  nodeName: $N
  terminationGracePeriodSeconds: 1
  containers: [{name: web, image: busybox:1.37.0, command: [sleep, "99999"]}]
YAML
kubectl -n net wait --for=condition=Ready pod/web --timeout=300s
IP=$(kubectl -n net get pod web -o jsonpath='{.status.podIP}')
kubectl -n net get pod web -o wide

echo; echo "== 4. What the plugin left on the node"
echo "handed out now: $(docker exec $N sh -c "ls $STATE | grep -E '^[0-9]' | tr '\n' ' '")"
echo "the file $STATE/$IP names the container that holds it: $(docker exec $N head -c 20 $STATE/$IP)..."
echo "the node's end of the cable (ip route | grep $IP):"; docker exec $N ip route | grep "$IP " || true
echo "the Pod's end of the cable (ip addr show eth0, inside the Pod):"; kubectl -n net exec web -- ip addr show eth0 | grep -E "eth0|inet "
echo "the container runtime called the plugin when it made the Pod's sandbox:"; docker exec $N journalctl -u containerd --no-pager | grep 'RunPodSandbox' | grep 'name:\\"web\\"' | tail -1 | cut -c1-170 || true

echo; echo "== 5. Delete the Pod: the address goes back"
kubectl -n net delete pod web
sleep 2
echo "handed out now: $(docker exec $N sh -c "ls $STATE | grep -E '^[0-9]' | tr '\n' ' '")"

echo; echo "Done. Clean up with: kind delete cluster --name cni-demo"
