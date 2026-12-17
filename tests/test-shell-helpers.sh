#!/usr/bin/env bash
# test-shell-helpers.sh - regression tests for scripts/env-set.sh,
# scripts/lib/curl-secrets.sh, select scripts/init-setup.sh helpers, and
# caddy/download-geodb.sh + caddy/entrypoint.sh.
#
# Self-contained: no network access, no external services. curl itself is
# replaced by tests/support/mock-curl.sh (via a PATH shim), which records
# what the real curl binary would have received instead of making requests.
# The init-setup.sh tests below use their own small inline mocks instead,
# since they need stateful (per-invocation) curl behavior that
# mock-curl.sh's single MOCK_CURL_EXIT_CODE doesn't support.
#
# Run directly: ./tests/test-shell-helpers.sh

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$TESTS_DIR")"
ORIGINAL_PATH="$PATH"

# shellcheck source=../scripts/lib/curl-secrets.sh
source "$REPO_ROOT/scripts/lib/curl-secrets.sh"

PASS_COUNT=0
FAIL_COUNT=0

pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "PASS: $1"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); echo "FAIL: $1"; }

# --- curl mock harness ----------------------------------------------------

MOCK_DIR=""
MOCK_ARGV=""
MOCK_CAPTURE_DIR=""

mock_curl_setup() {
    MOCK_DIR=$(mktemp -d)
    mkdir -p "$MOCK_DIR/bin"
    ln -s "$TESTS_DIR/support/mock-curl.sh" "$MOCK_DIR/bin/curl"
    MOCK_ARGV="$MOCK_DIR/argv.txt"
    MOCK_CAPTURE_DIR="$MOCK_DIR/captures"
    export MOCK_CURL_ARGV_FILE="$MOCK_ARGV"
    export MOCK_CURL_CAPTURE_DIR="$MOCK_CAPTURE_DIR"
    export PATH="$MOCK_DIR/bin:$ORIGINAL_PATH"
}

mock_curl_teardown() {
    PATH="$ORIGINAL_PATH"
    unset MOCK_CURL_ARGV_FILE MOCK_CURL_CAPTURE_DIR
    [ -n "$MOCK_DIR" ] && rm -rf "$MOCK_DIR"
    MOCK_DIR=""
}

# --- env-set.sh tests -------------------------------------------------

test_env_set_preserves_inode() {
    local dir before after
    dir=$(mktemp -d)
    printf 'FOO=bar\n' > "$dir/.env"
    before=$(stat -c %i "$dir/.env")

    ENV_FILE="$dir/.env" "$REPO_ROOT/scripts/env-set.sh" FOO=baz

    after=$(stat -c %i "$dir/.env")
    if [ "$before" = "$after" ]; then
        pass "env-set.sh does not change the .env inode"
    else
        fail "env-set.sh does not change the .env inode (before=$before after=$after)"
    fi
    rm -rf "$dir"
}

test_env_set_leaves_unrelated_values_alone() {
    local dir
    dir=$(mktemp -d)
    printf '# a comment\nFOO=bar\nOTHER=untouched\n' > "$dir/.env"

    ENV_FILE="$dir/.env" "$REPO_ROOT/scripts/env-set.sh" FOO=changed

    if grep -qxF '# a comment' "$dir/.env" && grep -qxF 'OTHER=untouched' "$dir/.env" \
        && grep -qxF 'FOO=changed' "$dir/.env"; then
        pass "existing unrelated values remain unchanged"
    else
        fail "existing unrelated values remain unchanged"
    fi
    rm -rf "$dir"
}

test_env_set_preserves_equals_in_value() {
    local dir
    dir=$(mktemp -d)
    printf 'FOO=bar\n' > "$dir/.env"

    ENV_FILE="$dir/.env" "$REPO_ROOT/scripts/env-set.sh" 'COMPLEX=a=b=c'

    if grep -qxF 'COMPLEX=a=b=c' "$dir/.env"; then
        pass "values containing = are preserved"
    else
        fail "values containing = are preserved"
    fi
    rm -rf "$dir"
}

test_env_set_appends_new_key() {
    local dir
    dir=$(mktemp -d)
    printf 'FOO=bar\n' > "$dir/.env"

    ENV_FILE="$dir/.env" "$REPO_ROOT/scripts/env-set.sh" NEWKEY=newval

    if grep -qxF 'NEWKEY=newval' "$dir/.env"; then
        pass "new keys are appended"
    else
        fail "new keys are appended"
    fi
    rm -rf "$dir"
}

# --- curl-secrets.sh tests ----------------------------------------------

test_api_header_secret_not_in_argv() {
    mock_curl_setup
    curl -sf -H "X-Api-Key: sup3rSecretApiKey123" -H "Content-Type: application/json" \
        "http://example.invalid/api" >/dev/null

    if grep -q "sup3rSecretApiKey123" "$MOCK_ARGV"; then
        fail "API header secret does not appear in curl argv"
    else
        pass "API header secret does not appear in curl argv"
    fi
    mock_curl_teardown
}

test_smtp_credentials_not_in_argv() {
    mock_curl_setup
    curl -sf --url "smtp://mail.example.invalid:587" \
        --mail-from "from@example.invalid" --mail-rcpt "to@example.invalid" \
        --user "smtpuser:hunter2SMTPpassword" -T - <<< "body" >/dev/null

    if grep -q "hunter2SMTPpassword" "$MOCK_ARGV"; then
        fail "SMTP credentials do not appear in curl argv"
    else
        pass "SMTP credentials do not appear in curl argv"
    fi
    mock_curl_teardown
}

test_data_body_not_in_argv() {
    mock_curl_setup
    curl -sf -X POST -H "Content-Type: application/json" \
        -d '{"name":"sensitive-payload-value"}' "http://example.invalid/" >/dev/null

    if grep -q "sensitive-payload-value" "$MOCK_ARGV"; then
        fail "sensitive request bodies do not appear in curl argv"
    else
        pass "sensitive request bodies do not appear in curl argv"
    fi
    mock_curl_teardown
}

test_data_at_file_reference_passes_through_untouched() {
    mock_curl_setup
    local file
    file=$(mktemp)
    printf '{"from":"file"}' > "$file"

    curl -sf -X POST -d "@$file" "http://example.invalid/" >/dev/null

    # curl (unlike --data-raw) treats a leading "@" as "read the body from
    # this file" — that's not a secret to hide, it's a path, and the file's
    # bytes never touch argv either way. The wrapper must leave it alone
    # rather than bundling the literal string "@path" into a synthetic body.
    if grep -qxF "@$file" "$MOCK_ARGV"; then
        pass "-d @file passes through untouched instead of sending the literal '@path' string"
    else
        fail "-d @file passes through untouched instead of sending the literal '@path' string"
    fi
    rm -f "$file"
    mock_curl_teardown
}

test_data_raw_at_prefix_is_still_literal() {
    mock_curl_setup
    curl -sf -X POST --data-raw '@not-a-real-file' "http://example.invalid/" >/dev/null

    # --data-raw explicitly never interprets a leading "@" as a file
    # reference, so this one *should* still go through the fd as a literal
    # string, unlike -d/--data/--data-binary above.
    if grep -rq '^@not-a-real-file$' "$MOCK_CAPTURE_DIR"; then
        pass "--data-raw with a leading @ is sent as a literal string"
    else
        fail "--data-raw with a leading @ is sent as a literal string"
    fi
    mock_curl_teardown
}

test_values_still_reach_curl_via_fd() {
    mock_curl_setup
    curl -sf -H "X-Api-Key: reachableHeaderSecret" -u "reachableUser:reachablePass" \
        -d '{"k":"reachableBodySecret"}' "http://example.invalid/" >/dev/null

    if grep -rq "reachableHeaderSecret" "$MOCK_CAPTURE_DIR" \
        && grep -rq "reachableUser:reachablePass" "$MOCK_CAPTURE_DIR" \
        && grep -rq "reachableBodySecret" "$MOCK_CAPTURE_DIR"; then
        pass "original values still reach curl through the anonymous file descriptors"
    else
        fail "original values still reach curl through the anonymous file descriptors"
    fi
    mock_curl_teardown
}

test_no_secrets_no_op_passthrough() {
    mock_curl_setup
    curl -s "http://example.invalid/healthcheck" >/dev/null

    if [ "$(cat "$MOCK_ARGV")" = "$(printf -- '-s\nhttp://example.invalid/healthcheck')" ]; then
        pass "calls with no secrets pass through unchanged"
    else
        fail "calls with no secrets pass through unchanged"
    fi
    mock_curl_teardown
}

test_newline_in_header_rejected() {
    mock_curl_setup
    if curl -sf -H "$(printf 'X-Api-Key: bad\nInjected: header')" "http://example.invalid/" >/dev/null 2>/dev/null; then
        fail "newline in header value is rejected"
    else
        pass "newline in header value is rejected"
    fi
    mock_curl_teardown
}

# --- init-setup.sh tests ---------------------------------------------------
#
# init-setup.sh runs its whole setup flow unconditionally when executed (it
# isn't structured with a sourcing guard), so it can't be `source`d directly
# in a test without it trying to configure a real stack. Instead these tests
# extract just the function under test verbatim out of the real file with
# sed (anchored on its unindented opening/closing braces, which every
# function in this file uses) and eval it in an isolated subshell - this
# tests the actual shipped code, not a reimplementation of it, while still
# avoiding any of the file's top-level side effects.

extract_bash_function() {
    local func_name="$1" file="$2"
    sed -n "/^${func_name}() {/,/^}/p" "$file"
}

test_wait_for_service_survives_transport_failure() {
    local mockdir counter func_src result
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    counter="$mockdir/count"
    echo 0 > "$counter"

    # Fails (exit 7, curl's real "couldn't connect" code) for the first two
    # invocations - one for wait_for_service's main -sf check, one for the
    # Transmission-specific %{http_code} check that used to be unguarded -
    # then succeeds on the third, simulating the service coming up during
    # a retry. If the old bare `code=$(curl ...)` bug were still present,
    # the second invocation's failure would raise an uncaught command
    # substitution error under set -e and this subshell would abort
    # instead of reaching a third attempt.
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/usr/bin/env bash
n=$(cat "$COUNTER_FILE")
n=$((n + 1))
echo "$n" > "$COUNTER_FILE"
if [ "$n" -lt 3 ]; then
    exit 7
fi
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/curl"

    func_src=$(extract_bash_function "wait_for_service" "$REPO_ROOT/scripts/init-setup.sh")

    (
        set -euo pipefail
        export COUNTER_FILE="$counter"
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        log_info() { :; }
        log_ok() { :; }
        log_err() { :; }
        sleep() { :; }
        eval "$func_src"
        wait_for_service "Transmission" "http://example.invalid/transmission/rpc"
    )
    result=$?

    if [ "$result" -eq 0 ]; then
        pass "wait_for_service retries past a transport-level curl failure instead of aborting under set -e"
    else
        fail "wait_for_service retries past a transport-level curl failure instead of aborting under set -e (exit=$result)"
    fi
    rm -rf "$mockdir"
}

test_wait_for_service_still_detects_transmission_409() {
    local mockdir func_src result
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"

    # Simulates a server that always answers HTTP 409, based on the actual
    # curl flags received rather than call order: real curl with -f fails
    # (exit 22, no body) on any non-2xx status, while without -f it
    # succeeds and delivers the raw status via -w. This is what actually
    # protects the transport-failure-vs-HTTP-409 distinction - a
    # call-order-based mock would stay green even if `-f` were accidentally
    # added to the Transmission-specific probe, even though real curl
    # would then exit 22 there too and the service would never be marked
    # ready.
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        -*f*) exit 22 ;;
    esac
done
echo -n "409"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/curl"

    func_src=$(extract_bash_function "wait_for_service" "$REPO_ROOT/scripts/init-setup.sh")

    (
        set -euo pipefail
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        log_info() { :; }
        log_ok() { :; }
        log_err() { :; }
        sleep() { :; }
        eval "$func_src"
        wait_for_service "Transmission" "http://example.invalid/transmission/rpc"
    )
    result=$?

    if [ "$result" -eq 0 ]; then
        pass "wait_for_service still treats a Transmission HTTP 409 as ready"
    else
        fail "wait_for_service still treats a Transmission HTTP 409 as ready (exit=$result)"
    fi
    rm -rf "$mockdir"
}

test_api_call_has_timeouts_and_preserves_existing_flags() {
    local func_src
    func_src=$(extract_bash_function "api_call" "$REPO_ROOT/scripts/init-setup.sh")

    mock_curl_setup
    (
        eval "$func_src"
        api_call POST "http://example.invalid/api/v3/indexer" "test-api-key" '{"name":"test"}' >/dev/null
    )

    # --connect-timeout/--max-time and the method/URL are not secrets, so
    # curl-secrets.sh's wrapper (sourced by init-setup.sh) passes them
    # through to argv untouched - but the API key header and JSON body ARE
    # secrets it deliberately diverts into anonymous-fd captures instead
    # (see the curl-secrets.sh tests above), so those two are checked in
    # $MOCK_CAPTURE_DIR, not $MOCK_ARGV, matching how curl actually receives
    # them.
    if grep -qxF -- '--connect-timeout' "$MOCK_ARGV" && grep -qxF -- '--max-time' "$MOCK_ARGV"; then
        pass "api_call includes --connect-timeout and --max-time"
    else
        fail "api_call includes --connect-timeout and --max-time"
    fi

    if grep -qxF -- 'POST' "$MOCK_ARGV" && grep -qxF -- 'http://example.invalid/api/v3/indexer' "$MOCK_ARGV" \
        && grep -rq "X-Api-Key: test-api-key" "$MOCK_CAPTURE_DIR" && grep -rq '{"name":"test"}' "$MOCK_CAPTURE_DIR"; then
        pass "api_call preserves its existing method/url/header/data flags unchanged"
    else
        fail "api_call preserves its existing method/url/header/data flags unchanged"
    fi
    mock_curl_teardown
}

# fetch_existing() depends on parse_response() and api_call(), so all three
# get extracted and eval'd together.
extract_init_setup_get_helpers() {
    printf '%s\n%s\n%s\n' \
        "$(extract_bash_function "parse_response" "$REPO_ROOT/scripts/init-setup.sh")" \
        "$(extract_bash_function "api_call" "$REPO_ROOT/scripts/init-setup.sh")" \
        "$(extract_bash_function "fetch_existing" "$REPO_ROOT/scripts/init-setup.sh")"
}

test_fetch_existing_returns_body_on_success() {
    local mockdir func_src output result
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    # Simulates a real 2xx response with a body, in the exact combined
    # shape curl's own -w '\n%{http_code}' produces: body, then a newline,
    # then the status code. An empty-array body here would be just as
    # valid a "success" - this specifically uses a non-empty one to also
    # confirm the body round-trips correctly, not just that 2xx is accepted.
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/usr/bin/env bash
printf '%s\n200' '{"records":[]}'
MOCKEOF
    chmod +x "$mockdir/bin/curl"

    func_src=$(extract_init_setup_get_helpers)

    output=$(
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        log_err() { :; }
        eval "$func_src"
        fetch_existing "http://example.invalid/api" "test-key" "test resource"
    )
    result=$?

    if [ "$result" -eq 0 ] && [ "$output" = '{"records":[]}' ]; then
        pass "fetch_existing returns the response body on a 2xx status"
    else
        fail "fetch_existing returns the response body on a 2xx status (result=$result output='$output')"
    fi
    rm -rf "$mockdir"
}

test_fetch_existing_reports_http_error_distinctly() {
    local mockdir func_src logfile result log_content
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    logfile="$mockdir/log"
    : > "$logfile"
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/usr/bin/env bash
printf '%s\n401' '{"error":"Unauthorized"}'
MOCKEOF
    chmod +x "$mockdir/bin/curl"

    func_src=$(extract_init_setup_get_helpers)

    (
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        export LOGFILE="$logfile"
        log_err() { echo "$*" >> "$LOGFILE"; }
        eval "$func_src"
        fetch_existing "http://example.invalid/api" "test-key" "test resource" > /dev/null
    )
    result=$?
    log_content=$(cat "$logfile" 2>/dev/null)

    if [ "$result" -eq 1 ] && echo "$log_content" | grep -q "HTTP 401" \
        && ! echo "$log_content" | grep -qi "transport"; then
        pass "fetch_existing reports a real HTTP error distinctly, not as a transport failure"
    else
        fail "fetch_existing reports a real HTTP error distinctly (result=$result, log='$log_content')"
    fi
    rm -rf "$mockdir"
}

test_fetch_existing_distinguishes_transport_failure() {
    local mockdir func_src logfile result log_content
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    logfile="$mockdir/log"
    : > "$logfile"
    # curl itself fails outright (no HTTP transaction at all) - api_call's
    # curl has no -f, so this is the only way RESP_CODE ends up "000"
    # rather than a real status.
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/usr/bin/env bash
exit 7
MOCKEOF
    chmod +x "$mockdir/bin/curl"

    func_src=$(extract_init_setup_get_helpers)

    (
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        export LOGFILE="$logfile"
        log_err() { echo "$*" >> "$LOGFILE"; }
        eval "$func_src"
        fetch_existing "http://example.invalid/api" "test-key" "test resource" > /dev/null
    )
    result=$?
    log_content=$(cat "$logfile" 2>/dev/null)

    if [ "$result" -eq 1 ] && echo "$log_content" | grep -qi "connection/transport error or timeout"; then
        pass "fetch_existing reports a transport/timeout failure distinctly, not as an HTTP response"
    else
        fail "fetch_existing reports a transport/timeout failure distinctly (result=$result, log='$log_content')"
    fi
    rm -rf "$mockdir"
}

test_init_setup_no_unguarded_curl_sf() {
    local file="$REPO_ROOT/scripts/init-setup.sh"
    local bad_lines
    # Every remaining `curl -sf` in the file must be either: the
    # wait_for_service main readiness check (used as an if-condition, so
    # set -e doesn't apply to its own failure), a comment, or already
    # guarded with `||`. Anything else is a leftover unguarded fetch that
    # should have been migrated to fetch_existing() - this is a static
    # tripwire against silently missing one during a future edit, not a
    # substitute for the functional tests above.
    bad_lines=$(grep -n 'curl -sf' "$file" | grep -vE '^[0-9]+: *if curl -sf' | grep -v '^[0-9]*:#' | grep -v '||')

    if [ -z "$bad_lines" ]; then
        pass "init-setup.sh has no unguarded 'curl -sf' assignments left"
    else
        fail "init-setup.sh has no unguarded 'curl -sf' assignments left - found: $bad_lines"
    fi
}

# --- caddy/download-geodb.sh and caddy/entrypoint.sh tests -----------------
#
# Both are standalone POSIX /bin/sh scripts (not bash functions), so they
# run as real subprocesses via `sh` rather than being extracted/eval'd like
# the init-setup.sh helpers above - this also genuinely exercises them
# under their actual intended interpreter, not bash's superset of it.

# Includes the real MaxMind marker string so this fixture satisfies
# download-geodb.sh's own post-extraction marker validation, not just its
# non-empty check - a fixture without it would make the success test fail
# against the *current, correct* script, not just against a regression.
make_geodb_fixture_tarball() {
    local out="$1"
    local workdir
    workdir=$(mktemp -d)
    mkdir -p "$workdir/GeoLite2-Country_fixture"
    printf 'fake-mmdb-content MaxMind.com fixture' > "$workdir/GeoLite2-Country_fixture/GeoLite2-Country.mmdb"
    (cd "$workdir" && tar -czf "$out" GeoLite2-Country_fixture)
    rm -rf "$workdir"
}

# Deliberately lacks the MaxMind marker - simulates a corrupt/truncated
# extraction that is non-empty but not a real database.
make_geodb_fixture_tarball_no_marker() {
    local out="$1"
    local workdir
    workdir=$(mktemp -d)
    mkdir -p "$workdir/GeoLite2-Country_fixture"
    printf 'not-a-real-database' > "$workdir/GeoLite2-Country_fixture/GeoLite2-Country.mmdb"
    (cd "$workdir" && tar -czf "$out" GeoLite2-Country_fixture)
    rm -rf "$workdir"
}

write_mock_curl_for_geodb() {
    local mockdir="$1"
    mkdir -p "$mockdir/bin"
    # Parses just enough of curl's argv (the -o output path) to behave
    # like real curl would for download-geodb.sh's fixed invocation shape,
    # branching on $MOCK_MODE. Mirrors real curl's actual --fail behavior
    # (verified directly beforehand): on an HTTP error the -o file is never
    # written and %{http_code} still reports the real code; on a transport
    # failure neither the file nor a real code ever materializes ("000").
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/bin/sh
outfile=""
prev=""
has_fail=0
has_w=0
for arg in "$@"; do
    if [ "$prev" = "-o" ]; then
        outfile="$arg"
    fi
    case "$arg" in
        --fail) has_fail=1 ;;
        -w) has_w=1 ;;
    esac
    prev="$arg"
done

# Real curl's --fail is what makes an HTTP error a non-zero exit at all,
# and -w '%{http_code}' is what lets the caller tell that apart from a
# transport failure - if the real invocation ever drops either flag, this
# mock should stop pretending to reproduce curl's --fail behavior for it
# rather than silently keep passing the http_error/transport_error tests.
if [ "$MOCK_MODE" = "http_error" ] || [ "$MOCK_MODE" = "transport_error" ]; then
    if [ "$has_fail" -ne 1 ] || [ "$has_w" -ne 1 ]; then
        echo "mock curl: expected --fail and -w in argv, got: $*" >&2
        exit 98
    fi
fi

case "$MOCK_MODE" in
    success)
        cp "$MOCK_FIXTURE_TARBALL" "$outfile"
        printf '200'
        exit 0
        ;;
    invalid_archive)
        printf 'this is not a valid gzip archive' > "$outfile"
        printf '200'
        exit 0
        ;;
    http_error)
        printf '404'
        exit 22
        ;;
    transport_error)
        printf '000'
        exit 6
        ;;
    *)
        echo "mock curl: unknown MOCK_MODE '$MOCK_MODE'" >&2
        exit 99
        ;;
esac
MOCKEOF
    chmod +x "$mockdir/bin/curl"
}

# Runs a patched copy of the real download-geodb.sh (only $DB_DIR
# redirected to a scratch directory - everything else is the shipped
# script, unmodified) under the given mock curl mode. Sets
# DOWNLOAD_GEODB_EXIT, DOWNLOAD_GEODB_DB_DIR, and DOWNLOAD_GEODB_OUTPUT
# (combined stdout+stderr) for the caller to inspect; called directly
# (never inside its own subshell) so those globals aren't lost the way
# subshell-local variables would be.
#
# Capturing OUTPUT matters, not just the exit code: the *old* script also
# aborts cleanly (via bare set -e, no -f/-w) on a failing curl or a bad
# tar - it just does so with no diagnostic at all (old curl has -s with no
# --show-error) or a confusing raw tar error, not a real gap in "does it
# stop." The actual improvement here is a clear, distinguishing message,
# which only an output-content check can verify.
run_download_geodb() {
    local mock_mode="$1" mockdir="$2"
    DOWNLOAD_GEODB_DB_DIR=$(mktemp -d)

    local script_copy="$mockdir/download-geodb.sh"
    cp "$REPO_ROOT/caddy/download-geodb.sh" "$script_copy"
    sed -i "s#^DB_DIR=\"/data/geolite2\"#DB_DIR=\"$DOWNLOAD_GEODB_DB_DIR\"#" "$script_copy"
    chmod +x "$script_copy"

    DOWNLOAD_GEODB_OUTPUT=$(
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        export MOCK_MODE="$mock_mode"
        export MAXMIND_LICENSE_KEY="test-license-key"
        sh "$script_copy" 2>&1
    )
    DOWNLOAD_GEODB_EXIT=$?
}

# Static tripwire: locks in the `strings | grep -F` marker-check shape in
# both caddy scripts. A bare `grep -a 'MaxMind.com' "$file"` looks
# equivalent and would pass every other test here (this dev machine's GNU
# grep finds the marker fine either way), but was verified live to
# silently fail against the real production .mmdb under busybox/Alpine's
# grep - the discrepancy isn't reproducible with a synthetic fixture under
# GNU tooling, so this static check is the only thing standing between a
# "looks like a harmless simplification" edit and that regression.
# `-F` (not bare `grep -q`) also guards the marker match being a literal
# string, not a regex where the `.` in "MaxMind.com" would match any char.
test_caddy_marker_check_uses_strings_not_bare_grep() {
    local f bad=""
    for f in "$REPO_ROOT/caddy/entrypoint.sh" "$REPO_ROOT/caddy/download-geodb.sh"; do
        if ! grep -q "strings .*| *grep -Fq 'MaxMind.com'" "$f"; then
            bad="$bad $f"
        fi
        if grep -Eq "grep -a[a-zA-Z]* 'MaxMind" "$f"; then
            bad="$bad $f(bare-grep-a)"
        fi
    done
    if [ -z "$bad" ]; then
        pass "caddy entrypoint.sh/download-geodb.sh validate the MaxMind marker via strings | grep -F, not a bare grep -a"
    else
        fail "caddy entrypoint.sh/download-geodb.sh validate the MaxMind marker via strings | grep -F - found issue(s) in:$bad"
    fi
}

test_download_geodb_success_installs_db_atomically() {
    local mockdir fixture leftover_tmp db_file
    mockdir=$(mktemp -d)
    write_mock_curl_for_geodb "$mockdir"
    fixture="$mockdir/fixture.tar.gz"
    make_geodb_fixture_tarball "$fixture"

    export MOCK_FIXTURE_TARBALL="$fixture"
    run_download_geodb success "$mockdir"
    unset MOCK_FIXTURE_TARBALL

    db_file="$DOWNLOAD_GEODB_DB_DIR/GeoLite2-Country.mmdb"
    leftover_tmp=$(find "$DOWNLOAD_GEODB_DB_DIR" -maxdepth 1 -name '.download-*' 2>/dev/null)

    if [ "$DOWNLOAD_GEODB_EXIT" -eq 0 ] && [ -f "$db_file" ] \
        && [ "$(cat "$db_file")" = "fake-mmdb-content MaxMind.com fixture" ] && [ -z "$leftover_tmp" ]; then
        pass "download-geodb.sh installs the database atomically on success, with no leftover temp dir"
    else
        fail "download-geodb.sh installs the database atomically on success (exit=$DOWNLOAD_GEODB_EXIT, leftover='$leftover_tmp')"
    fi
    rm -rf "$mockdir" "$DOWNLOAD_GEODB_DB_DIR"
}

test_download_geodb_http_error_leaves_no_db_file() {
    local mockdir db_file leftover_tmp
    mockdir=$(mktemp -d)
    write_mock_curl_for_geodb "$mockdir"

    run_download_geodb http_error "$mockdir"

    db_file="$DOWNLOAD_GEODB_DB_DIR/GeoLite2-Country.mmdb"
    leftover_tmp=$(find "$DOWNLOAD_GEODB_DB_DIR" -maxdepth 1 -name '.download-*' 2>/dev/null)

    # Checking the message content (not just exit code/file absence)
    # matters: the *old* script also died via bare set -e on any curl
    # failure, exit code and file absence alone don't distinguish that
    # from the fix - only the diagnostic being clear and specifically
    # naming "HTTP 404" (not a raw/confusing tar error, not silence) does.
    if [ "$DOWNLOAD_GEODB_EXIT" -ne 0 ] && [ ! -e "$db_file" ] && [ -z "$leftover_tmp" ] \
        && echo "$DOWNLOAD_GEODB_OUTPUT" | grep -q "HTTP 404"; then
        pass "download-geodb.sh fails cleanly on an HTTP error with a clear, specific diagnostic"
    else
        fail "download-geodb.sh fails cleanly on an HTTP error with a clear diagnostic (exit=$DOWNLOAD_GEODB_EXIT, leftover='$leftover_tmp', output='$DOWNLOAD_GEODB_OUTPUT')"
    fi
    rm -rf "$mockdir" "$DOWNLOAD_GEODB_DB_DIR"
}

test_download_geodb_transport_error_leaves_no_db_file() {
    local mockdir db_file leftover_tmp
    mockdir=$(mktemp -d)
    write_mock_curl_for_geodb "$mockdir"

    run_download_geodb transport_error "$mockdir"

    db_file="$DOWNLOAD_GEODB_DB_DIR/GeoLite2-Country.mmdb"
    leftover_tmp=$(find "$DOWNLOAD_GEODB_DB_DIR" -maxdepth 1 -name '.download-*' 2>/dev/null)

    # Same reasoning as the HTTP-error test above: must say "connection/
    # transport error or timeout" distinctly, not "000" as if that were a
    # real HTTP response, and not the old script's silence (-s with no
    # --show-error produced no diagnostic here at all).
    if [ "$DOWNLOAD_GEODB_EXIT" -ne 0 ] && [ ! -e "$db_file" ] && [ -z "$leftover_tmp" ] \
        && echo "$DOWNLOAD_GEODB_OUTPUT" | grep -qi "connection/transport error or timeout"; then
        pass "download-geodb.sh fails cleanly on a transport/timeout error with a clear, distinct diagnostic"
    else
        fail "download-geodb.sh fails cleanly on a transport/timeout error with a clear diagnostic (exit=$DOWNLOAD_GEODB_EXIT, leftover='$leftover_tmp', output='$DOWNLOAD_GEODB_OUTPUT')"
    fi
    rm -rf "$mockdir" "$DOWNLOAD_GEODB_DB_DIR"
}

test_download_geodb_invalid_archive_leaves_no_db_file() {
    local mockdir db_file leftover_tmp
    mockdir=$(mktemp -d)
    write_mock_curl_for_geodb "$mockdir"

    run_download_geodb invalid_archive "$mockdir"

    db_file="$DOWNLOAD_GEODB_DB_DIR/GeoLite2-Country.mmdb"
    leftover_tmp=$(find "$DOWNLOAD_GEODB_DB_DIR" -maxdepth 1 -name '.download-*' 2>/dev/null)

    # The old script would fail here too (tar aborts, set -e kills it),
    # but only via tar's own raw, unlabeled error text - this checks for
    # the new script's explicit "ERROR: ... not a valid gzip/tar file"
    # message specifically.
    if [ "$DOWNLOAD_GEODB_EXIT" -ne 0 ] && [ ! -e "$db_file" ] && [ -z "$leftover_tmp" ] \
        && echo "$DOWNLOAD_GEODB_OUTPUT" | grep -q "not a valid gzip/tar file"; then
        pass "download-geodb.sh fails cleanly on a non-gzip/invalid response body with a clear diagnostic"
    else
        fail "download-geodb.sh fails cleanly on a non-gzip/invalid response body with a clear diagnostic (exit=$DOWNLOAD_GEODB_EXIT, leftover='$leftover_tmp', output='$DOWNLOAD_GEODB_OUTPUT')"
    fi
    rm -rf "$mockdir" "$DOWNLOAD_GEODB_DB_DIR"
}

test_download_geodb_extracted_without_marker_leaves_no_db_file() {
    local mockdir fixture leftover_tmp db_file
    mockdir=$(mktemp -d)
    write_mock_curl_for_geodb "$mockdir"
    fixture="$mockdir/fixture.tar.gz"
    make_geodb_fixture_tarball_no_marker "$fixture"

    export MOCK_FIXTURE_TARBALL="$fixture"
    run_download_geodb success "$mockdir"
    unset MOCK_FIXTURE_TARBALL

    db_file="$DOWNLOAD_GEODB_DB_DIR/GeoLite2-Country.mmdb"
    leftover_tmp=$(find "$DOWNLOAD_GEODB_DB_DIR" -maxdepth 1 -name '.download-*' 2>/dev/null)

    # A non-empty but non-marker extraction (e.g. a substituted or
    # truncated file) must not get moved into place just because it's
    # "present" - the marker check exists precisely to catch this even
    # though the earlier -s/-z checks already passed.
    if [ "$DOWNLOAD_GEODB_EXIT" -ne 0 ] && [ ! -e "$db_file" ] && [ -z "$leftover_tmp" ] \
        && echo "$DOWNLOAD_GEODB_OUTPUT" | grep -q "MaxMind database marker"; then
        pass "download-geodb.sh rejects a non-empty extraction that lacks the MaxMind marker"
    else
        fail "download-geodb.sh rejects a non-empty extraction that lacks the MaxMind marker (exit=$DOWNLOAD_GEODB_EXIT, leftover='$leftover_tmp', output='$DOWNLOAD_GEODB_OUTPUT')"
    fi
    rm -rf "$mockdir" "$DOWNLOAD_GEODB_DB_DIR"
}

test_caddy_entrypoint_does_not_start_caddy_when_geodb_fails() {
    local mockdir entrypoint_copy caddy_marker result
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    caddy_marker="$mockdir/caddy-was-started"

    cat > "$mockdir/bin/caddy" <<MOCKEOF
#!/bin/sh
touch "$caddy_marker"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/caddy"

    # Simulates a completely unavailable GeoIP database - the exact
    # scenario that must not let Caddy start (fail-closed).
    cat > "$mockdir/bin/download-geodb.sh" <<'MOCKEOF'
#!/bin/sh
echo "mock: simulating a failed GeoDB download" >&2
exit 1
MOCKEOF
    chmod +x "$mockdir/bin/download-geodb.sh"

    entrypoint_copy="$mockdir/entrypoint.sh"
    cp "$REPO_ROOT/caddy/entrypoint.sh" "$entrypoint_copy"
    sed -i "s#/usr/local/bin/download-geodb.sh#$mockdir/bin/download-geodb.sh#" "$entrypoint_copy"
    sed -i "s#DB_FILE=\"/data/geolite2/GeoLite2-Country.mmdb\"#DB_FILE=\"$mockdir/nonexistent.mmdb\"#" "$entrypoint_copy"
    chmod +x "$entrypoint_copy"

    (
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        sh "$entrypoint_copy"
    )
    result=$?

    if [ "$result" -ne 0 ] && [ ! -e "$caddy_marker" ]; then
        pass "entrypoint.sh does not start Caddy when GeoDB acquisition fails (fail-closed preserved)"
    else
        fail "entrypoint.sh does not start Caddy when GeoDB acquisition fails (exit=$result, caddy_started=$([ -e "$caddy_marker" ] && echo yes || echo no))"
    fi
    rm -rf "$mockdir"
}

test_caddy_entrypoint_starts_caddy_when_geodb_succeeds() {
    local mockdir entrypoint_copy caddy_marker result db_file
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    caddy_marker="$mockdir/caddy-was-started"
    db_file="$mockdir/GeoLite2-Country.mmdb"

    cat > "$mockdir/bin/caddy" <<MOCKEOF
#!/bin/sh
touch "$caddy_marker"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/caddy"

    # Realistic success: actually creates the database file, matching what
    # the real download-geodb.sh guarantees whenever it exits 0. A mock
    # that only exits 0 without creating the file (the previous version of
    # this test) would also pass entrypoint.sh's fail-open gap - see the
    # dedicated test for that below.
    cat > "$mockdir/bin/download-geodb.sh" <<MOCKEOF
#!/bin/sh
echo "mock: simulating a successful GeoDB download"
echo "fake-mmdb-content MaxMind.com fixture" > "$db_file"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/download-geodb.sh"

    entrypoint_copy="$mockdir/entrypoint.sh"
    cp "$REPO_ROOT/caddy/entrypoint.sh" "$entrypoint_copy"
    sed -i "s#/usr/local/bin/download-geodb.sh#$mockdir/bin/download-geodb.sh#" "$entrypoint_copy"
    sed -i "s#DB_FILE=\"/data/geolite2/GeoLite2-Country.mmdb\"#DB_FILE=\"$db_file\"#" "$entrypoint_copy"
    chmod +x "$entrypoint_copy"

    (
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        sh "$entrypoint_copy"
    )
    result=$?

    if [ "$result" -eq 0 ] && [ -e "$caddy_marker" ]; then
        pass "entrypoint.sh starts Caddy once GeoDB acquisition succeeds and the database actually exists"
    else
        fail "entrypoint.sh starts Caddy once GeoDB acquisition succeeds (exit=$result, caddy_started=$([ -e "$caddy_marker" ] && echo yes || echo no))"
    fi
    rm -rf "$mockdir"
}

test_caddy_entrypoint_refuses_caddy_if_geodb_reports_success_but_file_missing() {
    local mockdir entrypoint_copy caddy_marker result db_file
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    caddy_marker="$mockdir/caddy-was-started"
    db_file="$mockdir/GeoLite2-Country.mmdb"

    cat > "$mockdir/bin/caddy" <<MOCKEOF
#!/bin/sh
touch "$caddy_marker"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/caddy"

    # A "lying" downloader: reports success (exit 0) without actually
    # creating the database. This is exactly the fail-open gap
    # entrypoint.sh's own post-download existence re-check exists to
    # catch, independent of whether download-geodb.sh itself is correct
    # today, buggy tomorrow, or ever replaced - the guarantee shouldn't
    # rest solely on trusting its exit code.
    cat > "$mockdir/bin/download-geodb.sh" <<'MOCKEOF'
#!/bin/sh
echo "mock: reporting success without actually creating the database"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/download-geodb.sh"

    entrypoint_copy="$mockdir/entrypoint.sh"
    cp "$REPO_ROOT/caddy/entrypoint.sh" "$entrypoint_copy"
    sed -i "s#/usr/local/bin/download-geodb.sh#$mockdir/bin/download-geodb.sh#" "$entrypoint_copy"
    sed -i "s#DB_FILE=\"/data/geolite2/GeoLite2-Country.mmdb\"#DB_FILE=\"$db_file\"#" "$entrypoint_copy"
    chmod +x "$entrypoint_copy"

    (
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        sh "$entrypoint_copy"
    )
    result=$?

    if [ "$result" -ne 0 ] && [ ! -e "$caddy_marker" ]; then
        pass "entrypoint.sh refuses to start Caddy if the database is still missing even after a downloader reporting success"
    else
        fail "entrypoint.sh refuses to start Caddy if the database is still missing after a 'successful' download (exit=$result, caddy_started=$([ -e "$caddy_marker" ] && echo yes || echo no))"
    fi
    rm -rf "$mockdir"
}

test_caddy_entrypoint_redownloads_when_existing_db_file_is_invalid() {
    local mockdir entrypoint_copy caddy_marker download_marker result db_file
    mockdir=$(mktemp -d)
    mkdir -p "$mockdir/bin"
    caddy_marker="$mockdir/caddy-was-started"
    download_marker="$mockdir/download-was-invoked"
    db_file="$mockdir/GeoLite2-Country.mmdb"

    # A leftover file that *exists* and is non-empty but isn't a real
    # database - e.g. from before this marker validation existed, or a
    # previously truncated download. This is exactly the P1 gap: a bare
    # `-f`/`-s` check would treat this as already-present and skip
    # re-downloading, leaving Caddy running without real GeoIP protection.
    printf 'leftover-corrupt-not-a-real-db' > "$db_file"

    cat > "$mockdir/bin/caddy" <<MOCKEOF
#!/bin/sh
touch "$caddy_marker"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/caddy"

    cat > "$mockdir/bin/download-geodb.sh" <<MOCKEOF
#!/bin/sh
touch "$download_marker"
echo "fake-mmdb-content MaxMind.com fixture" > "$db_file"
exit 0
MOCKEOF
    chmod +x "$mockdir/bin/download-geodb.sh"

    entrypoint_copy="$mockdir/entrypoint.sh"
    cp "$REPO_ROOT/caddy/entrypoint.sh" "$entrypoint_copy"
    sed -i "s#/usr/local/bin/download-geodb.sh#$mockdir/bin/download-geodb.sh#" "$entrypoint_copy"
    sed -i "s#DB_FILE=\"/data/geolite2/GeoLite2-Country.mmdb\"#DB_FILE=\"$db_file\"#" "$entrypoint_copy"
    chmod +x "$entrypoint_copy"

    (
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        sh "$entrypoint_copy"
    )
    result=$?

    if [ "$result" -eq 0 ] && [ -e "$download_marker" ] && [ -e "$caddy_marker" ]; then
        pass "entrypoint.sh re-downloads and starts Caddy when an existing DB_FILE is present but invalid"
    else
        fail "entrypoint.sh re-downloads when an existing DB_FILE is invalid (exit=$result, download_invoked=$([ -e "$download_marker" ] && echo yes || echo no), caddy_started=$([ -e "$caddy_marker" ] && echo yes || echo no))"
    fi
    rm -rf "$mockdir"
}

# --- scripts/ebook-pipeline.sh tests ---------------------------------------
#
# fetch_completed_torrents() and trigger_audiobookshelf_scan() are extracted
# and eval'd the same way as the init-setup.sh helpers above (this script
# also has no sourcing guard - it runs its whole flow unconditionally when
# executed). transmission_rpc() is stubbed directly as a shell function
# rather than mocking curl, since fetch_completed_torrents() calls it as a
# plain function, not `command transmission_rpc`.

test_ebook_pipeline_libraries_fetch_has_timeouts() {
    local snippet
    snippet=$(grep -A2 'libraries=\$(curl' "$REPO_ROOT/scripts/ebook-pipeline.sh")
    if echo "$snippet" | grep -q -- '--connect-timeout' && echo "$snippet" | grep -q -- '--max-time'; then
        pass "ebook-pipeline.sh's Audiobookshelf libraries fetch has --connect-timeout/--max-time"
    else
        fail "ebook-pipeline.sh's Audiobookshelf libraries fetch has --connect-timeout/--max-time (snippet: $snippet)"
    fi
}

test_ebook_pipeline_unsafe_torrent_name() {
    local func_src name bad=""
    func_src=$(extract_bash_function "is_unsafe_torrent_name" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    eval "$func_src"

    for name in "" "." ".." "../x" "a/b" "x/.." "/abs"; do
        is_unsafe_torrent_name "$name" || bad+=" accepted:'$name'"
    done
    for name in "Állatorvosi pályam kezdéten... (James Herriot) (Z-Library).epub" \
                "Book..epub" "...And Then There Were None" "..hidden" "plain.epub"; do
        is_unsafe_torrent_name "$name" && bad+=" rejected:'$name'"
    done

    if [ -z "$bad" ]; then
        pass "is_unsafe_torrent_name rejects only empty/./../slash names, not ellipses"
    else
        fail "is_unsafe_torrent_name rejects only empty/./../slash names, not ellipses ($bad)"
    fi
}

test_resolve_ebooks_library_id_returns_id_on_success() {
    local func_src output
    func_src=$(extract_bash_function "resolve_ebooks_library_id" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    output=$(
        set -euo pipefail
        log() { echo "$*"; }
        eval "$func_src"
        resolve_ebooks_library_id '{"libraries":[{"id":"lib-1","name":"Movies"},{"id":"lib-2","name":"Ebooks"}]}'
    )

    if [ "$output" = "lib-2" ]; then
        pass "resolve_ebooks_library_id returns the matching library's ID on a well-formed response"
    else
        fail "resolve_ebooks_library_id returns the matching library's ID on a well-formed response (output='$output')"
    fi
}

test_resolve_ebooks_library_id_reports_parse_failure_without_aborting_caller() {
    local func_src output
    func_src=$(extract_bash_function "resolve_ebooks_library_id" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    # Reproduces the real call site exactly: `library_id=$(resolve_ebooks_
    # library_id "$libraries")` under set -e, followed by more work. A
    # genuinely non-JSON 2xx body (as opposed to well-formed JSON missing
    # the "libraries" key, which `.libraries[]?` already tolerates without
    # error) makes jq itself exit non-zero on the parse - verified
    # directly. The old unguarded version of this assignment would have
    # aborted the whole script right here, under set -e, since this is a
    # bare top-level assignment (not inside a function called via `||`).
    # The { ...; } 2>&1 group is required, not a trailing `2>&1` line -
    # the real function deliberately sends its own log line to stderr
    # (see its comment - its stdout IS the return value), so this capture
    # must merge both streams for the whole block to observe it, same as
    # real cron's own `2>&1` redirect into the log file would.
    output=$(
        {
            set -euo pipefail
            log() { echo "$*"; }
            eval "$func_src"
            library_id=$(resolve_ebooks_library_id 'not valid json {{{')
            echo "library_id=[$library_id]"
            echo "reached the rest of the pipeline"
        } 2>&1
    )

    if echo "$output" | grep -q "Failed to parse Audiobookshelf libraries response" \
        && echo "$output" | grep -q "library_id=\[\]" \
        && echo "$output" | grep -q "reached the rest of the pipeline"; then
        pass "resolve_ebooks_library_id reports a parse failure without aborting the rest of the pipeline"
    else
        fail "resolve_ebooks_library_id reports a parse failure without aborting the rest of the pipeline (output='$output')"
    fi
}

test_trigger_audiobookshelf_scan_has_timeouts() {
    local func_src
    func_src=$(extract_bash_function "trigger_audiobookshelf_scan" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    mock_curl_setup
    (
        AUDIOBOOKSHELF_KEY="test-key"
        AUDIOBOOKSHELF_URL="http://example.invalid:13378"
        log() { :; }
        eval "$func_src"
        trigger_audiobookshelf_scan "42" >/dev/null 2>&1 || true
    )

    if grep -qxF -- '--connect-timeout' "$MOCK_ARGV" && grep -qxF -- '--max-time' "$MOCK_ARGV"; then
        pass "trigger_audiobookshelf_scan includes --connect-timeout and --max-time"
    else
        fail "trigger_audiobookshelf_scan includes --connect-timeout and --max-time"
    fi
    mock_curl_teardown
}

write_mock_curl_for_ab_scan() {
    local mockdir="$1"
    mkdir -p "$mockdir/bin"
    # No -f in the real invocation, so real curl exits 0 with the actual
    # status code on an HTTP error, and only exits non-zero (with no code
    # on stdout) on a genuine transport failure - mirrors the verified
    # real-curl behavior used throughout this suite.
    cat > "$mockdir/bin/curl" <<'MOCKEOF'
#!/bin/sh
case "$MOCK_MODE" in
    success) printf '200'; exit 0 ;;
    http_error) printf '500'; exit 0 ;;
    transport_error) exit 7 ;;
    *) echo "mock curl: unknown MOCK_MODE '$MOCK_MODE'" >&2; exit 99 ;;
esac
MOCKEOF
    chmod +x "$mockdir/bin/curl"
}

test_trigger_audiobookshelf_scan_success() {
    local mockdir func_src output
    mockdir=$(mktemp -d)
    write_mock_curl_for_ab_scan "$mockdir"
    func_src=$(extract_bash_function "trigger_audiobookshelf_scan" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    output=$(
        set -euo pipefail
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        export MOCK_MODE=success
        AUDIOBOOKSHELF_KEY="test-key"
        AUDIOBOOKSHELF_URL="http://example.invalid:13378"
        log() { echo "$*"; }
        eval "$func_src"
        trigger_audiobookshelf_scan "42" && echo "RETURNED_0" || echo "RETURNED_1"
    )

    if echo "$output" | grep -q "RETURNED_0" && echo "$output" | grep -q "Scan triggered"; then
        pass "trigger_audiobookshelf_scan succeeds and logs on a real HTTP 200"
    else
        fail "trigger_audiobookshelf_scan succeeds and logs on a real HTTP 200 (output='$output')"
    fi
    rm -rf "$mockdir"
}

test_trigger_audiobookshelf_scan_http_error() {
    local mockdir func_src output
    mockdir=$(mktemp -d)
    write_mock_curl_for_ab_scan "$mockdir"
    func_src=$(extract_bash_function "trigger_audiobookshelf_scan" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    output=$(
        set -euo pipefail
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        export MOCK_MODE=http_error
        AUDIOBOOKSHELF_KEY="test-key"
        AUDIOBOOKSHELF_URL="http://example.invalid:13378"
        log() { echo "$*"; }
        eval "$func_src"
        trigger_audiobookshelf_scan "42" && echo "RETURNED_0" || echo "RETURNED_1"
    )

    # Must say "HTTP 500" specifically, not "connection/transport error or
    # timeout" - a real HTTP error is not the same failure mode as a
    # transport failure, and the message must not conflate them.
    if echo "$output" | grep -q "RETURNED_1" && echo "$output" | grep -q "HTTP 500" \
        && ! echo "$output" | grep -qi "transport"; then
        pass "trigger_audiobookshelf_scan reports a real HTTP error distinctly, not as a transport failure"
    else
        fail "trigger_audiobookshelf_scan reports a real HTTP error distinctly, not as a transport failure (output='$output')"
    fi
    rm -rf "$mockdir"
}

test_trigger_audiobookshelf_scan_transport_failure_does_not_abort_caller() {
    local mockdir func_src output
    mockdir=$(mktemp -d)
    write_mock_curl_for_ab_scan "$mockdir"
    func_src=$(extract_bash_function "trigger_audiobookshelf_scan" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    # Reproduces the real call site exactly: `trigger_audiobookshelf_scan
    # ... || ERRORS=$((ERRORS + 1))` under set -e, followed by more work -
    # standing in for the report-email step that follows it for real. The
    # old code's bare `scan_code=$(curl ...)` (no -f, no `|| ...` fallback)
    # would abort the whole script right here on a transport failure,
    # never reaching the "would send report email now" marker below.
    output=$(
        set -euo pipefail
        export PATH="$mockdir/bin:$ORIGINAL_PATH"
        export MOCK_MODE=transport_error
        AUDIOBOOKSHELF_KEY="test-key"
        AUDIOBOOKSHELF_URL="http://example.invalid:13378"
        ERRORS=0
        log() { echo "$*"; }
        eval "$func_src"
        trigger_audiobookshelf_scan "42" || ERRORS=$((ERRORS + 1))
        echo "ERRORS=$ERRORS"
        echo "would send report email now"
    )

    if echo "$output" | grep -q "connection/transport error or timeout" \
        && echo "$output" | grep -q "ERRORS=1" \
        && echo "$output" | grep -q "would send report email now"; then
        pass "a transport failure in trigger_audiobookshelf_scan is logged/counted and does not abort the rest of the pipeline (report email still reachable)"
    else
        fail "a transport failure in trigger_audiobookshelf_scan is logged/counted and does not abort the rest of the pipeline (output='$output')"
    fi
    rm -rf "$mockdir"
}

test_fetch_completed_torrents_rpc_failure_preserves_existing_file() {
    local func_src out_file output
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    out_file=$(mktemp)
    printf 'PREVIOUS-GOOD-CONTENT\n' > "$out_file"

    output=$(
        set -euo pipefail
        ERRORS=0
        log() { echo "$*"; }
        transmission_rpc() { return 1; }
        eval "$func_src"
        fetch_completed_torrents "fake-sid" "/downloads/complete/ebooks-incoming" "$out_file" \
            && echo "RETURNED_0" || echo "RETURNED_1"
        echo "ERRORS=$ERRORS"
    )

    if echo "$output" | grep -q "RETURNED_1" && echo "$output" | grep -qi "RPC failed" \
        && echo "$output" | grep -q "ERRORS=1" \
        && [ "$(cat "$out_file")" = "PREVIOUS-GOOD-CONTENT" ]; then
        pass "fetch_completed_torrents: an RPC failure is logged and counted, and leaves an existing out_file untouched"
    else
        fail "fetch_completed_torrents: an RPC failure is logged and counted, and leaves an existing out_file untouched (output='$output', file='$(cat "$out_file")')"
    fi
    rm -f "$out_file"
}

test_fetch_completed_torrents_malformed_json_preserves_existing_file() {
    local func_src out_file output
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    out_file=$(mktemp)
    printf 'PREVIOUS-GOOD-CONTENT\n' > "$out_file"

    output=$(
        set -euo pipefail
        ERRORS=0
        log() { echo "$*"; }
        # RPC itself "succeeds" (real curl -sf would too, for a 2xx
        # response with a garbage body) but the body isn't valid JSON -
        # this must be reported as a distinct failure mode from an RPC
        # failure, not conflated with it.
        transmission_rpc() { echo "not valid json {{{"; return 0; }
        eval "$func_src"
        fetch_completed_torrents "fake-sid" "/downloads/complete/ebooks-incoming" "$out_file" \
            && echo "RETURNED_0" || echo "RETURNED_1"
        echo "ERRORS=$ERRORS"
    )

    if echo "$output" | grep -q "RETURNED_1" && echo "$output" | grep -qi "parse" \
        && ! echo "$output" | grep -qi "RPC failed" \
        && echo "$output" | grep -q "ERRORS=1" \
        && [ "$(cat "$out_file")" = "PREVIOUS-GOOD-CONTENT" ]; then
        pass "fetch_completed_torrents: a malformed response is logged distinctly from an RPC failure, and leaves an existing out_file untouched"
    else
        fail "fetch_completed_torrents: a malformed response is logged distinctly from an RPC failure, and leaves an existing out_file untouched (output='$output', file='$(cat "$out_file")')"
    fi
    rm -f "$out_file"
}

test_fetch_completed_torrents_success_replaces_file() {
    local func_src out_file output
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    out_file=$(mktemp)
    printf 'STALE-CONTENT-FROM-A-PRIOR-RUN\n' > "$out_file"

    output=$(
        set -euo pipefail
        ERRORS=0
        log() { echo "$*"; }
        transmission_rpc() {
            echo '{"arguments":{"torrents":[{"id":1,"name":"Some Book","hashString":"abc123","downloadDir":"/downloads/complete/ebooks-incoming","percentDone":1}]}}'
            return 0
        }
        eval "$func_src"
        fetch_completed_torrents "fake-sid" "/downloads/complete/ebooks-incoming" "$out_file" \
            && echo "RETURNED_0" || echo "RETURNED_1"
        echo "ERRORS=$ERRORS"
    )

    if echo "$output" | grep -q "RETURNED_0" && echo "$output" | grep -q "ERRORS=0" \
        && grep -q "abc123" "$out_file" && ! grep -q "STALE-CONTENT" "$out_file"; then
        pass "fetch_completed_torrents: a successful fetch replaces out_file with the freshly filtered result"
    else
        fail "fetch_completed_torrents: a successful fetch replaces out_file with the freshly filtered result (output='$output', file='$(cat "$out_file")')"
    fi
    rm -f "$out_file"
}

test_fetch_completed_torrents_scratch_file_shares_out_file_directory() {
    local func_src
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")

    # Static rather than behavioral: a scratch file created via plain
    # `mktemp` (defaulting to /tmp) would still pass every behavioral test
    # above whenever $out_file also happens to live in /tmp (exactly what
    # every other test here does) - only checking the actual source
    # guards against a regression back to a default-tmpdir mktemp that
    # would silently stop guaranteeing a same-filesystem mv once $out_file
    # is ever placed somewhere else.
    if echo "$func_src" | grep -qF 'mktemp "$(dirname "$out_file")'; then
        pass "fetch_completed_torrents creates its scratch file via mktemp in the same directory as out_file"
    else
        fail "fetch_completed_torrents creates its scratch file via mktemp in the same directory as out_file"
    fi
}

test_fetch_completed_torrents_mktemp_failure_is_reported_not_silently_successful() {
    local func_src out_file output
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    out_file=$(mktemp)
    printf 'PREVIOUS-GOOD-CONTENT\n' > "$out_file"

    output=$(
        set -euo pipefail
        ERRORS=0
        log() { echo "$*"; }
        transmission_rpc() {
            echo '{"arguments":{"torrents":[]}}'
            return 0
        }
        # Same technique as the mv-failure test above: mocking the command
        # name as a shell function is deterministic and portable, unlike
        # trying to force a real mktemp failure via filesystem permissions
        # (which would also be indistinguishable from breaking the
        # directory the function needs to read via dirname).
        mktemp() { return 1; }
        eval "$func_src"
        fetch_completed_torrents "fake-sid" "/downloads/complete/ebooks-incoming" "$out_file" \
            && echo "RETURNED_0" || echo "RETURNED_1"
        echo "ERRORS=$ERRORS"
    )

    if echo "$output" | grep -q "RETURNED_1" && echo "$output" | grep -q "ERRORS=1" \
        && echo "$output" | grep -qi "Failed to create scratch file" \
        && [ "$(cat "$out_file")" = "PREVIOUS-GOOD-CONTENT" ]; then
        pass "fetch_completed_torrents: a mktemp failure is reported as an error, not silently treated as success"
    else
        fail "fetch_completed_torrents: a mktemp failure is reported as an error, not silently treated as success (output='$output', file='$(cat "$out_file")')"
    fi
    rm -f "$out_file"
}

test_fetch_completed_torrents_mv_failure_is_reported_not_silently_successful() {
    local func_src out_file output
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    out_file=$(mktemp)
    printf 'PREVIOUS-GOOD-CONTENT\n' > "$out_file"

    output=$(
        set -euo pipefail
        ERRORS=0
        log() { echo "$*"; }
        transmission_rpc() {
            echo '{"arguments":{"torrents":[]}}'
            return 0
        }
        # A real mv failure (disk full, permissions, a genuinely exotic
        # same-filesystem rename error) is awkward to reproduce reliably
        # against a real filesystem - overriding the command name as a
        # shell function is resolved before PATH lookup, so this
        # intercepts fetch_completed_torrents()'s own `mv` call directly
        # and deterministically, to verify the function checks mv's exit
        # status rather than assuming success once it's been invoked.
        mv() { return 1; }
        eval "$func_src"
        fetch_completed_torrents "fake-sid" "/downloads/complete/ebooks-incoming" "$out_file" \
            && echo "RETURNED_0" || echo "RETURNED_1"
        echo "ERRORS=$ERRORS"
    )

    if echo "$output" | grep -q "RETURNED_1" && echo "$output" | grep -q "ERRORS=1" \
        && [ "$(cat "$out_file")" = "PREVIOUS-GOOD-CONTENT" ]; then
        pass "fetch_completed_torrents: an mv failure is reported as an error, not silently treated as success"
    else
        fail "fetch_completed_torrents: an mv failure is reported as an error, not silently treated as success (output='$output', file='$(cat "$out_file")')"
    fi
    rm -f "$out_file"
}

test_fetch_completed_torrents_failure_does_not_abort_caller() {
    local func_src out_file output
    func_src=$(extract_bash_function "fetch_completed_torrents" "$REPO_ROOT/scripts/ebook-pipeline.sh")
    out_file=$(mktemp)

    # Reproduces the real call site exactly: `fetch_completed_torrents ...
    # || true` under set -e, followed by more work - standing in for the
    # rest of Phase 2/3 that follows it for real. The old code's blanket
    # `| jq ... > file || true` swallowed this same failure silently but
    # via a different, riskier mechanism (truncating the target file as a
    # side effect of `>` before the failure was even known) - this test
    # instead exercises the new explicit function + call-site pattern.
    output=$(
        set -euo pipefail
        ERRORS=0
        log() { echo "$*"; }
        transmission_rpc() { return 1; }
        eval "$func_src"
        fetch_completed_torrents "fake-sid" "/downloads/complete/ebooks-incoming" "$out_file" || true
        echo "ERRORS=$ERRORS"
        echo "reached the rest of the pipeline"
    )

    if echo "$output" | grep -q "ERRORS=1" && echo "$output" | grep -q "reached the rest of the pipeline"; then
        pass "a fetch_completed_torrents failure at the real call site does not abort the rest of the pipeline"
    else
        fail "a fetch_completed_torrents failure at the real call site does not abort the rest of the pipeline (output='$output')"
    fi
    rm -f "$out_file"
}

# --- scripts/reboot-test.sh tests -------------------------------------------
#
# count_encrypted_backups() is extracted and eval'd the same way as the
# helpers above. The "does the script still reach its own summary" tests
# below extract the whole Backups-section-through-EOF tail instead (this
# script has no sourcing guard and runs many live docker/network checks
# before this point, so running it end-to-end isn't practical) - this
# still exercises the actual shipped code for the exact part that changed,
# with pass/fail/warn_check and the PASSED/FAILED/WARNED counters stubbed
# the same way the real script defines them.

extract_reboot_test_backups_tail() {
    sed -n '/^# --- 9. Backups ---$/,$p' "$REPO_ROOT/scripts/reboot-test.sh"
}

extract_reboot_test_cron_section() {
    sed -n '/^# --- 7\. Cron ---$/,/^# --- 8\. Caddy TLS ---$/{/^# --- 8\. Caddy TLS ---$/!p}' "$REPO_ROOT/scripts/reboot-test.sh"
}

test_reboot_test_job_count_zero_jobs_reports_cleanly() {
    local snippet output
    snippet=$(extract_reboot_test_cron_section)

    # `docker` is stubbed directly as a shell function rather than mocked
    # via PATH, matching the transmission_rpc()-stubbing technique used
    # for ebook-pipeline.sh's tests - both real call sites in this section
    # run the identical `docker exec cron crontab -l -u cronjob` command, so one
    # consistent stub covers both.
    #
    # The { ...; } 2>&1 group is required, not a trailing `2>&1` line (a
    # bare redirect on its own line doesn't retroactively apply to
    # earlier commands - learned this exact lesson earlier in this same
    # audit series) - the old bug's own diagnostic ("integer expression
    # expected") is a bash `[` builtin error, which goes to stderr, not
    # stdout; without merging streams here this test would pass even
    # against the genuinely broken pre-fix code, since fail() and the
    # trailing echo both still reach stdout regardless. Verified directly
    # against a scratch copy of the real pre-fix code that this specific
    # assertion only starts working once stderr is actually captured.
    output=$(
        {
            set -euo pipefail
            PASSED=0 FAILED=0 WARNED=0
            GREEN='' RED='' YELLOW='' NC=''
            pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
            fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
            warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
            docker() {
                if [ "$1" = "exec" ] && [ "$2" = "cron" ] && [ "$3" = "crontab" ] && [ "$4" = "-l" ] && [ "${5:-}" = "-u" ] && [ "${6:-}" = "cronjob" ]; then
                    printf '# only a comment, no real jobs\n'
                    return 0
                fi
                return 1
            }
            eval "$snippet"
            echo "reached the end of the cron section"
        } 2>&1
    )

    # The old `|| echo 0` shape produced a literal "0\n0" job_count value
    # here, which broke the `-gt 0` comparison with a stray "integer
    # expression expected" stderr message - checking for the CLEAN
    # "Cron has no scheduled jobs" line (not the "integer expression"
    # noise) is what actually distinguishes the fix from the old bug,
    # since both "happen" to reach the same fail() call either way.
    if echo "$output" | grep -q "FAIL: Cron has no scheduled jobs" \
        && ! echo "$output" | grep -qi "integer expression expected" \
        && echo "$output" | grep -q "reached the end of the cron section"; then
        pass "reboot-test.sh's job_count reports cleanly (no stray error) when the crontab has zero real jobs"
    else
        fail "reboot-test.sh's job_count reports cleanly (no stray error) when the crontab has zero real jobs (output='$output')"
    fi
}

test_reboot_test_job_count_nonzero_jobs_reports_correct_count() {
    local snippet output
    snippet=$(extract_reboot_test_cron_section)

    output=$(
        set -euo pipefail
        PASSED=0 FAILED=0 WARNED=0
        GREEN='' RED='' YELLOW='' NC=''
        pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
        fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
        warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
        docker() {
            if [ "$1" = "exec" ] && [ "$2" = "cron" ] && [ "$3" = "crontab" ] && [ "$4" = "-l" ] && [ "${5:-}" = "-u" ] && [ "${6:-}" = "cronjob" ]; then
                printf '# a comment\n*/30 * * * * /scripts/a.sh\n0 3 * * * /scripts/b.sh\n'
                return 0
            fi
            return 1
        }
        eval "$snippet"
    )

    if echo "$output" | grep -q "PASS: Cron has 2 scheduled job(s)"; then
        pass "reboot-test.sh's job_count still reports the correct count when real jobs are present"
    else
        fail "reboot-test.sh's job_count still reports the correct count when real jobs are present (output='$output')"
    fi
}

test_reboot_test_cron_reads_cronjob_crontab_not_roots() {
    local snippet output
    snippet=$(extract_reboot_test_cron_section)

    # Regression for the bug found live 2026-12-13: the check read root's
    # crontab (`crontab -l` with no -u), which in the Alpine cron image holds
    # five default `run-parts /etc/periodic/...` lines and none of ours. It
    # reported "Cron has 5 scheduled job(s)" and would have passed even with
    # /etc/crontabs/cronjob empty. The mock serves exactly that: root's
    # crontab has the Alpine defaults, cronjob's has no real jobs, so the
    # check must FAIL.
    output=$(
        set -euo pipefail
        PASSED=0 FAILED=0 WARNED=0
        GREEN='' RED='' YELLOW='' NC=''
        pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
        fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
        warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
        docker() {
            [ "$1" = "exec" ] && [ "$2" = "cron" ] && [ "$3" = "crontab" ] && [ "$4" = "-l" ] || return 1
            if [ "${5:-}" = "-u" ] && [ "${6:-}" = "cronjob" ]; then
                printf '# cronjob crontab, no real jobs\n'
            else
                printf '*/15\t*\t*\t*\t*\trun-parts /etc/periodic/15min\n0\t*\t*\t*\t*\trun-parts /etc/periodic/hourly\n0\t2\t*\t*\t*\trun-parts /etc/periodic/daily\n0\t3\t*\t*\t6\trun-parts /etc/periodic/weekly\n0\t5\t1\t*\t*\trun-parts /etc/periodic/monthly\n'
            fi
            return 0
        }
        eval "$snippet"
    )

    if echo "$output" | grep -q "FAIL: Cron has no scheduled jobs" \
        && ! echo "$output" | grep -q "PASS: Cron has"; then
        pass "reboot-test.sh counts the cronjob user's crontab, not root's Alpine run-parts defaults"
    else
        fail "reboot-test.sh counts the cronjob user's crontab, not root's Alpine run-parts defaults (output='$output')"
    fi
}

test_reboot_test_cron_unreadable_reports_cannot_read() {
    local snippet output
    snippet=$(extract_reboot_test_cron_section)

    # Previously untested: the original code called `docker exec cron
    # crontab -l` twice - once discarded (just to check reachability),
    # once captured for the count - which meant a transient failure on
    # specifically the *second* call could get silently misreported as
    # "no scheduled jobs" instead of "Cannot read cron jobs" (a real
    # finding from this PR's own review). The fix reads the crontab
    # exactly once, so there's now only a single failure mode to verify:
    # `docker exec` itself failing outright must still report clearly as
    # unreadable, not as zero jobs.
    output=$(
        set -euo pipefail
        PASSED=0 FAILED=0 WARNED=0
        GREEN='' RED='' YELLOW='' NC=''
        pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
        fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
        warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
        docker() { return 1; }
        eval "$snippet"
    )

    if echo "$output" | grep -q "FAIL: Cannot read cron jobs" \
        && ! echo "$output" | grep -qi "no scheduled jobs"; then
        pass "reboot-test.sh reports 'Cannot read cron jobs' distinctly when docker exec itself fails, not as zero jobs"
    else
        fail "reboot-test.sh reports 'Cannot read cron jobs' distinctly when docker exec itself fails, not as zero jobs (output='$output')"
    fi
}

test_reboot_test_cron_reads_crontab_exactly_once() {
    local snippet counter output
    snippet=$(extract_reboot_test_cron_section)
    counter=$(mktemp)
    echo 0 > "$counter"

    # Reproduces the specific race this PR's own review flagged: the old
    # code called `docker exec cron crontab -l` TWICE (once discarded,
    # just to check reachability; once captured, for the count) - if the
    # first call succeeded but a second, separate call transiently
    # failed, the old `|| true` fallback on that second call's pipe would
    # have silently reported "no scheduled jobs" instead of the more
    # accurate "Cannot read cron jobs". This mock succeeds on the first
    # invocation and fails on any subsequent one, matching that exact
    # worst case - the fixed code reads the crontab exactly once, so
    # there's no second call left to ever hit this mock's failure branch.
    output=$(
        set -euo pipefail
        PASSED=0 FAILED=0 WARNED=0
        GREEN='' RED='' YELLOW='' NC=''
        pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
        fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
        warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
        COUNTER_FILE="$counter"
        docker() {
            local n
            n=$(cat "$COUNTER_FILE")
            n=$((n + 1))
            echo "$n" > "$COUNTER_FILE"
            if [ "$n" -eq 1 ]; then
                printf '*/30 * * * * /scripts/a.sh\n'
                return 0
            fi
            return 1
        }
        eval "$snippet"
    )

    if echo "$output" | grep -q "PASS: Cron has 1 scheduled job(s)" \
        && [ "$(cat "$counter")" -eq 1 ]; then
        pass "reboot-test.sh reads the crontab exactly once, so a hypothetical second-read failure can no longer mask itself as zero jobs"
    else
        fail "reboot-test.sh reads the crontab exactly once, so a hypothetical second-read failure can no longer mask itself as zero jobs (output='$output', invocations=$(cat "$counter"))"
    fi
    rm -f "$counter"
}

test_count_encrypted_backups_empty_dir_returns_zero() {
    local func_src empty_dir result
    func_src=$(extract_bash_function "count_encrypted_backups" "$REPO_ROOT/scripts/reboot-test.sh")
    empty_dir=$(mktemp -d)

    result=$(
        set -euo pipefail
        eval "$func_src"
        count_encrypted_backups "$empty_dir"
    )

    # A single clean "0" line matters, not just a non-empty result: the
    # old `ls ... | wc -l || echo 0` shape (matching job_count's original
    # pattern) produced "0\n0" here - wc's own correct "0" plus a second
    # "0" from a fallback that fires anyway, since the pipe's overall exit
    # status still reflects `ls`'s failure under pipefail even though
    # `wc -l` itself succeeded. That multi-line value would break the
    # real code's `-gt 0` numeric comparison.
    if [ "$result" = "0" ]; then
        pass "count_encrypted_backups returns a single clean '0' on an empty directory"
    else
        fail "count_encrypted_backups returns a single clean '0' on an empty directory (result='$result')"
    fi
    rm -rf "$empty_dir"
}

test_count_encrypted_backups_counts_existing_files() {
    local func_src full_dir result
    func_src=$(extract_bash_function "count_encrypted_backups" "$REPO_ROOT/scripts/reboot-test.sh")
    full_dir=$(mktemp -d)
    touch "$full_dir/backup-2026-01-01.tar.gz.enc" "$full_dir/backup-2026-01-02.tar.gz.enc"

    result=$(
        set -euo pipefail
        eval "$func_src"
        count_encrypted_backups "$full_dir"
    )

    if [ "$result" = "2" ]; then
        pass "count_encrypted_backups counts existing matching files correctly"
    else
        fail "count_encrypted_backups counts existing matching files correctly (result='$result')"
    fi
    rm -rf "$full_dir"
}

test_latest_encrypted_backup_selects_newest_by_mtime() {
    local func_src full_dir result
    func_src=$(extract_bash_function "latest_encrypted_backup" "$REPO_ROOT/scripts/reboot-test.sh")
    full_dir=$(mktemp -d)
    # Deliberately distinct, out-of-alphabetical-order mtimes so a
    # regression to alphabetical/glob-order selection (instead of genuine
    # mtime comparison) would be caught - "backup-a" is alphabetically
    # first but is the actual newest file here.
    touch -d "2026-01-01 00:00:00" "$full_dir/backup-b-older.tar.gz.enc"
    touch -d "2026-01-03 00:00:00" "$full_dir/backup-a-newest.tar.gz.enc"
    touch -d "2026-01-02 00:00:00" "$full_dir/backup-c-middle.tar.gz.enc"

    result=$(
        set -euo pipefail
        eval "$func_src"
        latest_encrypted_backup "$full_dir"
    )

    if [ "$(basename "$result")" = "backup-a-newest.tar.gz.enc" ]; then
        pass "latest_encrypted_backup selects the actual newest file by mtime, not glob/alphabetical order"
    else
        fail "latest_encrypted_backup selects the actual newest file by mtime, not glob/alphabetical order (result='$result')"
    fi
    rm -rf "$full_dir"
}

test_latest_encrypted_backup_empty_dir_returns_empty_without_aborting() {
    local func_src empty_dir result
    func_src=$(extract_bash_function "latest_encrypted_backup" "$REPO_ROOT/scripts/reboot-test.sh")
    empty_dir=$(mktemp -d)

    # The real call site only reaches this function when backup_count > 0,
    # but the function itself should still degrade gracefully (empty
    # result, not an aborted script) on a non-matching glob given the
    # same nullglob approach as count_encrypted_backups() - this is what
    # actually closes the TOCTOU gap the old `ls -t | head -1` had if
    # every matching file were removed between the count and this call.
    result=$(
        set -euo pipefail
        eval "$func_src"
        latest_encrypted_backup "$empty_dir"
        echo "REACHED_END"
    )

    if [ "$(echo "$result" | tail -1)" = "REACHED_END" ] && [ -z "$(echo "$result" | head -1)" ]; then
        pass "latest_encrypted_backup returns an empty result without aborting on a non-matching glob"
    else
        fail "latest_encrypted_backup returns an empty result without aborting on a non-matching glob (result='$result')"
    fi
    rm -rf "$empty_dir"
}

test_reboot_test_empty_backup_dir_does_not_abort_and_prints_summary() {
    local snippet empty_dir output result
    snippet=$(extract_reboot_test_backups_tail)
    empty_dir=$(mktemp -d)

    # Reproduces the real bug's exact user-visible symptom: the old code
    # died silently right after printing "[Backups]" on a legitimately
    # empty (but existing) backup directory - "=== Summary ===" and the
    # final pass/fail/warning counts never printed at all.
    output=$(
        set -euo pipefail
        PASSED=0 FAILED=0 WARNED=0
        GREEN='' RED='' YELLOW='' NC=''
        pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
        fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
        warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
        BACKUP_DIR="$empty_dir"
        eval "$snippet"
    )
    result=$?

    if [ "$result" -eq 0 ] \
        && echo "$output" | grep -q "=== Summary ===" \
        && echo "$output" | grep -q "WARN: Backup directory exists but no backups found"; then
        pass "reboot-test.sh's Backups check survives a legitimately empty backup directory and still reaches its own Summary"
    else
        fail "reboot-test.sh's Backups check survives a legitimately empty backup directory and still reaches its own Summary (exit=$result, output='$output')"
    fi
    rm -rf "$empty_dir"
}

test_reboot_test_backup_dir_with_backups_still_reports_correct_count() {
    local snippet full_dir output result
    snippet=$(extract_reboot_test_backups_tail)
    full_dir=$(mktemp -d)
    touch "$full_dir/backup-2026-01-01.tar.gz.enc" "$full_dir/backup-2026-01-02.tar.gz.enc" "$full_dir/backup-2026-01-03.tar.gz.enc"

    output=$(
        set -euo pipefail
        PASSED=0 FAILED=0 WARNED=0
        GREEN='' RED='' YELLOW='' NC=''
        pass() { echo "PASS: $*"; PASSED=$((PASSED + 1)); }
        fail() { echo "FAIL: $*"; FAILED=$((FAILED + 1)); }
        warn_check() { echo "WARN: $*"; WARNED=$((WARNED + 1)); }
        BACKUP_DIR="$full_dir"
        eval "$snippet"
    )
    result=$?

    if [ "$result" -eq 0 ] \
        && echo "$output" | grep -q "=== Summary ===" \
        && echo "$output" | grep -q "PASS: 3 backup(s) in $full_dir"; then
        pass "reboot-test.sh's Backups check still reports the correct count when backups are present"
    else
        fail "reboot-test.sh's Backups check still reports the correct count when backups are present (exit=$result, output='$output')"
    fi
    rm -rf "$full_dir"
}

# --- queue-cleanup.sh: import-blocked "all unparseable" jq filter --------
# Bug found live this session: without explicit parens around each
# `length > 0`/`length == 0` clause, jq's `|` binds looser than `and`, so
# a real import-blocked item with no "Unable to parse file" message at
# all (a plain title mismatch) crashed with "jq: error ... boolean
# (false) has no length". That line isn't inside any if/&&/||/while
# condition, so under this script's `set -euo pipefail`, the crash killed
# queue-cleanup.sh's entire run right there - silently skipping every
# other check for that cycle too (handle_stalled never even ran).
# Confirmed live: a recurring block (Slow Horses) went completely
# unhandled for three days (2026-09-14 to 17) before being traced to this
# exact expression.
#
# Extracts the real jq filter straight out of the script source (rather
# than a hardcoded copy) so this test can't silently drift from what's
# actually deployed.

_queue_cleanup_all_unparseable_filter() {
    local line
    line=$(grep 'all_unparseable=\$(echo "\$item" | jq' "$REPO_ROOT/scripts/queue-cleanup.sh")
    line="${line#*jq \'}"
    line="${line%\'\)}"
    printf '%s' "$line"
}

test_queue_cleanup_all_unparseable_true_for_pure_brdisk_release() {
    local filter item result
    filter=$(_queue_cleanup_all_unparseable_filter)
    item='{"statusMessages":[{"title":"x","messages":["Unable to parse file: foo.mkv"]},{"title":"One or more movies expected in this release were not imported or missing","messages":["blah"]}]}'
    result=$(echo "$item" | jq "$filter" 2>&1)
    if [ "$result" = "true" ]; then
        pass "queue-cleanup all_unparseable: a pure BR-DISK unparseable release evaluates to true"
    else
        fail "queue-cleanup all_unparseable: a pure BR-DISK unparseable release evaluates to true" "got '$result'"
    fi
}

test_queue_cleanup_all_unparseable_false_for_title_mismatch_without_crashing() {
    # Regression case: this exact shape (no "Unable to parse file"
    # message at all) is what crashed live for The Odyssey (2026-09-19).
    local filter item result
    filter=$(_queue_cleanup_all_unparseable_filter)
    item='{"statusMessages":[{"title":"Movie title mismatch","messages":["automatic import is not possible"]}]}'
    result=$(echo "$item" | jq "$filter" 2>&1)
    if [ "$result" = "false" ]; then
        pass "queue-cleanup all_unparseable: a plain title-mismatch block evaluates to false, without a jq crash"
    else
        fail "queue-cleanup all_unparseable: a plain title-mismatch block evaluates to false, without a jq crash" "got '$result'"
    fi
}

test_queue_cleanup_all_unparseable_false_when_mixed_with_a_real_problem() {
    local filter item result
    filter=$(_queue_cleanup_all_unparseable_filter)
    item='{"statusMessages":[{"title":"x","messages":["Unable to parse file: foo.mkv"]},{"title":"Some other real problem","messages":["blah"]}]}'
    result=$(echo "$item" | jq "$filter" 2>&1)
    if [ "$result" = "false" ]; then
        pass "queue-cleanup all_unparseable: an unparseable file mixed with a genuinely different problem evaluates to false"
    else
        fail "queue-cleanup all_unparseable: an unparseable file mixed with a genuinely different problem evaluates to false" "got '$result'"
    fi
}

# --- queue-cleanup.sh: import-blocked auto-import scoping ------------------
# Bug found live 2026-10-25: the manualimport query passed seriesId, which
# makes Sonarr ignore `folder` and return the series' existing LIBRARY
# files. Auto-importing those onto themselves deleted every file, and
# jellyfin-cleanup.sh then deleted the whole series (MobLand, Rebecka
# Martinsson). Same extract-from-source approach as above.

_queue_cleanup_outside_count_filter() {
    local line
    line=$(grep 'outside_count=\$(echo "\$candidates" | jq' "$REPO_ROOT/scripts/queue-cleanup.sh")
    line="${line#*\"\$output_path\" \'}"
    line="${line%\'\)}"
    printf '%s' "$line"
}

_queue_cleanup_valid_candidates_filter() {
    local line
    line=$(grep 'valid_candidates=\$(echo "\$candidates" | jq' "$REPO_ROOT/scripts/queue-cleanup.sh")
    line="${line#*\"\$media_id\" \'}"
    line="${line%\'\)}"
    printf '%s' "$line"
}

test_queue_cleanup_manualimport_query_has_no_media_id() {
    if grep 'import_url=.*manualimport' "$REPO_ROOT/scripts/queue-cleanup.sh" | grep -qE 'seriesId=|movieId='; then
        fail "queue-cleanup: manualimport candidate query must not pass seriesId/movieId (makes the API ignore folder)"
    else
        pass "queue-cleanup: manualimport candidate query must not pass seriesId/movieId (makes the API ignore folder)"
    fi
}

test_queue_cleanup_outside_count_flags_library_files() {
    # The exact shape returned live for Rebecka Martinsson: library paths,
    # not the download folder.
    local filter result
    filter=$(_queue_cleanup_outside_count_filter)
    result=$(echo '[{"path":"/data/media/tv/Rebecka Martinsson/Season 2/S02E01.mkv"},{"path":"/data/torrents/complete/tv-sonarr/Rel/e01.mkv"}]' \
        | jq --arg out "/data/torrents/complete/tv-sonarr/Rel" "$filter" 2>&1)
    if [ "$result" = "1" ]; then
        pass "queue-cleanup outside_count: a library-path candidate is counted as outside the download folder"
    else
        fail "queue-cleanup outside_count: a library-path candidate is counted as outside the download folder" "got '$result'"
    fi
}

test_queue_cleanup_outside_count_accepts_folder_and_single_file() {
    local filter r1 r2
    filter=$(_queue_cleanup_outside_count_filter)
    r1=$(echo '[{"path":"/dl/Rel/a.mkv"},{"path":"/dl/Rel/sub/b.mkv"}]' | jq --arg out "/dl/Rel" "$filter" 2>&1)
    r2=$(echo '[{"path":"/dl/Rel.mkv"}]' | jq --arg out "/dl/Rel.mkv" "$filter" 2>&1)
    if [ "$r1" = "0" ] && [ "$r2" = "0" ]; then
        pass "queue-cleanup outside_count: files inside the folder, and a single-file download, are not flagged"
    else
        fail "queue-cleanup outside_count: files inside the folder, and a single-file download, are not flagged" "got '$r1' / '$r2'"
    fi
}

test_queue_cleanup_outside_count_rejects_sibling_prefix() {
    # /dl/Rel-other must not pass as being "inside" /dl/Rel.
    local filter result
    filter=$(_queue_cleanup_outside_count_filter)
    result=$(echo '[{"path":"/dl/Rel-other/a.mkv"}]' | jq --arg out "/dl/Rel" "$filter" 2>&1)
    if [ "$result" = "1" ]; then
        pass "queue-cleanup outside_count: a sibling folder sharing the name prefix is flagged"
    else
        fail "queue-cleanup outside_count: a sibling folder sharing the name prefix is flagged" "got '$result'"
    fi
}

test_queue_cleanup_valid_candidates_drops_other_series() {
    local filter result
    filter=$(_queue_cleanup_valid_candidates_filter)
    result=$(echo '[{"path":"a","rejections":[],"series":{"id":50}},{"path":"b","rejections":[],"series":{"id":7}},{"path":"c","rejections":[]},{"path":"d","rejections":[{"reason":"x"}],"series":{"id":50}}]' \
        | jq -c --argjson mid 50 "$filter" 2>&1 | jq -c '[.[].path]' 2>&1)
    if [ "$result" = '["a","c"]' ]; then
        pass "queue-cleanup valid_candidates: keeps unrejected same-series/unmatched files, drops other series and rejected"
    else
        fail "queue-cleanup valid_candidates: keeps unrejected same-series/unmatched files, drops other series and rejected" "got '$result'"
    fi
}

# --- queue-cleanup.sh: suspicious-release title filter ----------------------
# Archive-named releases (.zip/.rar/.7z) must be rejected as suspicious: a
# fake "Nocturne S01E04 ... CAKES.zip" (one bobok3.exe inside) slipped past
# the executable-only list on 2026-11-09. Pulls SUSPICIOUS_EXTENSIONS and
# the select() filter shape from the real script so it can't drift.

_queue_cleanup_suspicious_titles() {
    local exts
    exts=$(grep '^SUSPICIOUS_EXTENSIONS=' "$REPO_ROOT/scripts/queue-cleanup.sh" | cut -d'"' -f2)
    jq -c "[.records[] | select(.title | test(\"\\\\.(${exts})$\"; \"i\")) | .title]"
}

test_queue_cleanup_suspicious_flags_archive_and_exe_but_not_video() {
    local result
    result=$(echo '{"records":[{"title":"Nocturne S01E04 The Courier 1080p WEB H264 - CAKES.zip"},{"title":"Show.S01E01.1080p.RAR"},{"title":"Movie.2026.7z"},{"title":"Movie.2026.1080p.exe"},{"title":"Nocturne.2026.S01E03.1080p.WEB.H264-CAKES"},{"title":"Show.S01E02.1080p.mkv"},{"title":"Some.Zipper.Show.S01E01"}]}' \
        | _queue_cleanup_suspicious_titles 2>&1)
    if [ "$result" = '["Nocturne S01E04 The Courier 1080p WEB H264 - CAKES.zip","Show.S01E01.1080p.RAR","Movie.2026.7z","Movie.2026.1080p.exe"]' ]; then
        pass "queue-cleanup suspicious: flags .zip/.rar/.7z/.exe titles, leaves normal releases alone"
    else
        fail "queue-cleanup suspicious: flags .zip/.rar/.7z/.exe titles, leaves normal releases alone" "got '$result'"
    fi
}

# --- queue-cleanup.sh: pre-air grab filter ---------------------------------
# Sonarr RSS-grabbed a fake Nocturne S01E04 ~5.3 days before its air date
# (2026-11-09). handle_preair flags episode downloads airing more than
# PREAIR_GRACE_HOURS away. Filter is extracted from the real script source.

_queue_cleanup_preair_filter() {
    local line
    line=$(grep -F 'preair=$(echo "$queue" | jq' "$REPO_ROOT/scripts/queue-cleanup.sh")
    line="${line#*\'}"
    line="${line%\'\)}"
    printf '%s' "$line"
}

_queue_cleanup_preair_titles() {
    # $1 = queue JSON; fixed "now" = 2026-11-09T07:00:00Z, grace = 24h
    jq -c --argjson now 1794207600 --argjson grace 86400 "$(_queue_cleanup_preair_filter)" <<< "$1" 2>&1 | jq -c '[.[].title]' 2>&1
}

test_queue_cleanup_preair_flags_early_grab_only() {
    local result
    result=$(_queue_cleanup_preair_titles '{"records":[
        {"id":1,"downloadId":"A","title":"Nocturne S01E04 fake","episode":{"airDateUtc":"2026-11-13T05:00:00Z"}},
        {"id":2,"downloadId":"B","title":"airs in 12h (inside grace)","episode":{"airDateUtc":"2026-11-09T19:00:00Z"}},
        {"id":3,"downloadId":"C","title":"already aired","episode":{"airDateUtc":"2026-11-06T05:00:00Z"}},
        {"id":4,"downloadId":"D","title":"no air date","episode":{"airDateUtc":null}},
        {"id":5,"downloadId":"E","title":"fractional seconds","episode":{"airDateUtc":"2026-11-20T05:00:00.000Z"}}]}')
    if [ "$result" = '["Nocturne S01E04 fake","fractional seconds"]' ]; then
        pass "queue-cleanup preair: flags grabs >24h before air, skips inside-grace/aired/unknown"
    else
        fail "queue-cleanup preair: flags grabs >24h before air, skips inside-grace/aired/unknown" "got '$result'"
    fi
}

test_queue_cleanup_preair_season_pack_judged_once_by_earliest_episode() {
    local result
    result=$(_queue_cleanup_preair_titles '{"records":[
        {"id":10,"downloadId":"P","title":"unaired pack","episode":{"airDateUtc":"2026-11-27T05:00:00Z"}},
        {"id":11,"downloadId":"P","title":"unaired pack","episode":{"airDateUtc":"2026-11-20T05:00:00Z"}},
        {"id":20,"downloadId":"Q","title":"partly aired pack","episode":{"airDateUtc":"2026-11-06T05:00:00Z"}},
        {"id":21,"downloadId":"Q","title":"partly aired pack","episode":{"airDateUtc":"2026-11-20T05:00:00Z"}}]}')
    if [ "$result" = '["unaired pack"]' ]; then
        pass "queue-cleanup preair: season pack removed once, only when its earliest episode is unaired"
    else
        fail "queue-cleanup preair: season pack removed once, only when its earliest episode is unaired" "got '$result'"
    fi
}

# --- watched-cleanup: keep still-running series, mark for jellyfin-cleanup --
# Found 2026-11-10: jellyfin-watched-cleanup.sh removed still-running series
# (Dutton Ranch, Wild Cherry - status continuing, only S1 out) from Sonarr
# entirely with an import list exclusion, so future seasons would never be
# grabbed. It now only clears the watched files of a non-ended series and
# marks it in watched-cleared-series.json first, which jellyfin-cleanup.sh
# honors (otherwise its "sizeOnDisk 0 + monitored + was >0" rule would
# delete the emptied series 30 minutes later anyway).

_watched_cleanup_mock_curl() {
    # $1 = mock dir. Records "METHOD URL DATA marked=<0|1>" per call.
    cat > "$1/bin/curl" <<'MOCKEOF'
#!/usr/bin/env bash
method=GET; data=""; url=""; wcode=false
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift ;;
        -d) data="$2"; shift ;;
        -w) wcode=true; shift ;;
        -H|-o|--max-time) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
marked=0; [ -f "$CLEARED_FILE" ] && marked=1
echo "$method $url $data marked=$marked" >> "$CALL_LOG"
case "$method $url" in
    "GET "*"/episodefile?seriesId="*) echo '[{"id":11},{"id":12}]' ;;
    "GET "*"/episode?seriesId="*) echo '[{"id":1,"hasFile":true},{"id":2,"hasFile":false},{"id":3,"hasFile":true}]' ;;
    "PUT "*"/episode/monitor") $wcode && printf 202 ;;
    "DELETE "*"/episodefile/bulk") $wcode && printf 200 ;;
    *) exit 22 ;;
esac
MOCKEOF
    chmod +x "$1/bin/curl"
}

test_watched_cleanup_clear_running_series_marks_then_unmonitors_then_deletes() {
    local mockdir calls src_mark src_clear result
    mockdir=$(mktemp -d); mkdir -p "$mockdir/bin" "$mockdir/state"
    _watched_cleanup_mock_curl "$mockdir"
    src_mark=$(extract_bash_function "mark_series_cleared" "$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh")
    src_clear=$(extract_bash_function "clear_watched_series" "$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh")
    (
        set -euo pipefail
        export PATH="$mockdir/bin:$ORIGINAL_PATH" CALL_LOG="$mockdir/calls"
        STATE_DIR="$mockdir/state"; export CLEARED_FILE="$STATE_DIR/watched-cleared-series.json"
        CLEARED_TTL_DAYS=7; DRY_RUN=false; SONARR_URL="http://sonarr.invalid"; SONARR_KEY=k
        log() { :; }
        # curl-secrets.sh (sourced at the top of this file) wraps curl and
        # moves -d bodies onto an fd the mock can't see; it has its own
        # tests above, so call the mock directly here.
        unset -f curl
        eval "$src_mark"; eval "$src_clear"
        clear_watched_series 42 "Some Show"
    )
    result=$?
    calls=$(cat "$mockdir/calls" 2>/dev/null)
    if [ "$result" -eq 0 ] \
        && jq -e 'has("42")' "$mockdir/state/watched-cleared-series.json" >/dev/null 2>&1 \
        && echo "$calls" | grep -q '^PUT .*/episode/monitor {"episodeIds":\[1,3\],"monitored":false} marked=1$' \
        && echo "$calls" | grep -q '^DELETE .*/episodefile/bulk {"episodeFileIds":\[11,12\]} marked=1$' \
        && [ "$(echo "$calls" | grep -n '^PUT' | cut -d: -f1)" -lt "$(echo "$calls" | grep -n '^DELETE' | cut -d: -f1)" ]; then
        pass "watched-cleanup: running series is marked, then only file-bearing episodes unmonitored, then files deleted"
    else
        fail "watched-cleanup: running series is marked, then only file-bearing episodes unmonitored, then files deleted" "exit=$result calls=$calls"
    fi
    rm -rf "$mockdir"
}

test_watched_cleanup_clear_running_series_deletes_nothing_if_mark_fails() {
    local mockdir calls src_mark src_clear result
    mockdir=$(mktemp -d); mkdir -p "$mockdir/bin"
    _watched_cleanup_mock_curl "$mockdir"
    src_mark=$(extract_bash_function "mark_series_cleared" "$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh")
    src_clear=$(extract_bash_function "clear_watched_series" "$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh")
    (
        set -euo pipefail
        export PATH="$mockdir/bin:$ORIGINAL_PATH" CALL_LOG="$mockdir/calls"
        STATE_DIR="$mockdir/does-not-exist"; export CLEARED_FILE="$STATE_DIR/watched-cleared-series.json"
        CLEARED_TTL_DAYS=7; DRY_RUN=false; SONARR_URL="http://sonarr.invalid"; SONARR_KEY=k
        log() { :; }
        # curl-secrets.sh (sourced at the top of this file) wraps curl and
        # moves -d bodies onto an fd the mock can't see; it has its own
        # tests above, so call the mock directly here.
        unset -f curl
        eval "$src_mark"; eval "$src_clear"
        clear_watched_series 42 "Some Show"
    ) 2>/dev/null
    result=$?
    calls=$(cat "$mockdir/calls" 2>/dev/null)
    if [ "$result" -ne 0 ] && ! echo "$calls" | grep -qE '^(PUT|DELETE) '; then
        pass "watched-cleanup: no unmonitor/delete happens when the jellyfin-cleanup mark can't be written"
    else
        fail "watched-cleanup: no unmonitor/delete happens when the jellyfin-cleanup mark can't be written" "exit=$result calls=$calls"
    fi
    rm -rf "$mockdir"
}

test_watched_cleanup_mark_prunes_expired_entries() {
    local tmp src now result
    tmp=$(mktemp -d)
    now=$(date +%s)
    printf '{"1":%s,"2":%s}' "$((now - 8 * 86400))" "$((now - 86400))" > "$tmp/watched-cleared-series.json"
    src=$(extract_bash_function "mark_series_cleared" "$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh")
    result=$(
        set -euo pipefail
        STATE_DIR="$tmp"; CLEARED_FILE="$tmp/watched-cleared-series.json"; CLEARED_TTL_DAYS=7
        eval "$src"
        mark_series_cleared 3
        jq -c 'keys' "$CLEARED_FILE"
    )
    if [ "$result" = '["2","3"]' ]; then
        pass "watched-cleanup: mark adds the series and prunes entries past the TTL"
    else
        fail "watched-cleanup: mark adds the series and prunes entries past the TTL" "got '$result'"
    fi
    rm -rf "$tmp"
}

# Pinchflat-NGX (2026-12-13): YouTube downloads show up in Jellyfin as a
# /youtube "Shows" library with no TMDB/TVDB ids. The series branch of
# jellyfin-watched-cleanup.sh falls back to an exact title match against
# Sonarr, so a fully watched YouTube channel that shares a Sonarr series'
# name would get that unrelated series deleted with an import exclusion.
# library_items() must drop everything under /youtube before matching.
test_watched_cleanup_library_items_skips_youtube_library() {
    local func_src result
    func_src=$(extract_bash_function "library_items" "$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh")

    result=$(
        eval "$func_src"
        printf '%s' '{"Items":[
            {"Name":"Shark Tank","Path":"/tv/Shark Tank"},
            {"Name":"Shark Tank","Path":"/youtube/Shark Tank"},
            {"Name":"Root","Path":"/youtube"},
            {"Name":"Lookalike","Path":"/youtubers/Lookalike"},
            {"Name":"NoPath"}
        ]}' | library_items | jq -r '.Path // "none"' | tr '\n' ' '
    )

    if [ "$result" = "/tv/Shark Tank /youtubers/Lookalike none " ]; then
        pass "watched-cleanup's library_items drops /youtube items, keeps /tv, look-alike paths and path-less items"
    else
        fail "watched-cleanup's library_items drops /youtube items, keeps /tv, look-alike paths and path-less items (got '$result')"
    fi
}

test_watched_cleanup_uses_library_items_with_path_field() {
    local script="$REPO_ROOT/scripts/jellyfin-watched-cleanup.sh"
    # The filter only works if both loops actually go through it and the
    # requests ask Jellyfin for Path - otherwise .Path is always null and
    # every YouTube item silently passes through again.
    if [ "$(grep -c 'done < <(echo "$played_\(movies\|series\)" | library_items' "$script")" -eq 2 ] \
        && [ "$(grep -c "IncludeItemTypes=\(Movie\|Series\)&Fields=ProviderIds,Path" "$script")" -eq 2 ] \
        && ! grep -q "jq -c '.Items\[\]'" "$script"; then
        pass "watched-cleanup feeds both played loops through library_items and requests Fields=Path"
    else
        fail "watched-cleanup feeds both played loops through library_items and requests Fields=Path"
    fi
}

# pipeline-monitor.sh check_youtube_storage (Pinchflat-NGX, no profile-level
# retention). du/df are stubbed as shell functions; sizes are in KB like the real
# `du -sk` / `df -Pk` output. Runs the real function body out of the script.
run_youtube_storage_check() {
    # STUB_* names, not used_kb/free_kb: check_youtube_storage declares
    # `local used_kb`/`local free_kb` itself, and bash's dynamic scoping
    # would make the stubs below see those (empty) locals instead.
    local STUB_USED_KB="$1" STUB_FREE_KB="$2" dir_exists="$3" max_gb="${4:-100}"
    local func_src tmp
    func_src=$(extract_bash_function "check_youtube_storage" "$REPO_ROOT/scripts/pipeline-monitor.sh")
    tmp=$(mktemp -d)
    [ "$dir_exists" = yes ] && mkdir -p "$tmp/youtube"
    (
        set -euo pipefail
        ALERT_MESSAGES="" ISSUES=0
        log() { echo "LOG: $*"; }
        alert() { ALERT_MESSAGES="${ALERT_MESSAGES}${1};"; ISSUES=$((ISSUES + 1)); }
        timeout() { shift; "$@"; }
        du() { printf '%s\t%s\n' "$STUB_USED_KB" "${@: -1}"; }
        df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/sdb1 960000000 600000000 %s 66%% /mnt\n' "$STUB_FREE_KB"; }
        YOUTUBE_DIR="$tmp/youtube" MEDIA_MOUNT="$tmp" YOUTUBE_MAX_GB="$max_gb" MEDIA_MIN_FREE_GB=50
        eval "$func_src"
        check_youtube_storage >/dev/null
        echo "ISSUES=$ISSUES MSG=$ALERT_MESSAGES"
    )
    rm -rf "$tmp"
}

test_pipeline_monitor_youtube_storage_thresholds() {
    local gb=1048576 ok=true out
    out=$(run_youtube_storage_check $((20 * gb)) $((300 * gb)) yes)
    [[ "$out" == "ISSUES=0 MSG=" ]] || { ok=false; echo "  under limits: $out"; }
    out=$(run_youtube_storage_check $((101 * gb)) $((300 * gb)) yes)
    [[ "$out" == "ISSUES=1 MSG=YouTube downloads (Pinchflat-NGX) exceed the 100 GB limit"* ]] || { ok=false; echo "  over size: $out"; }
    out=$(run_youtube_storage_check $((20 * gb)) $((49 * gb)) yes)
    [[ "$out" == "ISSUES=1 MSG=Media SSD free space is below 50 GB;" ]] || { ok=false; echo "  low free: $out"; }
    out=$(run_youtube_storage_check 0 $((300 * gb)) no)
    [[ "$out" == "ISSUES=0 MSG=" ]] || { ok=false; echo "  missing dir: $out"; }
    out=$(run_youtube_storage_check $((20 * gb)) $((300 * gb)) yes "1OO")
    [[ "$out" == "ISSUES=1 MSG=YOUTUBE_MAX_GB / MEDIA_MIN_FREE_GB"* ]] || { ok=false; echo "  bad env: $out"; }
    if $ok; then
        pass "pipeline-monitor check_youtube_storage: size limit, free-space floor, missing dir and bad thresholds"
    else
        fail "pipeline-monitor check_youtube_storage: size limit, free-space floor, missing dir and bad thresholds"
    fi
}

test_pipeline_monitor_youtube_storage_alert_text_is_stable() {
    local gb=1048576 a b
    # The main section dedupes by hashing ALERT_MESSAGES - a message that
    # embedded the current size would re-send the same alert every run.
    a=$(run_youtube_storage_check $((101 * gb)) $((40 * gb)) yes)
    b=$(run_youtube_storage_check $((180 * gb)) $((12 * gb)) yes)
    if [ "$a" = "$b" ] && [[ "$a" == "ISSUES=2 "* ]]; then
        pass "pipeline-monitor check_youtube_storage alert text doesn't change with the measured values (dedupe-safe)"
    else
        fail "pipeline-monitor check_youtube_storage alert text doesn't change with the measured values (got '$a' vs '$b')"
    fi
}

test_jellyfin_cleanup_skips_series_cleared_by_watched_cleanup() {
    local filter result
    filter=$(awk '/deleted=\$\(echo "\$series" \| jq -c --argjson prev "\$prev_state" --argjson cleared "\$cleared" .$/{f=1; next} f && /^    .\)$/{exit} f' "$REPO_ROOT/scripts/jellyfin-cleanup.sh")
    result=$(echo '[
        {"id":1,"title":"manually deleted","monitored":true,"statistics":{"sizeOnDisk":0}},
        {"id":2,"title":"cleared on purpose","monitored":true,"statistics":{"sizeOnDisk":0}},
        {"id":3,"title":"still has files","monitored":true,"statistics":{"sizeOnDisk":5}}]' \
        | jq -c --argjson prev '{"1":10,"2":10,"3":10}' --argjson cleared '{"2":1}' "$filter" 2>&1 | jq -sc '[.[].title]' 2>&1)
    if [ -n "$filter" ] && [ "$result" = '["manually deleted"]' ]; then
        pass "jellyfin-cleanup: series emptied by watched-cleanup are not removed, manual deletions still are"
    else
        fail "jellyfin-cleanup: series emptied by watched-cleanup are not removed, manual deletions still are" "filter_len=${#filter} got '$result'"
    fi
}

# --- transmission-cleanup: superseded torrents --------------------------------
# Found 2026-11-10: torrents whose media is still in Sonarr but whose files
# the library no longer uses (Slow Horses S06E02 CAKES after the PROPER,
# duplicate Shark Tank S17 grabs) were kept seeding forever - only a whole
# series/movie leaving Sonarr/Radarr made a torrent "orphaned". The Mayday
# case (import never happened, torrent holds the only copy) must stay safe.

# Runs the real is_superseded() against a fake torrents tree.
# Args: scenario-setup function name. Prints "superseded" or "keep".
_run_is_superseded() {
    local setup="$1" tmp src
    tmp=$(mktemp -d)
    src=$(extract_bash_function "is_superseded" "$REPO_ROOT/scripts/transmission-cleanup.sh")
    mkdir -p "$tmp/torrents/complete/tv-sonarr/Show.S01E01" "$tmp/torrents/complete/radarr/Movie" "$tmp/library" "$tmp/bin" "$tmp/cache"
    (
        set -uo pipefail
        unset -f curl
        TMP="$tmp"; NOW=$(date +%s); SUPERSEDED_GRACE_HOURS=48
        VIDEO_EXT_RE=$(grep "^VIDEO_EXT_RE=" "$REPO_ROOT/scripts/transmission-cleanup.sh" | cut -d"'" -f2)
        SAMPLE_RE=$(grep "^SAMPLE_RE=" "$REPO_ROOT/scripts/transmission-cleanup.sh" | cut -d"'" -f2)
        TORRENTS_HOST_ROOT="$tmp/torrents"; EP_CACHE="$tmp/cache"; SID=x
        SONARR_URL="http://sonarr.invalid"; SONARR_KEY=k
        RADARR_SETTLED="$tmp/radarr_settled"; : > "$RADARR_SETTLED"
        HISTORY_MAP="$tmp/history"; printf 'S:abc:7\nE:abc:101\nE:abc:102\n' > "$HISTORY_MAP"
        EP_HASFILE='[{"id":101,"hasFile":true,"monitored":true},{"id":102,"hasFile":true,"monitored":true},{"id":103,"hasFile":false,"monitored":true}]'
        TORRENT_FILES='["Show.S01E01/show.s01e01.mkv","Show.S01E01/Sample/show-sample.mkv","Show.S01E01/show.nfo"]'
        DLDIR=/downloads/complete/tv-sonarr; DONE=$((NOW - 72 * 3600)); MOVIE=""; SERIES=7
        echo data > "$tmp/torrents/complete/tv-sonarr/Show.S01E01/show.s01e01.mkv"
        mkdir -p "$tmp/torrents/complete/tv-sonarr/Show.S01E01/Sample"
        echo s > "$tmp/torrents/complete/tv-sonarr/Show.S01E01/Sample/show-sample.mkv"
        "$setup"
        cat > "$tmp/bin/curl" <<MOCKEOF
#!/usr/bin/env bash
echo '$EP_HASFILE'
MOCKEOF
        chmod +x "$tmp/bin/curl"
        export PATH="$tmp/bin:$ORIGINAL_PATH"
        transmission_rpc() { echo "{\"arguments\":{\"torrents\":[{\"files\":$(echo "$TORRENT_FILES" | jq -c 'map({name: .})')}]}}"; }
        eval "$src"
        if is_superseded 1 "$DLDIR" "$DONE" "$MOVIE" "$SERIES" abc; then echo superseded; else echo keep; fi
    )
    rm -rf "$tmp"
}

_sc_base() { :; }
_sc_hardlinked() { ln "$TMP/torrents/complete/tv-sonarr/Show.S01E01/show.s01e01.mkv" "$TMP/library/ep.mkv"; }
_sc_mayday() { EP_HASFILE='[{"id":101,"hasFile":true,"monitored":true},{"id":102,"hasFile":false,"monitored":true}]'; }
_sc_cleared_on_purpose() { EP_HASFILE='[{"id":101,"hasFile":false,"monitored":false},{"id":102,"hasFile":false,"monitored":false}]'; }
_sc_cleared_but_linked() { _sc_cleared_on_purpose; _sc_hardlinked; }
_sc_in_grace() { DONE=$((NOW - 24 * 3600)); }
_sc_only_sample() { TORRENT_FILES='["Show.S01E01/Sample/show-sample.mkv"]'; }
_sc_other_category() { DLDIR=/downloads/complete/ebooks-incoming; }
_sc_missing_file() { TORRENT_FILES='["Show.S01E01/gone.mkv"]'; }
_sc_dotdot() { TORRENT_FILES='["../../library/ep.mkv"]'; }
_sc_movie_with_file() { MOVIE=5; SERIES=""; DLDIR=/downloads/complete/radarr; TORRENT_FILES='["Movie/movie.mkv"]'; echo m > "$TMP/torrents/complete/radarr/Movie/movie.mkv"; echo 5 > "$RADARR_SETTLED"; }
_sc_movie_no_file() { _sc_movie_with_file; : > "$RADARR_SETTLED"; }

test_transmission_cleanup_superseded_detection() {
    local sc expected got all_ok=true details=""
    for pair in base:superseded hardlinked:keep mayday:keep in_grace:keep only_sample:keep \
                other_category:keep missing_file:keep dotdot:keep movie_with_file:superseded movie_no_file:keep \
                cleared_on_purpose:superseded cleared_but_linked:keep; do
        sc="${pair%%:*}"; expected="${pair#*:}"
        got=$(_run_is_superseded "_sc_$sc" 2>&1)
        if [ "$got" != "$expected" ]; then all_ok=false; details="$details $sc=$got(want $expected)"; fi
    done
    if $all_ok; then
        pass "transmission-cleanup: superseded only when library has another file and nothing links to this torrent (12 scenarios incl. Mayday)"
    else
        fail "transmission-cleanup: superseded only when library has another file and nothing links to this torrent (12 scenarios incl. Mayday)" "$details"
        echo "  details:$details"
    fi
}

test_transmission_cleanup_radarr_settled_list() {
    local line result
    line=$(grep -F "awk '\$2 == \"true\" || \$3 == \"false\"" "$REPO_ROOT/scripts/transmission-cleanup.sh")
    result=$(
        tmp=$(mktemp -d)
        RADARR_IDS="$tmp/ids"; RADARR_SETTLED="$tmp/settled"
        printf '1 true true\n2 false true\n3 false false\n4 true false\n' > "$RADARR_IDS"
        eval "$line"
        tr '\n' ' ' < "$RADARR_SETTLED"
        rm -rf "$tmp"
    )
    if [ -n "$line" ] && [ "$result" = "1 3 4 " ]; then
        pass "transmission-cleanup: Radarr 'settled' = has a file or unmonitored; monitored-without-file (Mayday) excluded"
    else
        fail "transmission-cleanup: Radarr 'settled' = has a file or unmonitored; monitored-without-file (Mayday) excluded" "got '$result'"
    fi
}

# --- run everything -------------------------------------------------------

test_env_set_preserves_inode
test_env_set_leaves_unrelated_values_alone
test_env_set_preserves_equals_in_value
test_env_set_appends_new_key
test_api_header_secret_not_in_argv
test_smtp_credentials_not_in_argv
test_data_body_not_in_argv
test_data_at_file_reference_passes_through_untouched
test_data_raw_at_prefix_is_still_literal
test_values_still_reach_curl_via_fd
test_no_secrets_no_op_passthrough
test_newline_in_header_rejected
test_wait_for_service_survives_transport_failure
test_wait_for_service_still_detects_transmission_409
test_api_call_has_timeouts_and_preserves_existing_flags
test_fetch_existing_returns_body_on_success
test_fetch_existing_reports_http_error_distinctly
test_fetch_existing_distinguishes_transport_failure
test_init_setup_no_unguarded_curl_sf
test_caddy_marker_check_uses_strings_not_bare_grep
test_download_geodb_success_installs_db_atomically
test_download_geodb_http_error_leaves_no_db_file
test_download_geodb_transport_error_leaves_no_db_file
test_download_geodb_invalid_archive_leaves_no_db_file
test_download_geodb_extracted_without_marker_leaves_no_db_file
test_caddy_entrypoint_does_not_start_caddy_when_geodb_fails
test_caddy_entrypoint_redownloads_when_existing_db_file_is_invalid
test_caddy_entrypoint_starts_caddy_when_geodb_succeeds
test_caddy_entrypoint_refuses_caddy_if_geodb_reports_success_but_file_missing
test_ebook_pipeline_libraries_fetch_has_timeouts
test_ebook_pipeline_unsafe_torrent_name
test_resolve_ebooks_library_id_returns_id_on_success
test_resolve_ebooks_library_id_reports_parse_failure_without_aborting_caller
test_trigger_audiobookshelf_scan_has_timeouts
test_trigger_audiobookshelf_scan_success
test_trigger_audiobookshelf_scan_http_error
test_trigger_audiobookshelf_scan_transport_failure_does_not_abort_caller
test_fetch_completed_torrents_rpc_failure_preserves_existing_file
test_fetch_completed_torrents_malformed_json_preserves_existing_file
test_fetch_completed_torrents_success_replaces_file
test_fetch_completed_torrents_scratch_file_shares_out_file_directory
test_fetch_completed_torrents_mktemp_failure_is_reported_not_silently_successful
test_fetch_completed_torrents_mv_failure_is_reported_not_silently_successful
test_fetch_completed_torrents_failure_does_not_abort_caller
test_reboot_test_job_count_zero_jobs_reports_cleanly
test_reboot_test_job_count_nonzero_jobs_reports_correct_count
test_reboot_test_cron_reads_cronjob_crontab_not_roots
test_reboot_test_cron_unreadable_reports_cannot_read
test_reboot_test_cron_reads_crontab_exactly_once
test_count_encrypted_backups_empty_dir_returns_zero
test_count_encrypted_backups_counts_existing_files
test_latest_encrypted_backup_selects_newest_by_mtime
test_latest_encrypted_backup_empty_dir_returns_empty_without_aborting
test_reboot_test_empty_backup_dir_does_not_abort_and_prints_summary
test_reboot_test_backup_dir_with_backups_still_reports_correct_count
test_queue_cleanup_all_unparseable_true_for_pure_brdisk_release
test_queue_cleanup_all_unparseable_false_for_title_mismatch_without_crashing
test_queue_cleanup_all_unparseable_false_when_mixed_with_a_real_problem
test_queue_cleanup_manualimport_query_has_no_media_id
test_queue_cleanup_outside_count_flags_library_files
test_queue_cleanup_outside_count_accepts_folder_and_single_file
test_queue_cleanup_outside_count_rejects_sibling_prefix
test_queue_cleanup_valid_candidates_drops_other_series
test_queue_cleanup_suspicious_flags_archive_and_exe_but_not_video
test_queue_cleanup_preair_flags_early_grab_only
test_queue_cleanup_preair_season_pack_judged_once_by_earliest_episode
test_watched_cleanup_clear_running_series_marks_then_unmonitors_then_deletes
test_watched_cleanup_clear_running_series_deletes_nothing_if_mark_fails
test_watched_cleanup_mark_prunes_expired_entries
test_watched_cleanup_library_items_skips_youtube_library
test_watched_cleanup_uses_library_items_with_path_field
test_pipeline_monitor_youtube_storage_thresholds
test_pipeline_monitor_youtube_storage_alert_text_is_stable
test_jellyfin_cleanup_skips_series_cleared_by_watched_cleanup
test_transmission_cleanup_superseded_detection
test_transmission_cleanup_radarr_settled_list

echo
echo "$PASS_COUNT passed, $FAIL_COUNT failed"
[ "$FAIL_COUNT" -eq 0 ]
