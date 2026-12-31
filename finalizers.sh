#!/bin/sh
# Finalizers demo: a namespace that stays in Terminating, and why.
# You need docker, kind and kubectl. It takes about three minutes.
# Clean up at the end with: kind delete cluster --name finalizer-demo
set -e
# --- before it starts: the tools are there, Docker runs, and a cluster left over from an earlier run is removed
need() { command -v "$1" >/dev/null 2>&1 || { echo "This demo needs $1. Install it first: $2"; exit 1; }; }
need docker https://docs.docker.com/get-docker/
need kind https://kind.sigs.k8s.io/docs/user/quick-start/#installation
need kubectl https://kubernetes.io/docs/tasks/tools/
docker info >/dev/null 2>&1 || { echo "Docker is not running. Start it, then run this script again."; exit 1; }
kind delete cluster --name finalizer-demo >/dev/null 2>&1 || true

kind create cluster --name finalizer-demo ${KIND_IMAGE:+--image "$KIND_IMAGE"}
kubectl wait --for=condition=Ready nodes --all --timeout=300s

echo; echo "== 1. A namespace with an app, and one ConfigMap that carries a finalizer"
kubectl create namespace shop-old
kubectl -n shop-old create deployment web --image=nginx:1.28 --replicas=2
kubectl -n shop-old rollout status deployment web --timeout=300s
kubectl -n shop-old create configmap settings --from-literal=mode=prod
# A finalizer is only a name. Some controller is supposed to do its work and then remove the name. Here there is no such controller.
kubectl -n shop-old patch configmap settings --type=merge -p '{"metadata":{"finalizers":["example.com/backup"]}}'
kubectl -n shop-old get all,configmap

echo; echo "== 2. Delete the namespace (the command would hang, so: --wait=false)"
kubectl delete namespace shop-old --wait=false
echo "waiting 60 seconds ..."; sleep 60
kubectl get namespace shop-old
echo; echo "What is left in it:"
kubectl -n shop-old get all,configmap
echo; echo "The namespace says what it is waiting for:"
kubectl get namespace shop-old -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.message}{"\n"}{end}' | grep -E "Remaining" || true
echo; echo "The ConfigMap: it is marked for deletion, and its finalizer is still there:"
kubectl -n shop-old get configmap settings -o jsonpath='{"deletionTimestamp: "}{.metadata.deletionTimestamp}{"\nfinalizers: "}{.metadata.finalizers}{"\n"}'

echo; echo "== 3. Remove the finalizer (in real life: let its controller finish, or fix that controller)"
kubectl -n shop-old patch configmap settings --type=merge -p '{"metadata":{"finalizers":null}}'
i=0; while kubectl get namespace shop-old >/dev/null 2>&1 && [ $i -lt 30 ]; do sleep 1; i=$((i + 1)); done
echo "gone after about $i s:"
kubectl get namespace shop-old || true

echo; echo "Done. Clean up with: kind delete cluster --name finalizer-demo"
