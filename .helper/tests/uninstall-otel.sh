#!/usr/bin/env bash
# 离线回归。读取真实文档代码块，集群操作全部由本地函数模拟。
set -eo pipefail
cd "$(dirname "$0")/../.."
FRAMEWORK_ROOT=${FRAMEWORK_ROOT:-$PWD/../docs-runme-tests}
source docs/en/uninstalling/runme-test_uninstalling-opentelemetry.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
: > "$work/actions"
runme() {
    [[ "$1" == print ]] || return 1
    command runme "$@"
}
kubectl() {
    case "$*" in
        "get instrumentation --all-namespaces -o json") echo '{"items":[]}' ;;
        "get opentelemetrycollector --all-namespaces -o json")
            echo 'groups: cannot find name for group ID 65532' >&2
            [[ "$data" != denied ]] || return 1
            printf '%s\r\n' "$data" ;;
        delete*)
            echo "$*" >> "$work/actions"
            echo 'resource deleted' ;;
        *) return 1 ;;
    esac
}
SKIP_OPERATOR_AND_CRDS=true
data='{"items":[]}'
test_uninstalling_opentelemetry
for data in denied '{}' '{"items":[{}]}' 'NAMESPACE NAME'; do
    if test_uninstalling_opentelemetry; then exit 1; fi
done
[[ ! -s "$work/actions" ]]
data='{"items":[{"metadata":{"namespace":"ns-a","name":"otel"}},{"metadata":{"namespace":"ns-b","name":"another"}}]}'
test_uninstalling_opentelemetry
diff -u - "$work/actions" <<'EXPECTED'
delete opentelemetrycollector/otel -n ns-a
delete opentelemetrycollector/another -n ns-b
EXPECTED
