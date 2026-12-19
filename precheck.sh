#!/usr/bin/env bash
# precheck.sh <cluster> <target-version> [baseline-dir]
#
# READ-ONLY go/no-go checks to run before an EKS version hop. Nothing here changes the
# cluster: it only reads, and saves baselines into a local directory for postcheck.sh.
#
#   cluster         EKS cluster name, e.g. prod
#   target-version  Kubernetes version you are moving to, e.g. 1.35
#   baseline-dir    where to save baselines (default ./baseline-<cluster>)
#
# Requires: aws CLI, kubectl (current context pointing at the cluster, or KUBE_CONTEXT),
# Karpenter v1 (NodePool / NodeClaim).

set -u

CLUSTER="${1:?usage: precheck.sh <cluster> <target-version> [baseline-dir]}"
TARGET="${2:?usage: precheck.sh <cluster> <target-version> [baseline-dir]}"
DIR="${3:-./baseline-$CLUSTER}"
K="kubectl${KUBE_CONTEXT:+ --context $KUBE_CONTEXT}"
mkdir -p "$DIR"

echo "== EKS insights for $TARGET (all must be PASSING)"
aws eks list-insights --cluster-name "$CLUSTER" --filter "kubernetesVersions=$TARGET" \
  --query 'insights[].[name,insightStatus.status]' --output table

echo "== Nodes: one kubelet version, all Ready"
$K get nodes --no-headers | awk '{print $2, $5}' | sort | uniq -c

echo "== Karpenter: nothing drifted, nothing stuck deleting"
$K get nodeclaims -o jsonpath='{range .items[*]}{.metadata.name}{" drifted="}{.status.conditions[?(@.type=="Drifted")].status}{" deleting="}{.metadata.deletionTimestamp}{"\n"}{end}' \
  | grep -E 'drifted=True|deleting=[^ ]' || echo "none"

echo "== Baselines saved in $DIR"
$K get nodepools -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.disruption.budgets}{"\n"}{end}' > "$DIR/budgets-before.txt"
$K get deploy -A --no-headers | awk '$3 ~ /^0\/[1-9]/ {print $1"/"$2}' > "$DIR/zero-ready-before.txt"
$K get hpa -A --no-headers | grep -c '<unknown>' > "$DIR/hpa-unknown-before.txt"
$K get applications -A -o json 2>/dev/null \
  | jq -r '.items[] | "\(.status.sync.status) \(.status.health.status)"' | sort | uniq -c > "$DIR/argocd-before.txt"
wc -l "$DIR"/budgets-before.txt "$DIR"/zero-ready-before.txt

echo "== Drain blockers: PDBs that allow zero disruptions"
$K get pdb -A -o jsonpath='{range .items[?(@.status.disruptionsAllowed==0)]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'

echo "== Pinned pods: do-not-disrupt, and the node each one is on"
$K get pods -A -o jsonpath='{range .items[?(@.metadata.annotations.karpenter\.sh/do-not-disrupt=="true")]}{.metadata.namespace}/{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}'

cat <<'EOF'
== The plan is predictable (not run by this script)
Run your targeted plan yourself and compare the summary with what you wrote down:
  terraform plan -target=<cluster> -target=<node group> -target=<kube-proxy> -out=hop.tfplan
  terraform show -no-color hop.tfplan | grep -E '^\s+# |^Plan:'
EOF
