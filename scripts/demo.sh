#!/usr/bin/env bash
# One command to get ready for the demo: login check, kubeconfig, health summary, and port-forwards.
#
#   scripts/demo.sh start    connect everything and start the port-forwards (default)
#   scripts/demo.sh status   show what is running and answer each URL with an HTTP code
#   scripts/demo.sh creds    print the Argo CD admin password (NOT printed by "start": screen sharing)
#   scripts/demo.sh open     open the pages in the Windows browser (WSL)
#   scripts/demo.sh stop     stop the port-forwards
#
# URLs after "start":
#   Argo CD   https://localhost:8080      (user admin, password: "creds")
#   Jenkins   http://localhost:8081       (user admin, password: the TF_VAR_jenkins_admin_password you chose)
#   Demo amd64 http://localhost:8082      (pod on the x86 node)
#   Demo arm64 http://localhost:8083      (pod on the Graviton node)

set -u

CLUSTER=arc-training
REGION=eu-north-1
PIDFILE="${XDG_RUNTIME_DIR:-/tmp}/eks-arc-demo-portforwards.pids"
LOGDIR="${XDG_RUNTIME_DIR:-/tmp}/eks-arc-demo-logs"

ARGO_PORT=8080
JENKINS_PORT=8081
DEMO_AMD64_PORT=8082
DEMO_ARM64_PORT=8083

# Same identity rules as scripts/run.sh: the "tf" profile reads the "aws login" session.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
export AWS_PROFILE="${AWS_PROFILE:-tf}"
export AWS_REGION="$REGION"

say() { printf '\n== %s\n' "$*"; }

ensure_login() {
  if ! aws sts get-caller-identity >/dev/null 2>&1; then
    echo "AWS sign-in not valid: starting 'aws login' (approve it in the browser)"
    AWS_PROFILE=default aws login --profile default || true
  fi
  if ! aws sts get-caller-identity >/dev/null 2>&1; then
    echo "Still not signed in. Run: aws login --profile default" >&2
    exit 1
  fi
}

# Start one background port-forward and remember its process id.
#   pf <label> <namespace> <target> <local port> <remote port>
pf() {
  local label="$1" ns="$2" target="$3" lport="$4" rport="$5"
  mkdir -p "$LOGDIR"
  # A forward started by hand earlier (or a previous run) may already own the port.
  if ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$lport\$"; then
    echo "  $label: port $lport is already in use (an existing port-forward?), skipped"
    return 0
  fi
  nohup kubectl -n "$ns" port-forward "$target" "$lport:$rport" >"$LOGDIR/$label.log" 2>&1 &
  echo "$! $label $lport" >>"$PIDFILE"
  echo "  $label -> localhost:$lport  ($ns/$target)"
}

stop_all() {
  if [ -f "$PIDFILE" ]; then
    while read -r pid label _; do
      kill "$pid" 2>/dev/null && echo "stopped $label (pid $pid)"
    done <"$PIDFILE"
    rm -f "$PIDFILE"
  else
    echo "no port-forwards recorded"
  fi
}

# Which architecture does the node of this pod have?
pod_arch() {
  local node
  node=$(kubectl -n demo get pod "$1" -o jsonpath='{.spec.nodeName}')
  kubectl get node "$node" -o jsonpath='{.metadata.labels.kubernetes\.io/arch}'
}

http_code() { curl -sk -o /dev/null -m 5 -w '%{http_code}' "$1" || true; }

show_status() {
  say "Port-forwards"
  if [ -f "$PIDFILE" ]; then
    while read -r pid label lport; do
      if kill -0 "$pid" 2>/dev/null; then st=running; else st=DEAD; fi
      printf '  %-12s localhost:%-5s %s\n' "$label" "$lport" "$st"
    done <"$PIDFILE"
  else
    echo "  none (run: scripts/demo.sh start)"
  fi
  say "HTTP check (any code except 000 means the tunnel works)"
  printf '  argocd      %s\n' "$(http_code "https://localhost:$ARGO_PORT")"
  printf '  jenkins     %s\n' "$(http_code "http://localhost:$JENKINS_PORT/login")"
  printf '  demo amd64  %s\n' "$(http_code "http://localhost:$DEMO_AMD64_PORT")"
  printf '  demo arm64  %s\n' "$(http_code "http://localhost:$DEMO_ARM64_PORT")"
}

start_all() {
  ensure_login
  say "Connecting kubectl to $CLUSTER"
  aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null || exit 1

  say "Cluster health"
  kubectl get nodes -L kubernetes.io/arch,karpenter.sh/nodepool
  echo
  kubectl -n argocd get applications
  echo
  echo "Pods not Running or Completed (should be empty):"
  kubectl get pods -A --no-headers | grep -vE 'Running|Completed' || echo "  none"

  say "Starting port-forwards"
  stop_all >/dev/null 2>&1
  pf argocd  argocd  svc/argocd-server "$ARGO_PORT" 443
  pf jenkins jenkins svc/jenkins       "$JENKINS_PORT" 8080

  # The demo has 2 pods, one per CPU architecture: forward each to its own port.
  local found_amd64=0 found_arm64=0 p
  for p in $(kubectl -n demo get pods -o name | sed 's|pod/||'); do
    case "$(pod_arch "$p")" in
      amd64) pf demo-amd64 demo "pod/$p" "$DEMO_AMD64_PORT" 80; found_amd64=1 ;;
      arm64) pf demo-arm64 demo "pod/$p" "$DEMO_ARM64_PORT" 80; found_arm64=1 ;;
    esac
  done
  [ "$found_amd64" = 1 ] || echo "  WARNING: no demo pod on an amd64 node"
  [ "$found_arm64" = 1 ] || echo "  WARNING: no demo pod on an arm64 node"

  sleep 3
  show_status
  cat <<EOF

Open:
  Argo CD    https://localhost:$ARGO_PORT       (accept the certificate warning; password: scripts/demo.sh creds)
  Jenkins    http://localhost:$JENKINS_PORT
  Demo x86   http://localhost:$DEMO_AMD64_PORT
  Demo Arm   http://localhost:$DEMO_ARM64_PORT
Stop everything with: scripts/demo.sh stop
EOF
}

case "${1:-start}" in
  start)  start_all ;;
  stop)   stop_all ;;
  status) show_status ;;
  creds)
    ensure_login
    aws eks update-kubeconfig --name "$CLUSTER" --region "$REGION" >/dev/null || exit 1
    printf 'Argo CD admin password: '
    kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
    echo
    echo "Jenkins: user admin, password = the TF_VAR_jenkins_admin_password you set for Terraform"
    ;;
  open)
    for u in "https://localhost:$ARGO_PORT" "http://localhost:$JENKINS_PORT" "http://localhost:$DEMO_AMD64_PORT" "http://localhost:$DEMO_ARM64_PORT"; do
      explorer.exe "$u" 2>/dev/null || wslview "$u" 2>/dev/null || echo "open manually: $u"
    done
    ;;
  *) echo "usage: scripts/demo.sh [start|stop|status|creds|open]" >&2; exit 2 ;;
esac
