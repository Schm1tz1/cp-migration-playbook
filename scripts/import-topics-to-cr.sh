#!/usr/bin/env bash
#
# import-topics-to-cr.sh
#
# Generate KafkaTopic custom resources for topics that already exist in a
# Kafka cluster (for example topics created by hand with kafka-topics, or
# mirror topics created with kafka-mirrors).
#
# The script execs into a broker pod, lists non-internal topics (topics
# starting with "_" are skipped by default), reads their partition count /
# replication factor and topic-level config overrides, and writes a
# multi-document YAML file that can be applied with kubectl.
#
# Applying the generated resources makes the CFK operator "adopt" the
# existing topics; it does not recreate or delete them.
#
# Usage:
#   ./import-topics-to-cr.sh -n destination -c kafka -o imported-topics.yaml
#
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: import-topics-to-cr.sh [options]

Generate KafkaTopic CRs for non-internal topics in a Kafka cluster.
Topics starting with "_" are skipped by default.

Options:
  -n, --namespace NAME     Namespace of the Kafka cluster / broker pod and of
                           the generated KafkaTopic CRs (default: destination)
  -c, --cluster NAME       Kafka cluster name used in kafkaClusterRef
                           (default: kafka)
      --cr-namespace NAME  Namespace for the generated CRs, if different from
                           the broker namespace (default: --namespace)
  -b, --broker POD         Broker pod to exec into (default: kafka-0)
      --bootstrap ADDR     Bootstrap server used inside the pod
                           (default: localhost:9092)
  -o, --output FILE        Output file, or "-" for stdout
                           (default: imported-kafkatopics.yaml)
      --rest-class NAME    Emit kafkaRestClassRef instead of kafkaClusterRef
                           (name is looked up in the Kafka namespace)
      --exclude REGEX      Skip topics whose name matches this ERE
                           (default: ^_)
      --include REGEX      Only include topics whose name matches this ERE
  -v, --verbose            Print per-topic progress and filtering details
  -h, --help               Show this help

Examples:
  # Adopt all topics of the destination cluster
  ./import-topics-to-cr.sh -n destination -c kafka

  # Only a subset, and print to stdout
  ./import-topics-to-cr.sh -n source --include '^orders' -o -

  # Show which topics are skipped and what is generated
  ./import-topics-to-cr.sh -n destination --verbose

Notes:
  * Internal topics (__consumer_offsets, __transaction_state, ...) are always
    excluded. Topics starting with "_" (for example Confluent's _confluent-*
    topics) are skipped by default; pass --exclude '' to disable that filter.
  * Topic-level config overrides are read with kafka-configs. Broker defaults
    are intentionally not copied into the CR.
  * Import active Cluster Link mirror topics only after they have been
    promoted (or after the link has been deleted); otherwise the topics are
    read-only and the operator cannot reconcile them.
EOF
}

log()  { printf '%s\n' "$*" >&2; }
vlog() { if [[ "$VERBOSE" == true ]]; then printf '%s\n' "$*" >&2; fi; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

yaml_dq() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}

# Kubernetes object names must be DNS-1123 labels (we deliberately map dots
# and underscores to '-'). Topic names can be up to 249 chars, so truncate
# and add a hash when necessary.
sanitize_name() {
  local input=$1 out
  out=$(printf '%s' "$input" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
  [[ -z "$out" ]] && out=topic
  if (( ${#out} > 63 )); then
    out="${out:0:54}"
    out="${out%-}"
    out="$out-$(printf '%s' "$input" | sha256sum | cut -c1-8)"
  fi
  printf '%s' "$out"
}

NAMESPACE="destination"
CR_NAMESPACE=""
CLUSTER="kafka"
BROKER="kafka-0"
BOOTSTRAP="localhost:9092"
OUTPUT="imported-kafkatopics.yaml"
REST_CLASS=""
EXCLUDE_REGEX="^_"
INCLUDE_REGEX=""
VERBOSE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--namespace)     NAMESPACE=${2:?missing value for $1}; shift 2 ;;
    -c|--cluster)       CLUSTER=${2:?missing value for $1}; shift 2 ;;
    --cr-namespace)     CR_NAMESPACE=${2:?missing value for $1}; shift 2 ;;
    -b|--broker)        BROKER=${2:?missing value for $1}; shift 2 ;;
    --bootstrap)        BOOTSTRAP=${2:?missing value for $1}; shift 2 ;;
    -o|--output)        OUTPUT=${2:?missing value for $1}; shift 2 ;;
    --rest-class)       REST_CLASS=${2:?missing value for $1}; shift 2 ;;
    --exclude)          EXCLUDE_REGEX=${2?missing value for $1}; shift 2 ;;
    --include)          INCLUDE_REGEX=${2?missing value for $1}; shift 2 ;;
    -v|--verbose)       VERBOSE=true; shift ;;
    -h|--help)          usage; exit 0 ;;
    *)                  die "unknown option: $1 (use --help)" ;;
  esac
done

[[ -n "$CR_NAMESPACE" ]] || CR_NAMESPACE="$NAMESPACE"

command -v kubectl >/dev/null 2>&1 || die "kubectl not found in PATH"
kubectl get pod -n "$NAMESPACE" "$BROKER" >/dev/null 2>&1 \
  || die "pod $BROKER not found in namespace $NAMESPACE"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
META_FILE="$TMP_DIR/topics.tsv"
CFG_FILE="$TMP_DIR/configs.tsv"
: >"$META_FILE"
: >"$CFG_FILE"

log "Reading topics from $NAMESPACE/$BROKER (bootstrap $BOOTSTRAP)..."

# One exec for the topic list and topic-level config overrides.
# Output is a small custom format:
#   @@TOPIC@@<name>
#     <key>=<value> sensitive=...
# shellcheck disable=SC2016  # variables expand on the remote broker
REMOTE_SCRIPT='
set -euo pipefail
bootstrap="$1"
kafka-topics --bootstrap-server "$bootstrap" --list --exclude-internal \
  | while IFS= read -r topic; do
      case "$topic" in
        ""|__*) continue ;;
      esac
      printf "@@TOPIC@@%s\n" "$topic"
      kafka-configs --bootstrap-server "$bootstrap" \
        --entity-type topics --entity-name "$topic" --describe 2>/dev/null || true
    done
'

kubectl exec -n "$NAMESPACE" "$BROKER" -- \
  bash -c "$REMOTE_SCRIPT" _ "$BOOTSTRAP" >"$TMP_DIR/dump.txt"

# Topic metadata: partition count and replication factor.
# Header line produced by kafka-topics --describe:
#   Topic: foo<TAB>TopicId: ...<TAB>PartitionCount: 6<TAB>ReplicationFactor: 3<TAB>Configs: ...
DESCRIBE_FILE="$TMP_DIR/describe.txt"
kubectl exec -n "$NAMESPACE" "$BROKER" -- \
  kafka-topics --bootstrap-server "$BOOTSTRAP" --describe --exclude-internal \
  >"$DESCRIBE_FILE" \
  || die "failed to describe topics via $NAMESPACE/$BROKER"

awk -F'\t' '
  $1 ~ /^Topic: / {
    topic = substr($1, 8)
    partitions = ""; replicas = ""
    for (i = 2; i <= NF; i++) {
      v = $i
      if (v ~ /^PartitionCount: /)    { sub(/^PartitionCount: /, "", v);    partitions = v }
      if (v ~ /^ReplicationFactor: /) { sub(/^ReplicationFactor: /, "", v); replicas = v }
    }
    if (partitions != "" && replicas != "")
      printf "%s\t%s\t%s\n", topic, partitions, replicas
  }
' "$DESCRIBE_FILE" >"$META_FILE"

# Topic-level config overrides from the earlier dump.
awk '
  /^@@TOPIC@@/ { topic = substr($0, 10); next }
  /^[[:space:]]+[^[:space:]]+=/ {
    line = $0
    sub(/^[[:space:]]+/, "", line)
    sub(/[[:space:]]+sensitive=.*/, "", line)
    eq = index(line, "=")
    if (topic != "" && eq > 1)
      printf "%s\t%s\t%s\n", topic, substr(line, 1, eq - 1), substr(line, eq + 1)
  }
' "$TMP_DIR/dump.txt" >"$CFG_FILE"

declare -A PARTITIONS=()
declare -A REPLICAS=()
while IFS=$'\t' read -r topic partitions replicas; do
  [[ -n "$topic" ]] || continue
  PARTITIONS["$topic"]="$partitions"
  REPLICAS["$topic"]="$replicas"
done <"$META_FILE"

declare -A CONFIG_LINES=()
declare -A CONFIG_COUNT=()
while IFS=$'\t' read -r topic key value; do
  [[ -n "$topic" ]] || continue
  CONFIG_LINES["$topic"]+="$key"$'\t'"$value"$'\n'
  CONFIG_COUNT["$topic"]=$(( ${CONFIG_COUNT["$topic"]:-0} + 1 ))
done <"$CFG_FILE"

vlog "Read metadata for ${#PARTITIONS[@]} topic(s); ${#CONFIG_LINES[@]} have config overrides."

declare -A USED_NAMES=()
declare -a TOPICS=()
while IFS= read -r topic; do
  [[ -n "$topic" ]] || continue
  if [[ -z "${PARTITIONS[$topic]:-}" ]]; then
    vlog "Skipping '$topic' (no metadata from --describe)"
    continue
  fi
  if [[ -n "$INCLUDE_REGEX" ]] && ! printf '%s\n' "$topic" | grep -Eq -- "$INCLUDE_REGEX"; then
    vlog "Skipping '$topic' (does not match --include '$INCLUDE_REGEX')"
    continue
  fi
  if [[ -n "$EXCLUDE_REGEX" ]] && printf '%s\n' "$topic" | grep -Eq -- "$EXCLUDE_REGEX"; then
    vlog "Skipping '$topic' (matches --exclude '$EXCLUDE_REGEX')"
    continue
  fi
  vlog "Selected '$topic'"
  TOPICS+=("$topic")
done < <(cut -f1 "$META_FILE" | LC_ALL=C sort)

if (( ${#TOPICS[@]} == 0 )); then
  log "No matching topics found; nothing written."
  exit 0
fi

vlog "Generating KafkaTopic CRs for ${#TOPICS[@]} topic(s)."

TMP_OUT="$TMP_DIR/out.yaml"
{
  printf '# Generated by import-topics-to-cr.sh\n'
  printf '# Source: namespace=%s pod=%s bootstrap=%s\n' "$NAMESPACE" "$BROKER" "$BOOTSTRAP"
  printf '# Apply with: kubectl apply -f <this-file>\n'
} >"$TMP_OUT"

for topic in "${TOPICS[@]}"; do
  base=$(sanitize_name "$topic")
  name="$base"
  if [[ -n "${USED_NAMES[$name]:-}" ]]; then
    hash=$(printf '%s' "$topic" | sha256sum | cut -c1-8)
    name="${base:0:54}"
    name="${name%-}"
    name="$name-$hash"
    counter=2
    while [[ -n "${USED_NAMES[$name]:-}" ]]; do
      name="${base:0:50}-$hash-$counter"
      counter=$((counter + 1))
    done
  fi
  USED_NAMES["$name"]=1
  vlog "Generating KafkaTopic '$name' for topic '$topic' (partitions=${PARTITIONS[$topic]}, replicas=${REPLICAS[$topic]}, configs=${CONFIG_COUNT[$topic]:-0})"

  {
    printf -- '---\n'
    printf 'apiVersion: platform.confluent.io/v1beta1\n'
    printf 'kind: KafkaTopic\n'
    printf 'metadata:\n'
    printf '  name: %s\n' "$name"
    printf '  namespace: %s\n' "$(yaml_dq "$CR_NAMESPACE")"
    printf 'spec:\n'
    printf '  name: %s\n' "$(yaml_dq "$topic")"
    printf '  replicas: %s\n' "${REPLICAS[$topic]}"
    printf '  partitionCount: %s\n' "${PARTITIONS[$topic]}"

    if [[ -n "${CONFIG_LINES[$topic]:-}" ]]; then
      printf '  configs:\n'
      while IFS=$'\t' read -r key value; do
        [[ -n "$key" ]] || continue
        printf '    %s: %s\n' "$key" "$(yaml_dq "$value")"
      done <<<"${CONFIG_LINES[$topic]}"
    fi

    if [[ -n "$REST_CLASS" ]]; then
      printf '  kafkaRestClassRef:\n'
      printf '    name: %s\n' "$(yaml_dq "$REST_CLASS")"
      printf '    namespace: %s\n' "$(yaml_dq "$NAMESPACE")"
    else
      printf '  kafkaClusterRef:\n'
      printf '    name: %s\n' "$(yaml_dq "$CLUSTER")"
      printf '    namespace: %s\n' "$(yaml_dq "$NAMESPACE")"
    fi
  } >>"$TMP_OUT"
done

if [[ "$OUTPUT" == "-" ]]; then
  cat "$TMP_OUT"
else
  cp "$TMP_OUT" "$OUTPUT"
  log "Wrote ${#TOPICS[@]} KafkaTopic resource(s) to $OUTPUT"
fi
