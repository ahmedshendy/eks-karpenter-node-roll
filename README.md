# EKS upgrade node-roll tools

Small Bash scripts used to check and roll Karpenter nodes after EKS version upgrades
(1.31 to 1.35, eleven upgrades without planned downtime). They go with the article
"Two outages, then seven upgrades without planned downtime".

| Script | Changes the cluster? | What it does |
|---|---|---|
| `pulse-roll.sh <nodepool>` | **Yes** (patches the NodePool's disruption budget) | Replaces drifted nodes a few at a time and waits until no Deployment is at 0 ready before the next node goes. Leaves the pool frozen on every exit. |
| `roll-watch.sh <old-version>` | No | Watches the roll every two minutes and exits with an alert on Pending pods, too many Deployments at 0 ready, or no progress. |
| `precheck.sh <cluster> <target-version> [baseline-dir]` | No | Go/no-go checks before a hop: EKS insights, node versions, drifted or deleting NodeClaims, PDBs at zero, do-not-disrupt pods. Saves the baselines `postcheck.sh` compares against. Prints the Terraform plan commands but does not run them. |
| `postcheck.sh <cluster> [baseline-dir]` | No | Checks after a hop, and again after a day of traffic: control plane and add-ons, nodes, budgets, DaemonSets, StatefulSets, Deployments at 0 ready, autoscalers, monitoring, coredns, Argo CD, controller logs, storage. Diffs against the precheck baselines. |

Requirements: `kubectl`, `jq`, GNU `date`, Karpenter v1 (`NodePool` / `NodeClaim` APIs), and the `aws` CLI for `precheck.sh` and `postcheck.sh`.

## How we use them

1. Save every NodePool's current budget to a file. You restore from it at the end.
2. Freeze all pools (`budgets: [{nodes: "0"}]`) the night before the upgrade.
3. Upgrade the control plane and the managed node group. Karpenter nodes now show as drifted.
4. Move pods annotated `karpenter.sh/do-not-disrupt` by hand, one at a time.
5. Start `roll-watch.sh v1.34` in one terminal.
6. Run `pulse-roll.sh <pool>` for each pool, smallest pools first.
7. When every node is on the new version, restore the saved budgets.

## Why a disruption budget alone is not enough

A `nodes` budget counts NodeClaims being deleted, so it paces node lifetimes, not pod
recovery. On one pool with about 50 single-replica services, a plain `10%` budget left
**32** Deployments at 0 ready after only 2 of 11 nodes. `pulse-roll.sh`, one node per
cycle, peaked at **10**, on the single heaviest node.

Before a roll, count the single-replica Deployments on each node. During our rolls that
count predicted the peak exactly, 8 times out of 8. Count before the first drain: once
pods start moving, a live count reads low.

## Settings to check first

- `DRAIN_MAX` (pulse-roll) and `STALL_MIN` (roll-watch) must be longer than the longest
  `terminationGracePeriodSeconds` in your cluster. Pods that ignore SIGTERM hold a drain
  for the full grace period.
- `EXCLUDE_NS`: namespaces whose Deployments are at 0 ready on purpose, so they don't
  trip the gates. Better still, find out why they are at 0 before you start.
- `PULSE_NODES`: start at 1. We used 2 on large pools once the single-replica census
  showed the impact per node was small.

Spot interruptions bypass disruption budgets. If several fresh nodes disappear at once,
check the Karpenter logs for `spot_interrupted` before blaming the roll.

## License

MIT. Use at your own risk; read the scripts before you run them against production.
