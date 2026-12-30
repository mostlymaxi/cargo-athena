#!/usr/bin/env bash
# Full e2e against the kind cluster from scripts/deploy.sh:
#   cross-compile -> upload binary tarball to MinIO -> emit templates ->
#   apply WorkflowTemplates -> submit Workflow -> assert it Succeeded,
#   ran on the worker nodes, and produced the save_artifact! object.
#
# Run inside the dev shell:  nix develop -c scripts/e2e-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER=athena-e2e
NS=argo
PKG=cargo-athena-example-e2e
BIN=e2e
export ATHENA_CONFIG="$ROOT/scripts/athena.toml"
# Templates are always version-tagged (`<base>-<tag>`). Pin a fixed tag
# via the escape hatch so the whole flow is deterministic AND gate-free
# (CI runs on a detached HEAD, which would otherwise trip the off-main
# confirm). The build job (e2e.yml) sets the SAME value so the prebuilt
# tarball bakes it too. `TAG` drives the versioned WT names + S3 key.
export ATHENA_VERSION_TAG="${ATHENA_VERSION_TAG:-e2e}"
TAG="$ATHENA_VERSION_TAG"
say() { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }

for t in cargo kubectl argo mc jq; do
  command -v "$t" >/dev/null || { echo "missing '$t' — run via: nix develop -c $0"; exit 1; }
done
kubectl config use-context "kind-$CLUSTER" >/dev/null

PF=""
CREDS=""
cleanup() { [ -n "$PF" ] && kill "$PF" 2>/dev/null || true; [ -n "$CREDS" ] && rm -f "$CREDS" || true; }

# On any failure after the cluster is up, dump why: the controller's
# verdict (.status.message + per-node messages), the live Workflow,
# controller logs, and any failed pod. Without this an Argo-version
# incompatibility just shows "exit code 1" with no cause (esp. in CI).
dump_diagnostics() {
  echo
  printf '\033[1;31m== DIAGNOSTICS (e2e failed, rc=%s)\033[0m\n' "$1"
  echo "--- argo get @latest"
  argo get -n "$NS" @latest -o yaml 2>/dev/null \
    | grep -E '^(  )?(phase|message|name|displayName|templateName|type):' \
    || echo "  (no workflow / argo get failed)"
  echo "--- workflow .status.message"
  kubectl -n "$NS" get wf -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.status.message}{"\n"}{end}' 2>/dev/null \
    || echo "  (none)"
  echo "--- workflow-controller logs (tail)"
  kubectl -n "$NS" logs deploy/workflow-controller --tail=60 2>/dev/null \
    | grep -iE 'error|invalid|fail|reject|unmarshal|unknown field' \
    || echo "  (no error lines)"
  echo "--- failed pods"
  kubectl -n "$NS" get pods -l workflows.argoproj.io/workflow \
    --field-selector=status.phase=Failed -o name 2>/dev/null \
    | while read -r p; do
        echo "  $p"
        kubectl -n "$NS" describe "$p" 2>/dev/null | grep -A3 -iE 'state:|reason:|message:' | sed 's/^/    /'
      done
  printf '\033[1;31m== END DIAGNOSTICS\033[0m\n\n'
}

trap 'rc=$?; [ "$rc" -ne 0 ] && dump_diagnostics "$rc"; cleanup' EXIT

# CI builds the tarball once (build job) and reuses it across the Argo
# matrix: set ATHENA_SKIP_BUILD=1 + ATHENA_TARBALL=<path>.
TARBALL="${ATHENA_TARBALL:-$ROOT/target/athena/${BIN}.tar.gz}"
if [ "${ATHENA_SKIP_BUILD:-0}" = "1" ]; then
  say "using prebuilt tarball: $TARBALL"
else
  say "cross-compile + package (cargo athena build)"
  ( cd "$ROOT" && cargo run -q -p cargo-athena --bin cargo-athena -- athena build \
      --package "$PKG" --bin "$BIN" )
fi
test -f "$TARBALL" || { echo "missing $TARBALL"; exit 1; }

say "upload binary tarball (cargo athena publish --tarball — dogfood)"
kubectl -n "$NS" port-forward svc/minio 9000:9000 >/dev/null 2>&1 &
PF=$!
until (exec 3<>/dev/tcp/127.0.0.1/9000) 2>/dev/null; do sleep 1; done
mc alias set athena-e2e http://127.0.0.1:9000 athena athena12345 >/dev/null
# Dogfood `publish` (same key as `emit`) with a shared credentials file.
# athena.toml's endpoint is the in-cluster MinIO DNS (what pods resolve);
# AWS_ENDPOINT_URL_S3 points this runner-side upload at the port-forward.
CREDS=$(mktemp)
printf '[athena-e2e]\naws_access_key_id = athena\naws_secret_access_key = athena12345\n' > "$CREDS"
( cd "$ROOT" && env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    AWS_SHARED_CREDENTIALS_FILE="$CREDS" AWS_PROFILE=athena-e2e \
    AWS_ENDPOINT_URL_S3=http://127.0.0.1:9000 \
    cargo run -q -p cargo-athena --bin cargo-athena -- athena publish \
      --package "$PKG" --bin "$BIN" --tarball "$TARBALL" )

say "emit WorkflowTemplates + Workflow"
# --with-workflow: this script splits out the runnable Workflow doc and
# `argo submit`s it (the default emit is templates-only).
( cd "$ROOT" && cargo run -q -p cargo-athena --bin cargo-athena -- athena emit \
    --package "$PKG" --bin "$BIN" --with-workflow ) > /tmp/athena-wf.yaml

rm -f /tmp/athena-doc-*.yaml
awk 'BEGIN{n=1} /^---$/{n++; next} {print >> ("/tmp/athena-doc-" n ".yaml")}' \
  /tmp/athena-wf.yaml
: > /tmp/athena-wts.yaml
WFDOC=""
for f in /tmp/athena-doc-*.yaml; do
  if grep -qx 'kind: Workflow' "$f"; then
    WFDOC="$f"
  else
    cat "$f" >> /tmp/athena-wts.yaml
    echo '---' >> /tmp/athena-wts.yaml
  fi
done
test -n "$WFDOC" || { echo "no Workflow doc emitted"; exit 1; }

say "apply WorkflowTemplates"
kubectl apply -n "$NS" -f /tmp/athena-wts.yaml

say "submit Workflow (waits for completion)"
# `pipeline` takes an `input_blob: String`. A >128 KB literal exercises
# the controller's args-offload path and athena's
# `@/tmp/argo_arg_<i>.txt` de-reference.
BLOB_BYTES=$((200 * 1024))
PARAM_FILE=$(mktemp -t athena-params.XXXXXX.yaml)
{
  printf 'input_blob: "'
  head -c "$BLOB_BYTES" /dev/zero | tr '\0' x
  printf '"\n'
} > "$PARAM_FILE"
argo submit -n "$NS" --wait --log --parameter-file "$PARAM_FILE" "$WFDOC"
rm -f "$PARAM_FILE"

say "assertions"
PHASE=$(argo get -n "$NS" @latest -o json | jq -r '.status.phase')
echo "phase: $PHASE"
[ "$PHASE" = "Succeeded" ] || { echo "FAIL: workflow phase $PHASE"; exit 1; }

NODES=$(kubectl -n "$NS" get pods -l workflows.argoproj.io/workflow \
  --no-headers -o custom-columns=N:.spec.nodeName | sort -u)
echo "pod nodes:"; echo "$NODES" | sed 's/^/  /'
if [ "${ATHENA_E2E_SINGLE:-0}" = "1" ]; then
  echo "single-node mode: skipping worker/control placement assertion"
else
  if grep -qx "${CLUSTER}-control-plane" <<< "$NODES"; then
    echo "FAIL: a workflow pod ran on the control node"; exit 1
  fi
  grep -q "${CLUSTER}-worker" <<< "$NODES" || {
    echo "FAIL: no workflow pod ran on a worker"; exit 1; }
fi

# save_artifact!("result-note", …) pushes to the exact S3 key from the
# port's s3{} block (athena.toml repo), i.e. bucket root key "result-note".
if mc stat athena-e2e/athena-artifacts/result-note >/dev/null 2>&1; then
  echo "save_artifact! object found in MinIO (key: result-note)"
else
  echo "FAIL: save_artifact! object not found at athena-artifacts/result-note"
  exit 1
fi

say "feature-matrix assertions"
# The mega pipeline Succeeding already proves every feature ran; these
# assert the *observable effect* of the trickier ones from pod logs.
WF=$(argo get -n "$NS" @latest -o json | jq -r '.metadata.name')
# One `kubectl logs` per pod: ~1s vs ~19s for a throttled `argo logs`.
LOGS=$(kubectl -n "$NS" get pods -l "workflows.argoproj.io/workflow=$WF" -o name \
  | xargs -P 8 -I{} kubectl -n "$NS" logs {} -c main)
need() { # need <grep-regex> <feature label>
  # Here-string, not a pipe: under pipefail an early `grep -q` exit
  # SIGPIPEs the writer and a match reads as a miss.
  if grep -qE "$1" <<< "$LOGS"; then
    echo "ok: $2"
  else
    echo "FAIL: $2 — expected /$1/ in workflow logs"; exit 1
  fi
}
need 'echo:nested'                 "nested call (note(echo(..)))"
# fan_out matrix: the OK lines print only AFTER an in-container
# assert_eq! against the exact decoded Rust value — a mis-encoded
# aggregate panics the pod (workflow Error), no quote/format ambiguity.
need 'OK summarize'                "fan_out aggregate: Vec<String> (scalar row)"
need 'OK sum_lens'                 "fan_out aggregate: Vec<i64> (scalar row)"
need 'OK count_true'               "fan_out aggregate: Vec<bool> (scalar row)"
need 'OK collect_bags'             "fan_out aggregate: Vec<Bag> (struct row)"
need 'OK flatten_bags'             "fan_out aggregate: Vec<Vec<Bag>> (array row)"
need 'OK expect_empty'             "fan_out over [] aggregates to []"
need 'OK expect_fan_ok'            "continue_on fan_out: all-success => Ok(full vec)"
need 'OK expect_fan_err partial status=Failed' "continue_on fan_out: one failed element => Err (all-or-nothing)"
need 'OK expect_fan_err allfail status=Failed' "continue_on fan_out: all elements failed => Err"
need 'OK expect_err status=Failed' "continue_on task: failure => Err{status,exit_code}"
need 'finalize:ok'                 "continue_on task: success => Ok(value)"
need 'OK check_hook'               "hook arg from a non-ancestor task"
need 'OK check_nested steps-child' "nested steps child: fan_out + continue_on"
need 'OK check_nested dag-child'   "nested dag child: fan_out + continue_on"
need 'OK check_nested if-arm'      "if arm: fan_out + continue_on"
need 'note:L4'                     "value-if + statement-if (chose left(4))"
need 'id=abc'                      "struct-field access (m.id)"
need 'tagged image busybox:1.36-musl' "image injection (busybox: + tag)"
need 'read e2e-note = payload-42'  "save_artifact! -> load_artifact! roundtrip"
need "OK verify_input_blob $BLOB_BYTES bytes" "workflow-input arg (args-offload path)"
need 'cleanup ran'                 "on_exit_if_root + per-task .on_exit"

# #[workflow(node_selector=…)] must cascade onto every task pod.
SEL=$(kubectl -n "$NS" get pods -l "workflows.argoproj.io/workflow=$WF" \
  -o jsonpath='{.items[0].spec.nodeSelector.kubernetes\.io/arch}' 2>/dev/null)
if [ "$SEL" = "amd64" ]; then
  echo "ok: node_selector cascaded onto task pods (kubernetes.io/arch=amd64)"
else
  echo "FAIL: node_selector not on pods (got '$SEL')"; exit 1
fi

# #[container(labels=…)]: one literal + one injected label on the pod.
LBL=$(kubectl -n "$NS" get pods \
  -l "workflows.argoproj.io/workflow=$WF,athena-e2e/kind=tagged,athena-e2e/tag=v1.36-musl" \
  --no-headers 2>/dev/null | wc -l)
if [ "$LBL" -ge 1 ]; then
  echo "ok: container labels on pod (literal + injected)"
else
  echo "FAIL: container labels not on the tagged pod"; exit 1
fi

# pod_*_if_root: the root's podMetadata is on EVERY pod, including the
# nested pipeline_steps pods (whose own podMetadata must stay inert).
pods_n() { kubectl -n "$NS" get pods -l "$1" --no-headers 2>/dev/null | wc -l; }
ALL=$(pods_n "workflows.argoproj.io/workflow=$WF")
ROOTED=$(pods_n "workflows.argoproj.io/workflow=$WF,athena-e2e/root=pipeline,!athena-e2e/tier")
ANN=$(kubectl -n "$NS" get pods -l "workflows.argoproj.io/workflow=$WF" -o json \
  | jq '[.items[] | select(.metadata.annotations["athena-e2e/root"] == "pipeline")] | length')
if [ "$ALL" -gt 0 ] && [ "$ROOTED" = "$ALL" ] && [ "$ANN" = "$ALL" ]; then
  echo "ok: pod_labels_if_root + pod_annotations_if_root on all $ALL pods"
else
  echo "FAIL: pod_*_if_root: $ROOTED labeled, $ANN annotated, of $ALL pods"; exit 1
fi

say "CLI gate: submit (kube path)"
# `cargo athena submit` against the kube API (kubeconfig current-context
# = this kind cluster). Templates already applied above. Its binary
# check uses env keys via the port-forward (publish used the file).
SUBWF=$( cd "$ROOT" && AWS_ACCESS_KEY_ID=athena AWS_SECRET_ACCESS_KEY=athena12345 \
  AWS_ENDPOINT_URL_S3=http://127.0.0.1:9000 cargo run -q -p cargo-athena --bin cargo-athena -- \
  athena submit -w cargo-athena-example-e2e-finalize-wf \
  --package "$PKG" --bin "$BIN" -n "$NS" -y \
  2>/dev/null | tail -1 )
echo "submit created: $SUBWF"
[ -n "$SUBWF" ] || { echo "FAIL: submit printed no workflow name"; exit 1; }
argo wait -n "$NS" "$SUBWF" >/dev/null 2>&1 || true
SUBPHASE=$(argo get -n "$NS" "$SUBWF" -o json 2>/dev/null | jq -r '.status.phase')
[ "$SUBPHASE" = "Succeeded" ] || {
  echo "FAIL: submitted workflow $SUBWF phase=$SUBPHASE"; exit 1; }
echo "ok: submit -> $SUBWF Succeeded"

say "submit pipeline_steps (#[workflow(steps)]) — live steps-mode assertion"
# Macro/golden tests pin the emit shape; this asserts Argo actually
# accepts the `steps:` template + cross-step `{{steps.X.outputs.…}}`
# refs on a live cluster across the Argo version matrix.
STEPSWF=$( cd "$ROOT" && cargo run -q -p cargo-athena --bin cargo-athena -- \
  athena submit -w cargo-athena-example-e2e-pipeline-steps -a tier=gold \
  --package "$PKG" --bin "$BIN" -n "$NS" --skip-binary-check -y \
  2>/dev/null | tail -1 )
echo "submit created: $STEPSWF"
[ -n "$STEPSWF" ] || { echo "FAIL: steps submit printed no workflow name"; exit 1; }
argo wait -n "$NS" "$STEPSWF" >/dev/null 2>&1 || true
STEPSPHASE=$(argo get -n "$NS" "$STEPSWF" -o json 2>/dev/null | jq -r '.status.phase')
[ "$STEPSPHASE" = "Succeeded" ] || {
  echo "FAIL: pipeline_steps $STEPSWF phase=$STEPSPHASE"; exit 1; }
echo "ok: pipeline_steps -> $STEPSWF Succeeded"
SALL=$(pods_n "workflows.argoproj.io/workflow=$STEPSWF")
STIER=$(pods_n "workflows.argoproj.io/workflow=$STEPSWF,athena-e2e/root=steps,athena-e2e/tier=gold")
if [ "$SALL" -gt 0 ] && [ "$STIER" = "$SALL" ]; then
  echo "ok: pod_labels_if_root as root (injected tier=gold) on all $SALL pods"
else
  echo "FAIL: pipeline_steps pod_labels_if_root on $STIER of $SALL pods"; exit 1
fi

say "single-arch tarball probe (resubmit one e2e step against a 1-entry tarball)"
# Argo's executor `unpack` (`workflow/executor/executor.go:1177-1218`,
# v4.0.5) RENAMES a tarball's single top-level entry to the artifact
# path — instead of extracting INTO it. Our `cargo-athena/src/
# tarball.rs::create` wraps every entry under `bin/`, so the rename
# hits that subdir → `/athena/bin` stays a directory in BOTH single-
# and multi-entry cases. This probe asserts the single-arch case still
# works on a real cluster: repack the already-built multi-arch tarball
# down to ONE top-level entry, overwrite the same MinIO key (main e2e
# is done — side effects are fine), and resubmit one #[container]
# already applied above (`cleanup` — smallest, no I/O). Phase=Succeeded
# means the bootstrap found `/athena/bin/app-<triple>` (the fix held);
# the regression mode is the container failing with
# `chmod: /athena/bin/app-<triple>: Not a directory`.
STAGE=$(mktemp -d -t athena-single.XXXXXX)
tar -xzf "$TARBALL" -C "$STAGE"
find "$STAGE/bin" -mindepth 1 ! -name 'app-x86_64-unknown-linux-musl' -delete
SINGLE_TB="$STAGE/single.tar.gz"
tar -czf "$SINGLE_TB" -C "$STAGE" bin/app-x86_64-unknown-linux-musl
# Overwrite the EXACT key the `cleanup` WT pulls from: {pkg}/<tag>/{bin}.
mc cp "$SINGLE_TB" "athena-e2e/athena-artifacts/${PKG}/${TAG}/${BIN}.tar.gz" >/dev/null
PROBE=$(argo submit -n "$NS" --wait -o name \
  --from "workflowtemplate/cargo-athena-example-e2e-cleanup-${TAG}" | head -1)
PROBE_PHASE=$(argo get -n "$NS" "$PROBE" -o json | jq -r '.status.phase')
[ "$PROBE_PHASE" = "Succeeded" ] || { echo "FAIL: single-arch probe $PROBE phase=$PROBE_PHASE"; exit 1; }
echo "ok: single-arch probe $PROBE Succeeded"
rm -rf "$STAGE"

say "S3 over OIDC (use_sdk_creds, no Secret)"
# This cluster issues the token and MinIO is the STS. The podSpecPatch
# does what the EKS webhook does for an annotated ServiceAccount. MinIO
# derives the role ARN from its client id. Last phase: it re-applies the
# templates without keys.
OIDC_TOML=$(mktemp -t athena-oidc.XXXXXX.toml)
sed -e '/^access_key_secret/d' -e 's/^secret_key_secret.*/use_sdk_creds = true/' \
  "$ATHENA_CONFIG" > "$OIDC_TOML"
( cd "$ROOT" && ATHENA_CONFIG="$OIDC_TOML" cargo run -q -p cargo-athena --bin cargo-athena -- \
    athena emit --package "$PKG" --bin "$BIN" ) | kubectl apply -n "$NS" -f - >/dev/null
rm -f "$OIDC_TOML"
# `read-note` must find the object that this run saves.
mc rm athena-e2e/athena-artifacts/e2e-note >/dev/null
OIDCWF=$(argo submit -n "$NS" -o name - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Workflow
metadata: { generateName: athena-oidc- }
spec:
  entrypoint: main
  podSpecPatch: |
    volumes:
      - name: oidc-token
        projected: { sources: [{ serviceAccountToken: { audience: sts.amazonaws.com, path: token } }] }
    initContainers:
      - name: init
        env: &env
          - { name: AWS_ROLE_ARN, value: "arn:minio:iam:::role/oxnUw3DAuQF1uggjXGxI2AmW8IA" }
          - { name: AWS_WEB_IDENTITY_TOKEN_FILE, value: /var/run/athena-oidc/token }
          - { name: AWS_ENDPOINT_URL_STS, value: "http://minio.$NS.svc.cluster.local:9000" }
        volumeMounts: &mounts
          - { name: oidc-token, mountPath: /var/run/athena-oidc }
    containers:
      - { name: wait, env: *env, volumeMounts: *mounts }
  templates:
    - name: main
      steps:
        - - name: save
            templateRef: { name: $PKG-seed-note-$TAG, template: $PKG-seed-note }
        - - name: load
            templateRef: { name: $PKG-read-note-$TAG, template: $PKG-read-note }
            arguments: { parameters: [{ name: _after, value: '""' }] }
EOF
)
argo wait -n "$NS" "$OIDCWF" >/dev/null 2>&1 || true
OIDCPHASE=$(argo get -n "$NS" "$OIDCWF" -o json | jq -r '.status.phase')
[ "$OIDCPHASE" = "Succeeded" ] || { echo "FAIL: OIDC workflow $OIDCWF phase=$OIDCPHASE"; exit 1; }
echo "ok: binary, save_artifact! and load_artifact! over OIDC ($OIDCWF)"

say "PASS — full e2e green"
