# Kubernetes deep dives: run the demos

One script for every [Kubesimplify](https://www.youtube.com/@kubesimplify) deep-dive reel.
Each script builds a small throwaway cluster on your machine with [kind](https://kind.sigs.k8s.io/),
runs one experiment, and prints what happened.

## Run one

```sh
git clone https://github.com/kubesimplify/kubernetes-deep-dives
cd kubernetes-deep-dives
sh hpa.sh
```

That is all. The script checks that Docker is running and that `kind` and `kubectl` are installed, and tells
you what is missing. At the end it prints the command that removes its cluster again.

## The demos

| Script | The question | What you see | Takes about |
| --- | --- | --- | --- |
| `hpa.sh` | Why does my HPA not scale? | `<unknown>` for a Pod with no CPU request, then 1 to 4 Pods once the request is there | 4 min |
| `throttling.sh` | Why is my app slow when the node is idle? | The same app with and without a CPU limit: `cpu.max`, throttled periods, CPU really used | 1 min |
| `shutdown.sh` | Why does a rollout drop requests? | A rollout that gets "connection refused", and the same rollout with a `preStop` hook | 3 min |
| `service.sh` | Where does a ClusterIP really go? | No node has the address; the iptables rules kube-proxy wrote; the conntrack entry of one request | 1 min |
| `scheduler.sh` | How does the scheduler pick a node? | Its own log for one Pod: the nodes it drops, the score of the others, the bind | 2 min |
| `eviction.sh` | Low memory: which Pod goes first? | A node under memory pressure: who is evicted, who stays | 3 min |
| `finalizers.sh` | Why is my namespace stuck in Terminating? | A namespace that waits until one finalizer is removed | 2 min |
| `preemption.sh` | Full node, important Pod: what happens? | A Pod with a PriorityClass takes the place of a batch Pod | 1 min |
| `cni.sh` | Who gives a Pod its IP? | The node's address range, the CNI configuration, the veth pair and the address of one Pod | 1 min |
| `resize.sh` | More CPU without a restart? | A running Pod goes from 500m to 2 CPUs: same container, same IP, no restart | 1 min |
| `dra.sh` | Two Pods, one GPU? | Two Pods share one simulated GPU through one ResourceClaim (DRA) | 4 min |
| `autoscaler.sh` | 100% CPU and no new node? | The Cluster Autoscaler ignores load and reacts to Pending Pods (simulated nodes) | 6 min |

The first run takes longer: Docker downloads the images once.

## What you need

- Docker (running), [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation) and
  [kubectl](https://kubernetes.io/docs/tasks/tools/) v1.32 or newer
- [helm](https://helm.sh/docs/intro/install/) for `dra.sh` and `autoscaler.sh`
- python3 for `eviction.sh` and `autoscaler.sh`
- a few free CPUs: `throttling.sh` and `resize.sh` run an app that uses two

Every script was run from start to finish on kind v0.32 with Kubernetes v1.37.0 (macOS on Apple Silicon,
Docker 29). To use exactly that version:

```sh
KIND_IMAGE=kindest/node:v1.37.0 sh hpa.sh
```

## Good to know

- Each demo has its own cluster (`hpa-demo`, `sched-demo`, ...). Running a script again starts from a fresh one.
  `kind get clusters` lists what is still there; `kind delete cluster --name <name>` removes one.
- `shutdown.sh` shows a race, so its numbers change from run to run.
- `eviction.sh` gives the kubelet of its own kind node a memory threshold (kind switches memory eviction off)
  and puts the old configuration back at the end.
- `scheduler.sh` starts the scheduler of its own kind cluster with `--v=10`, so that it logs every step.
- `dra.sh` uses the Kubernetes example DRA driver: the GPUs are simulated, no GPU is needed.
  `autoscaler.sh` uses the kwok provider of the Cluster Autoscaler: the new nodes are simulated.
