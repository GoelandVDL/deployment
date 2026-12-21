#!/usr/bin/env bash
#
# get_k8s_dev_token.sh
# Read GOELAND_DEV_TOKEN (auth mode "dev") from the Secret of the goeland-poc app and put it on the
# clipboard.
#
#   scripts/get_k8s_dev_token.sh                  # copy it to the clipboard
#   TOKEN=$(scripts/get_k8s_dev_token.sh -p)      # print it instead (scripts, curl)
#   scripts/get_k8s_dev_token.sh -c dev           # another cluster's kube context
#
# Usage: get_k8s_dev_token.sh [-n namespace] [-s secret] [-c kube-context] [-p]
#   -n  namespace of the deployment      (default: goeland-poc)
#   -s  Secret holding GOELAND_DEV_TOKEN (default: goeland-poc-secrets)
#   -c  kube context                     (default: the current one, or KUBE_CONTEXT)
#   -p  print the token on stdout instead of copying it
set -euo pipefail

usage() {
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}" >&2
  exit "${1:-1}"
}

namespace=goeland-poc
secret=goeland-poc-secrets
context=${KUBE_CONTEXT:-}
print=false

while getopts 'n:s:c:ph' opt; do
  case "$opt" in
    n) namespace=$OPTARG ;;
    s) secret=$OPTARG ;;
    c) context=$OPTARG ;;
    p) print=true ;;
    h) usage 0 ;;
    *) usage 1 ;;
  esac
done

command -v kubectl >/dev/null || { echo "error: kubectl is not installed" >&2; exit 1; }

kubectl_args=(-n "$namespace")
if [[ -n "$context" ]]; then
  kubectl_args+=(--context "$context")
fi

if ! encoded=$(kubectl "${kubectl_args[@]}" get secret "$secret" -o jsonpath='{.data.GOELAND_DEV_TOKEN}' 2>&1); then
  echo "error: cannot read secret $secret in namespace $namespace: $encoded" >&2
  exit 1
fi
if [[ -z "$encoded" ]]; then
  echo "error: secret $secret has no GOELAND_DEV_TOKEN (is the deployment in auth mode dev?)" >&2
  exit 1
fi

if [[ "$print" == true ]]; then
  printf %s "$encoded" | base64 -d
  # A newline only for a person reading the terminal, never inside $(...).
  if [[ -t 1 ]]; then echo; fi
  exit 0
fi

# Copy: the first clipboard tool found.
for tool in "wl-copy" "xclip -selection clipboard" "xsel --clipboard --input" "pbcopy"; do
  read -r -a clip <<<"$tool"
  if command -v "${clip[0]}" >/dev/null; then
    printf %s "$encoded" | base64 -d | "${clip[@]}"
    echo "dev token of $secret (namespace $namespace) copied to the clipboard" >&2
    exit 0
  fi
done
echo "error: no clipboard tool (wl-copy, xclip, xsel, pbcopy); use -p to print the token" >&2
exit 1
