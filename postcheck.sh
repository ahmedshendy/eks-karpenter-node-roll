#!/usr/bin/env bash
# postcheck.sh <cluster> [baseline-dir]
#
# READ-ONLY checks to run after an EKS version hop, at the end of the hop day and again
# after a full day of traffic. Nothing here changes the cluster. It compares the cluster
# with the baselines precheck.sh saved; for the diffs, no output means identical.
#
#   cluster       EKS cluster name, e.g. prod
#   baseline-dir  directory precheck.sh wrote (default ./baseline-<cluster>)
#
# Requires: aws CLI, kubectl (current context pointing at the cluster, or KUBE_CONTEXT), jq.

set -u

CLUSTER="${1:?usage: postcheck.sh <cluster> [baseline-dir]}"
DIR="${2:-./baseline-$CLUSTER}"
K="kubectl${KUBE_CONTEXT:+ --context $KUBE_CONTEXT}"
[ -d "$DIR" ] || { echo "baseline dir $DIR not found; run precheck.sh first" >&2; exit 1; }

echo "== Control plane and every add-on: new version, ACTIVE"
aws eks describe-cluster --name "$CLUSTER" --query 'cluster.[version,status,platformVersion]' --output text
for a in $(aws eks list-addons --cluster-name "$CLUSTER" --query 'addons[]' --output text); do
  aws eks describe-addon --cluster-name "$CLUSTER" --addon-name "$a" \
    --query 'addon.[addonName,addonVersion,status]' --output text
done

echo "== Nodes: one kubelet version, all Ready"
$K get nodes --no-headers | awk '{print $2, $5}' | sort | uniq -c

echo "== Karpenter: nothing drifted, nothing stuck deleting"
$K get nodeclaims -o jsonpath='{range .items[*]}{.metadata.name}{" drifted="}{.status.conditions[?(@.type=="Drifted")].status}{" deleting="}{.metadata.deletionTimestamp}{"\n"}{end}' \
  | grep -E 'drifted=True|deleting=[^ ]' || echo "none"

echo "== Budgets back exactly as saved (no output = identical)"
$K get nodepools -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.disruption.budgets}{"\n"}{end}' \
  | diff "$DIR/budgets-before.txt" -

echo "== DaemonSets not fully ready (no output = good)"
$K get ds -A --no-headers | awk '$3!=$5 || $3!=$7'

echo "== Deployments at 0 ready vs baseline (no output = good)"
$K get deploy -A --no-headers | awk '$3 ~ /^0\/[1-9]/ {print $1"/"$2}' | diff "$DIR/zero-ready-before.txt" -

echo "== StatefulSets not fully ready (no output = good)"
$K get sts -A --no-headers | awk '{split($3,r,"/"); if (r[1]!=r[2]) print $1"/"$2, $3}'

echo "== Autoscalers that cannot read their metric: now vs baseline"
echo "now $($K get hpa -A --no-headers | grep -c '<unknown>')  before $(cat "$DIR/hpa-unknown-before.txt" 2>/dev/null || echo '?')"

echo "== Prometheus and Alertmanager: READY equals DESIRED"
$K get prometheus,alertmanager -A 2>/dev/null || echo "(no prometheus-operator CRDs)"

echo "== coredns: full count, spread across zones, errors in the last 15 minutes"
$K -n kube-system get deploy coredns
for n in $($K -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].spec.nodeName}'); do
  $K get node "$n" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}'
done | sort | uniq -c
echo "errors: $($K -n kube-system logs -l k8s-app=kube-dns --since=15m --prefix | grep -cE 'SERVFAIL|\[ERROR\]')"

echo "== Argo CD sync/health counts vs baseline (no output = identical)"
$K get applications -A -o json 2>/dev/null \
  | jq -r '.items[] | "\(.status.sync.status) \(.status.health.status)"' | sort | uniq -c \
  | diff "$DIR/argocd-before.txt" - || true

echo "== Controller logs: API errors in the last hour (set CONTROLLERS=\"ns/deploy ...\")"
for c in ${CONTROLLERS:-cert-manager/cert-manager}; do
  echo "$c: $($K -n "${c%%/*}" logs "deploy/${c#*/}" --since=1h 2>/dev/null | grep -ciE 'error|forbidden|no matches for kind')"
done

echo "== Storage: claims not Bound (no output = good)"
$K get pvc -A --no-headers | awk '$3!="Bound"'
