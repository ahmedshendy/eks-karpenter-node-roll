#!/usr/bin/env bash
# roll-watch.sh <old-kubelet-version-prefix>     e.g. roll-watch.sh v1.34
#
# Read-only watcher for the node roll after a Kubernetes version upgrade. Every two
# minutes it prints one line when something changed, and exits with an alert when a
# stop rule trips:
#
#   * pods Pending for more than 5 minutes (DaemonSet pods excluded), seen for 12 minutes
#   * more Deployments at 0 ready than MAX_ZERO_READY
#   * no node left the old version for STALL_MIN minutes
#
# Exit codes: 0 = every old node is gone, 2 = a stop rule tripped.
# When it alerts, freeze the pools first, then investigate.
#
# Set STALL_MIN above your longest terminationGracePeriodSeconds. Pods that ignore
# SIGTERM hold a drain for the whole grace period; with one-hour grace periods, a
# 50-minute stall rule fires on a healthy roll.
#
# Requires: kubectl, jq, GNU date.
#
# Environment:
#   KUBE_CONTEXT    kube context to use (default: current context)
#   INTERVAL        seconds between checks (default 120)
#   MAX_ZERO_READY  Deployments allowed at 0 ready (default 20)
#   STALL_MIN       minutes without node progress before alerting (default 70)
#   PENDING_MIN     minutes of Pending pods before alerting (default 12)

set -u

OLD="${1:?usage: roll-watch.sh <old-kubelet-version-prefix, e.g. v1.34>}"
K="kubectl${KUBE_CONTEXT:+ --context $KUBE_CONTEXT}"
INTERVAL="${INTERVAL:-120}"
MAX_ZERO_READY="${MAX_ZERO_READY:-20}"
STALL_MIN="${STALL_MIN:-70}"
PENDING_MIN="${PENDING_MIN:-12}"

stall_checks=$(( STALL_MIN * 60 / INTERVAL ))
pending_checks=$(( PENDING_MIN * 60 / INTERVAL ))
pend=0; stuck=0; last=""; prev_old=""

while :; do
  # Nodes still on the old version, counted per Karpenter pool.
  old=$($K get nodes -o json | jq -r --arg v "$OLD" '
    [.items[] | select(.status.nodeInfo.kubeletVersion | startswith($v))
     | .metadata.labels["karpenter.sh/nodepool"] // "unmanaged"]
    | group_by(.) | map("\(.[0])=\(length)") | join(" ")')

  zero=$($K get deploy -A -o json | jq '[.items[] | select((.spec.replicas//0)>0 and (.status.readyReplicas//0)==0)] | length')

  cutoff=$(date -u -d '-5 min' +%FT%TZ)
  pending=$($K get pods -A --field-selector=status.phase=Pending -o json | jq --arg t "$cutoff" '
    [.items[] | select((.metadata.ownerReferences[0].kind // "") != "DaemonSet"
                       and .metadata.creationTimestamp < $t)] | length')

  crash=$($K get pods -A --no-headers | awk '$4=="CrashLoopBackOff"' | wc -l)

  line="old=[$old] zero-ready=$zero pending>5m=$pending crashloop=$crash"
  [ "$line" != "$last" ] && echo "$(date +%H:%M) $line"
  last="$line"

  [ -z "$old" ] && { echo "$(date +%H:%M) ALL OLD NODES GONE"; exit 0; }

  if [ "$pending" -gt 0 ]; then pend=$((pend+1)); else pend=0; fi
  [ "$pend" -ge "$pending_checks" ] && { echo "ALERT: pods Pending for ${PENDING_MIN} min"; exit 2; }

  [ "$zero" -gt "$MAX_ZERO_READY" ] && { echo "ALERT: $zero Deployments at 0 ready"; exit 2; }

  if [ "$old" = "$prev_old" ]; then stuck=$((stuck+1)); else stuck=0; fi
  prev_old="$old"
  [ "$stuck" -ge "$stall_checks" ] && { echo "ALERT: no node progress for ${STALL_MIN} min"; exit 2; }

  sleep "$INTERVAL"
done
