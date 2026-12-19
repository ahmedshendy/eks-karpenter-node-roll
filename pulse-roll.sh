#!/usr/bin/env bash
# pulse-roll.sh <nodepool>
#
# Replace a Karpenter NodePool's drifted nodes a few at a time, and wait for every
# workload in the cluster to recover before letting the next node go.
#
#   freeze -> let Karpenter pick N drifted nodes -> re-freeze at once ->
#   wait for the drain -> wait until no Deployment is at 0 ready -> repeat
#
# Why: a `nodes` disruption budget only paces node lifetimes. A node can finish
# terminating in about 2 minutes while the pods it evicted take much longer to become
# Ready elsewhere, so a plain budget lets the next node go while the previous node's
# pods are still starting. With many single-replica services, that adds up to an outage.
#
# Safety:
#   * The pulse budget is an absolute number (PULSE_NODES), never a percentage. A
#     percentage is a share of current NodeClaims, so every replacement node raises it
#     and the roll speeds itself up.
#   * The freeze blocks every disruption reason, not only Drifted. A Drifted-only freeze
#     lets consolidation drain nodes you did not plan to touch.
#   * Re-freezing does not interrupt a drain that has already started.
#   * The pool is left FROZEN on every exit path, including Ctrl-C and kill. Restoring
#     the pool's normal budget afterwards is your job, from a copy you saved first.
#   * It stops if more than MAX_DOWN Deployments are at 0 ready, if a drain takes longer
#     than DRAIN_MAX (a node held by a PDB or a do-not-disrupt pod), or if recovery takes
#     longer than RECOVER_MAX.
#
# Requires: kubectl, jq, Karpenter v1 (NodePool / NodeClaim).
# Output is one timestamped line per phase, easy to tail or feed into a monitor.
#
# Environment:
#   KUBE_CONTEXT  kube context to use (default: current context)
#   PULSE_NODES   nodes released per cycle (default 1)
#   MAX_DOWN      Deployments allowed at 0 ready during a drain (default 15)
#   DRAIN_MAX     seconds allowed for one drain (default 1800; set it above your longest
#                 terminationGracePeriodSeconds)
#   RECOVER_MAX   seconds allowed for pods to recover after a drain (default 900)
#   PICK_MAX      seconds allowed for Karpenter to pick a node (default 240)
#   EXCLUDE_NS    space-separated namespaces whose Deployments normally sit at 0 ready
#                 and must not trip the gates (default: none)

set -u

POOL="${1:?usage: pulse-roll.sh <nodepool>}"
K="kubectl${KUBE_CONTEXT:+ --context $KUBE_CONTEXT}"
PULSE_NODES="${PULSE_NODES:-1}"
MAX_DOWN="${MAX_DOWN:-15}"
DRAIN_MAX="${DRAIN_MAX:-1800}"
RECOVER_MAX="${RECOVER_MAX:-900}"
PICK_MAX="${PICK_MAX:-240}"
EXCLUDE_NS="${EXCLUDE_NS:-}"
EXCL=$(printf '%s\n' $EXCLUDE_NS | jq -R 'select(length>0)' | jq -sc .)

FREEZE='{"spec":{"disruption":{"budgets":[{"nodes":"0"}]}}}'
PULSE="{\"spec\":{\"disruption\":{\"budgets\":[{\"nodes\":\"$PULSE_NODES\",\"reasons\":[\"Drifted\"]},{\"nodes\":\"0\",\"reasons\":[\"Empty\",\"Underutilized\"]}]}}}"

ts()     { date -u +%T; }
freeze() { $K patch nodepool "$POOL" --type merge -p "$FREEZE" >/dev/null 2>&1; }
trap 'echo "$(ts) EXIT: freezing $POOL"; freeze' EXIT
trap 'exit 130' INT TERM

claims()   { $K get nodeclaims -l karpenter.sh/nodepool="$POOL" -o json 2>/dev/null; }
drifted()  { claims | jq '[.items[]|select(.status.conditions[]?|select(.type=="Drifted" and .status=="True"))]|length'; }
terming()  { claims | jq '[.items[]|select(.metadata.deletionTimestamp)]|length'; }
zero_ready_json() {
  $K get deploy -A -o json 2>/dev/null | jq --argjson excl "$EXCL" \
    '[.items[]|select((.spec.replicas//0)>0 and (.status.readyReplicas//0)==0
       and (.metadata.namespace as $ns | $excl | index($ns) | not))]'
}
down()     { zero_ready_json | jq 'length'; }
downlist() { zero_ready_json | jq -r 'map(.metadata.namespace+"/"+.metadata.name)|join(", ")'; }

freeze
D=$(drifted)
echo "$(ts) START pool=$POOL drifted=$D nodes_per_cycle=$PULSE_NODES (pool frozen between cycles)"
N=0
while [ "${D:-0}" -gt 0 ]; do
  N=$((N+1))

  # Pre-gate: start a cycle only from a healthy state.
  d0=$(down); t0=$(terming)
  if [ "${d0:-0}" != "0" ] || [ "${t0:-0}" != "0" ]; then
    echo "$(ts) ABORT pre-gate: zero_ready=$d0 terminating=$t0 -- $(downlist)"; exit 1
  fi

  # Unfreeze just long enough for Karpenter to pick nodes.
  $K patch nodepool "$POOL" --type merge -p "$PULSE" >/dev/null 2>&1
  echo "$(ts) cycle $N: released (nodes=$PULSE_NODES), drifted=$D, waiting for Karpenter to pick"
  picked=0; w=0
  while [ "$w" -lt "$PICK_MAX" ]; do
    if [ "$(terming)" != "0" ]; then picked=1; break; fi
    nd=$(drifted); [ "${nd:-$D}" -lt "${D:-0}" ] && { picked=1; break; }
    sleep 10; w=$((w+10))
  done
  freeze
  if [ "$picked" = "0" ]; then
    echo "$(ts) cycle $N: nothing picked in ${PICK_MAX}s; pool frozen, stopping"; exit 1
  fi
  echo "$(ts) cycle $N: picked, pool re-frozen, draining"

  # Wait for the drain to finish.
  w=0
  while [ "$(terming)" != "0" ]; do
    dn=$(down)
    if [ "${dn:-0}" -gt "$MAX_DOWN" ]; then
      echo "$(ts) ABORT cycle $N: $dn Deployments at 0 ready (> $MAX_DOWN) -- $(downlist)"; exit 1
    fi
    if [ "$w" -ge "$DRAIN_MAX" ]; then
      echo "$(ts) ABORT cycle $N: drain longer than ${DRAIN_MAX}s; check PDBs and do-not-disrupt pods"; exit 1
    fi
    sleep 20; w=$((w+20))
  done
  echo "$(ts) cycle $N: drain finished after ${w}s, waiting for pods to recover"

  # Wait until nothing is at 0 ready.
  w=0
  until [ "$(down)" = "0" ]; do
    if [ "$w" -ge "$RECOVER_MAX" ]; then
      echo "$(ts) ABORT cycle $N: still at 0 ready after ${RECOVER_MAX}s -- $(downlist)"; exit 1
    fi
    sleep 20; w=$((w+20))
  done
  D=$(drifted)
  echo "$(ts) cycle $N DONE: recovered in ${w}s, drifted now $D"
done
echo "$(ts) ROLL-COMPLETE $POOL: 0 drifted after $N cycles. Pool left frozen; restore its budget."
