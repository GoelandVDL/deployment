#!/usr/bin/env bash
# Create a SealedSecret with the key of the cluster named by $CLUSTER.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: CLUSTER=<local|dev|prod> scripts/seal-secret.sh APP NAMESPACE NAME KEY[=VALUE|=@FILE]...

Writes clusters/<cluster>/secrets/APP/NAME.sealed.yaml.
  KEY=VALUE   literal value (ends up in your shell history)
  KEY=@FILE   value read from FILE, byte for byte
  KEY         prompted for, not echoed

Set SECRET_TYPE for a typed Secret (e.g. kubernetes.io/basic-auth with keys username and
password, as the CloudNativePG roles want); the default is Opaque.

Uses the kube context "default" for local, "dev" for dev and "prod" for prod.
Set KUBE_CONTEXT to use another one.
USAGE
  exit 1
}

case "${CLUSTER:-}" in
  local) context=default ;;
  dev | prod) context=$CLUSTER ;;
  *) echo "error: set CLUSTER to local, dev or prod" >&2; usage ;;
esac
context=${KUBE_CONTEXT:-$context}
[ $# -ge 4 ] || usage

for tool in kubectl kubeseal; do
  command -v "$tool" >/dev/null || { echo "error: $tool is not installed" >&2; exit 1; }
done

app=$1 namespace=$2 name=$3
shift 3

# Values go through private files so they never show up in the process list.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

args=()
n=0
for pair in "$@"; do
  key=${pair%%=*}
  n=$((n + 1))
  case "$pair" in
    *=@*) file=${pair#*=@} ;;
    *=*) file=$tmp/$n; printf %s "${pair#*=}" >"$file" ;;
    *)
      read -rsp "$key: " value
      echo >&2
      file=$tmp/$n
      printf %s "$value" >"$file"
      ;;
  esac
  args+=("--from-file=$key=$file")
done

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
out=$root/clusters/$CLUSTER/secrets/$app/$name.sealed.yaml

kubectl create secret generic "$name" -n "$namespace" --type "${SECRET_TYPE:-Opaque}" "${args[@]}" --dry-run=client -o yaml |
  kubeseal --context "$context" --controller-namespace sealed-secrets \
    --controller-name sealed-secrets-controller -o yaml >"$tmp/sealed.yaml"

mkdir -p "$(dirname "$out")"
mv "$tmp/sealed.yaml" "$out"
echo "sealed for $CLUSTER (context $context): ${out#"$root"/}"
