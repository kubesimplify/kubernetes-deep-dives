#!/bin/sh
# DRA demo: two Pods share one GPU through one ResourceClaim.
# You need docker, kind, kubectl and helm. No real GPU: the Kubernetes example DRA driver publishes simulated GPUs.
# Works on Kubernetes 1.34 or newer. Clean up at the end with: kind delete cluster --name dra-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
need helm https://helm.sh/docs/intro/install/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name dra-demo >/dev/null 2>&1 || true


cat <<YAML | kind create cluster --name dra-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"} --config -
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
- role: worker
- role: worker
YAML
kubectl wait --for=condition=Ready nodes --all --timeout=300s

# The driver: it runs on every worker and publishes two simulated GPUs per node.
helm upgrade -i --create-namespace -n dra-example-driver dra-example-driver \
  oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver --version 0.5.0 \
  --set kubeletPlugin.numDevices=2
kubectl -n dra-example-driver rollout status ds/dra-example-driver-kubeletplugin --timeout=180s
echo "waiting for the driver to publish its devices ..."
until [ "$(kubectl get resourceslices --no-headers 2>/dev/null | wc -l)" -ge 2 ]; do sleep 2; done

echo; echo "== 1. Every device, with its details: one ResourceSlice per node"
kubectl get resourceslices
kubectl get resourceslices -o custom-columns='NODE:.spec.nodeName,DEVICES:.spec.devices[*].name,MEMORY:.spec.devices[*].capacity.memory.value,MODEL:.spec.devices[*].attributes.model.string'

echo; echo "== 2. One ResourceClaim (one GPU with at least 40Gi) and two Pods that use it"
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Namespace
metadata: {name: dra}
---
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {namespace: dra, name: shared-gpu}
spec:
  devices:
    requests:
    - name: gpu
      exactly:
        deviceClassName: gpu.example.com
        selectors:
        - cel:
            expression: "device.capacity['gpu.example.com'].memory.compareTo(quantity('40Gi')) >= 0"
---
apiVersion: v1
kind: Pod
metadata: {namespace: dra, name: infer-a}
spec:
  terminationGracePeriodSeconds: 1
  containers:
  - name: app
    image: busybox:1.37.0
    command: [sh, -c, "env | grep GPU_ | sort; sleep 99999"]
    resources: {claims: [{name: gpu}]}
  resourceClaims:
  - {name: gpu, resourceClaimName: shared-gpu}
---
apiVersion: v1
kind: Pod
metadata: {namespace: dra, name: infer-b}
spec:
  terminationGracePeriodSeconds: 1
  containers:
  - name: app
    image: busybox:1.37.0
    command: [sh, -c, "env | grep GPU_ | sort; sleep 99999"]
    resources: {claims: [{name: gpu}]}
  resourceClaims:
  - {name: gpu, resourceClaimName: shared-gpu}
YAML
kubectl -n dra wait --for=condition=Ready pod/infer-a pod/infer-b --timeout=180s

echo; echo "== 3. The scheduler allocated one device to the claim, and put both Pods on the node that has it"
kubectl -n dra get resourceclaim
kubectl -n dra get resourceclaim shared-gpu -o jsonpath='{"allocated: "}{.status.allocation.devices.results[0].device}{" on "}{.status.allocation.devices.results[0].pool}{"\nreserved for: "}{.status.reservedFor[*].name}{"\n"}'
kubectl -n dra get pods -o wide

echo; echo "== 4. Both Pods see the same GPU"
for p in infer-a infer-b; do echo "$p: $(kubectl -n dra logs $p | grep '^GPU_DEVICE_0=')"; done

echo; echo "Done. Clean up with: kind delete cluster --name dra-demo"
