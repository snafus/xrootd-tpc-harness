#!/usr/bin/env bash

# The retry of a block in the multi-stream pull in blocks.
#
# A request that fails is made again for the part of its block that is
# missing, unless the failure is one that asking again is known not to cure.
# The tests show, for a fault in the block that holds the byte at 70 MiB:
#   - that the stream asks for the rest only, and the file and its stored
#     checksum are right;
#   - how many tries a block gets, and how long the stream waits;
#   - what is not retried;
#   - what the log, the client and the counters are told.
#
# Skipped unless the XRootD in use has the mode.

load helper.bash

# Six blocks of 32 MiB; the last is short.  The faults are put in the third.
readonly SIZE=$((160 * MIB + 4321))
readonly BLOCK=$((32 * MIB))
readonly FIRST=$((2 * BLOCK))
readonly LAST=$((3 * BLOCK - 1))
readonly AT=$((70 * MIB))
readonly STREAMS=4

setup() {
	require_blocks_mode
	cd "$BATS_TEST_TMPDIR"
	launch_source
}

teardown() {
	stop_servers
}

# pull_with QUERY: a pull of the test file whose source has that fault
pull_with() {
	pull_and_classify "/f/${SIZE}/t?$1" file_dst "$SIZE" "$STREAMS"
}

# The requests the source had for the block with the fault, one a line.
block_requests() {
	requests_within "$FIRST" "$LAST"
}

# field NAME LINE: the value of name= in a log line
field() {
	sed -n "s/.*[ ,]$1=\([^,;]*\).*/\1/p" <<<"$2"
}

# -- a failure that passes ------------------------------------------------------

@test "a connection closed part way: the stream asks for the rest of its block only" {
	local retry

	start_blocks
	pull_with "fault=drop&rst=0&after=1000000&times=1&at=${AT}"
	assert_pull_succeeded

	# Two requests for the block: all of it, then from the byte after the
	# last one received.  Nothing was asked for twice.
	run block_requests
	[[ "${lines[0]}" == "${FIRST}-${LAST} 206 1000000 drop" ]] || fail "the first request: ${lines[0]}"
	[[ "${lines[1]}" == "$((FIRST + 1000000))-${LAST} 206 $((BLOCK - 1000000)) none" ]] ||
		fail "the second request: ${lines[1]}"
	[[ "${#lines[@]}" == 2 ]] || fail "${#lines[@]} requests for the block: $output"

	# One line for the retry, at a level that is on by default; the success
	# line counts it.
	retry=$(logged BLOCK_RETRY)
	[[ "$(wc -l <<<"$retry")" == 1 ]] || fail "retries logged: $retry"
	[[ "$retry" =~ stream=[1-4],\ workers=4,\ block=${FIRST}-${LAST},\ attempt=1,\ kept=1000000,\ wait_seconds=2\.[0-4][0-9]*,\ cause=libcurl:\ .*\;\ asking\ again\ for\ the\ rest\ of\ the\ block ]] ||
		fail "the retry line is not as expected: $retry"
	[[ "$(logged TRANSFER_SUCCESS)" == *"mode=blocks, workers=4, blocks=6, retries=1,"* ]] ||
		fail "the success line is not as expected: $(logged TRANSFER_SUCCESS)"
	[[ -z "$(logged STREAM_FAIL)" ]] || fail "a failure was logged: $(logged STREAM_FAIL)"
	if command -v xrdfs >/dev/null; then
		[[ "$(counter in_blocks_requests_retried)" == 1 ]] || fail "in_blocks_requests_retried is $(counter in_blocks_requests_retried)"
		[[ "$(counter in_blocks_succeeded_after_retry)" == 1 ]] || fail "in_blocks_succeeded_after_retry is $(counter in_blocks_succeeded_after_retry)"
		[[ "$(counter in_blocks_failed_retries_used_up)" == 0 ]] || fail "in_blocks_failed_retries_used_up is $(counter in_blocks_failed_retries_used_up)"
		[[ "$(counter in_blocks_failed)" == 0 ]] || fail "in_blocks_failed is $(counter in_blocks_failed)"
	fi
	assert_destination_alive
}

@test "the checksum stored with the file is right after a retry" {
	# The request breaks in the middle of a write of 4 MiB, so that the next
	# try goes on filling the same write.  assert_pull_succeeded compares the
	# checksum the storage computed while writing with that of the source.
	TPC_CHECKSUM=1 start_blocks
	pull_with "fault=drop&after=$((5 * MIB + 123))&times=1&at=${AT}"
	assert_pull_succeeded
	[[ "$checksum" == ok ]] || fail "the stored checksum is $checksum"
	[[ "$(logged BLOCK_RETRY | wc -l)" == 1 ]] || fail "retries logged: $(logged BLOCK_RETRY)"
	# The storage did not give its checksum up on the way.
	! grep -qE "bytes missing at offset|checksum was not set" "$BATS_TEST_TMPDIR/xrootd_dst.log" ||
		fail "the storage gave up on the checksum"
}

@test "a fault met again by each retry is retried as long as the block moves" {
	# Four breaks, each after another 5 MB: more than the three attempts,
	# which count the tries that bring less than one write (4 MiB here).
	start_blocks "http_multi.retry 3 0"
	pull_with "fault=drop&rst=0&after=5000000&times=4&at=${LAST}"
	assert_pull_succeeded
	[[ "$(logged BLOCK_RETRY | wc -l)" == 4 ]] || fail "retries logged: $(logged BLOCK_RETRY)"
	[[ "$(logged BLOCK_RETRY | tail -1)" == *"attempt=4, kept=20000000, wait_seconds=0.000,"* ]] ||
		fail "the last retry line: $(logged BLOCK_RETRY | tail -1)"
	run block_requests
	[[ "${lines[4]}" == "$((FIRST + 20000000))-${LAST} 206 $((BLOCK - 20000000)) none" ]] ||
		fail "the last request: ${lines[4]}"
	[[ "$(logged TRANSFER_SUCCESS)" == *"retries=4,"* ]] || fail "$(logged TRANSFER_SUCCESS)"
}

@test "a 503 is retried, after the wait the source asks for" {
	local wait

	start_blocks
	pull_with "fault=status&code=503&retry_after=4&times=1&at=${AT}"
	assert_pull_succeeded
	[[ "$(logged BLOCK_RETRY)" == *"attempt=1, kept=0, wait_seconds=4."*", retry_after=4, cause=status 503; injected failure; asking again"* ]] ||
		fail "the retry line is not as expected: $(logged BLOCK_RETRY)"
	# The source saw the second request at least 4 s after the first.
	wait=$(curl --silent "${SRC_URL}/_stats" | python3 -c '
import json, sys
log = [r for r in json.load(sys.stdin) if r["method"] == "GET" and (r["range"] or "").startswith("bytes='"$FIRST"'-")]
print(int(log[1]["start"] - log[0]["end"]))')
	((wait >= 4 && wait <= 6)) || fail "the second request came $wait s after the 503"
}

@test "every stream fails at once and every one recovers" {
	start_blocks "http_multi.retry 3 1"
	pull_with "fault=status&code=500&times=4"
	assert_pull_succeeded
	[[ "$(logged BLOCK_RETRY | wc -l)" == 4 ]] || fail "retries logged: $(logged BLOCK_RETRY)"
	[[ "$(logged TRANSFER_SUCCESS)" == *"retries=4,"* ]] || fail "$(logged TRANSFER_SUCCESS)"
}

@test "a stream that gets no more data is ended, named in the log, and goes on" {
	local retry

	# tpc.timeout is "6 12" in the test configuration.
	start_blocks
	TPC_MAX_TIME=60 pull_with "fault=stall&after=1000000&secs=60&times=1&at=${AT}"
	assert_pull_succeeded
	retry=$(logged BLOCK_RETRY)
	[[ "$retry" =~ block=${FIRST}-${LAST},\ attempt=1,\ kept=1000000,\ wait_seconds=2\.[0-4][0-9]*,\ idle_seconds=[0-9]+,\ limit=6,\ cause=stall ]] ||
		fail "the retry line is not as expected: $retry"
	# The request that stalled is still open at the source, and not in its
	# log yet; the one that followed asked for the rest.
	run block_requests
	[[ "$output" == *"$((FIRST + 1000000))-${LAST} 206 $((BLOCK - 1000000)) none"* ]] ||
		fail "no request for the rest of the block: $output"
	[[ -z "$(logged MULTISTREAM_STALL)" ]] || fail "the whole pull was taken for stalled: $(logged MULTISTREAM_STALL)"
}

@test "a response that breaks off after its last byte is complete" {
	# A chunked body with all its data, closed without the last, empty
	# chunk: nothing is missing, so nothing is asked for again.
	start_blocks
	pull_with "fault=chunked&end=0&times=1&at=${AT}"
	assert_pull_succeeded
	[[ "$(source_faults)" == 1 ]] || fail "the source applied its fault $(source_faults) times"
	[[ -z "$(logged BLOCK_RETRY)" ]] || fail "a retry was made: $(logged BLOCK_RETRY)"
	run block_requests
	[[ "${#lines[@]}" == 1 ]] || fail "${#lines[@]} requests for the block: $output"
}

# -- a failure that stays ---------------------------------------------------------

@test "the tries of a block are used up by a source that keeps failing it" {
	local began=$SECONDS waits

	start_blocks
	pull_with "fault=status&code=503&at=${AT}"
	assert_failed_because "Remote side failed with status code 503"
	[[ "$message" =~ stream\ [1-4]\ of\ 4,\ block\ bytes\ ${FIRST}-${LAST},\ after\ 3\ attempts ]] ||
		fail "the verdict does not name the block and the attempts: $message"
	# Three requests, and waits of 2 s and then 4 s (and their random part).
	[[ "$(source_faults)" == 3 ]] || fail "the source applied its fault $(source_faults) times, 3 expected"
	waits=$(logged BLOCK_RETRY | sed 's/.*wait_seconds=\([0-9]*\)\..*/\1/' | tr '\n' ' ')
	[[ "$waits" == "2 4 " ]] || fail "the waits were '$waits'"
	((SECONDS - began >= 6 && SECONDS - began < 20)) || fail "the pull took $((SECONDS - began)) s to fail"
	[[ "$(logged STREAM_FAIL)" == *"block=${FIRST}-${LAST}, received=0, attempts=3, cause=status 503"* ]] ||
		fail "the failure line is not as expected: $(logged STREAM_FAIL)"
	[[ "$(logged MULTISTREAM_FAIL)" == *"tpc_status=503;"*"after 3 attempts"* ]] ||
		fail "the verdict line is not as expected: $(logged MULTISTREAM_FAIL)"
	if command -v xrdfs >/dev/null; then
		[[ "$(counter in_blocks_requests_retried)" == 2 ]] || fail "in_blocks_requests_retried is $(counter in_blocks_requests_retried)"
		[[ "$(counter in_blocks_failed_retries_used_up)" == 1 ]] || fail "in_blocks_failed_retries_used_up is $(counter in_blocks_failed_retries_used_up)"
		[[ "$(counter in_blocks_succeeded_after_retry)" == 0 ]] || fail "in_blocks_succeeded_after_retry is $(counter in_blocks_succeeded_after_retry)"
	fi
	assert_destination_alive
}

@test "a block that moves on every try and never ends is held to the most tries" {
	# Every request for the end of the block breaks after 5 MB.  Each try
	# brings more than a write, so the attempts are never used up; the cap
	# of 5 ends it.
	start_blocks "http_multi.retry 3 0 5"
	pull_with "fault=drop&rst=0&after=5000000&at=${LAST}"
	assert_failed_because "HTTP library failure"
	[[ "$message" == *"after 5 attempts"* ]] || fail "the verdict does not give the attempts: $message"
	run block_requests
	[[ "${#lines[@]}" == 5 ]] || fail "${#lines[@]} requests for the block: $output"
	[[ "$(logged STREAM_FAIL)" == *"received=25000000, attempts=5, cause=libcurl:"* ]] ||
		fail "the failure line is not as expected: $(logged STREAM_FAIL)"
}

@test "a source that lets a little through on every try is not taken to be moving" {
	# 1 MB a try, less than one write: three tries, as for a source that
	# sends nothing.  What was received is kept all the same.
	start_blocks "http_multi.retry 3 0"
	pull_with "fault=drop&rst=0&after=1000000&at=${LAST}"
	assert_failed_because "HTTP library failure"
	[[ "$message" == *"after 3 attempts"* ]] || fail "the verdict does not give the attempts: $message"
	run block_requests
	[[ "${lines[2]}" == "$((FIRST + 2000000))-${LAST} 206 1000000 drop" ]] || fail "the third request: ${lines[2]}"
	[[ "${#lines[@]}" == 3 ]] || fail "${#lines[@]} requests for the block: $output"
}

# bats test_tags=slow
@test "a source that goes silent fails the pull after its tries, the later ones with the shorter time" {
	local began=$SECONDS limits

	# No byte for any request of the block.  12 s for the first byte of the
	# first try, 6 s for the two that follow, and waits of 2 s and 4 s.
	start_blocks
	TPC_MAX_TIME=90 pull_with "fault=stall&after=0&secs=80&at=${AT}"
	assert_failed_because "no bytes have been received from the source"
	[[ "$message" =~ in\ 6\ seconds\;\ stream\ [1-4]\ of\ 4,\ block\ bytes\ ${FIRST}-${LAST},\ after\ 3\ attempts ]] ||
		fail "the verdict is not as expected: $message"
	limits=$(logged BLOCK_RETRY | sed 's/.*limit=\([0-9]*\).*/\1/' | tr '\n' ' ')
	[[ "$limits" == "12 6 " ]] || fail "the times allowed were '$limits'"
	((SECONDS - began >= 30 && SECONDS - began < 45)) || fail "the pull took $((SECONDS - began)) s to fail"
	[[ -z "$(logged MULTISTREAM_STALL)" ]] || fail "the whole pull was taken for stalled: $(logged MULTISTREAM_STALL)"
	assert_destination_alive
}

# -- what is not retried ------------------------------------------------------------

# not_retried QUERY TEXT: the pull fails on the first answer with the fault
not_retried() {
	start_blocks
	pull_with "$1"
	assert_failed_because "$2"
	[[ -z "$(logged BLOCK_RETRY)" ]] || fail "a retry was made: $(logged BLOCK_RETRY)"
	[[ "$message" != *"attempts"* ]] || fail "the verdict counts attempts: $message"
	[[ "$(source_faults)" == 1 ]] || fail "the source applied its fault $(source_faults) times, 1 expected"
	assert_destination_alive
}

@test "not retried: a 404" {
	not_retried "fault=status&code=404&at=${AT}" "Remote side failed with status code 404"
	# The text the source gave as the reason reaches the client.
	[[ "$message" == *"injected failure"* ]] || fail "the verdict does not give the text of the source: $message"
}

@test "not retried: a 403" {
	not_retried "fault=status&code=403&at=${AT}" "Remote side failed with status code 403"
}

@test "not retried: the whole file in answer to a range" {
	not_retried "fault=norange&times=1&at=${AT}" "did not return the requested range"
}

@test "not retried: a source file that changed" {
	not_retried "fault=changed&times=1&at=${AT}" "The source file changed during the transfer"
}

@test "not retried: a body longer than its range" {
	not_retried "fault=chunked&by=-1000&times=1&at=${AT}" "bytes for the range"
}

# after_one_retry THEN TEXT: the first request for the block breaks, and the
# answer to the retry has the fault THEN, which fails the pull.
after_one_retry() {
	start_blocks "http_multi.retry 3 0"
	pull_with "fault=drop&rst=0&after=1000000&times=1&then=$1&at=${AT}"
	assert_failed_because "$2"
	[[ "$message" == *"after 2 attempts"* ]] || fail "the verdict does not give the attempts: $message"
	[[ "$(logged BLOCK_RETRY | wc -l)" == 1 ]] || fail "retries logged: $(logged BLOCK_RETRY)"
	run block_requests
	[[ "${#lines[@]}" == 2 ]] || fail "${#lines[@]} requests for the block: $output"
	assert_destination_alive
}

@test "a retry that is answered with the whole file fails the pull" {
	after_one_retry "norange" "did not return the requested range"
}

@test "a retry that is answered with 416 fails the pull" {
	after_one_retry "status&code=416" "Remote side failed with status code 416"
}

@test "a retry that finds the source file changed fails the pull" {
	after_one_retry "changed" "The source file changed during the transfer"
}

@test "http_multi.retry 1: the first failure fails the pull" {
	start_blocks "http_multi.retry 1"
	grep -q "a block that fails is not tried again" "$BATS_TEST_TMPDIR/xrootd_dst.log" ||
		fail "the server does not say that it does not retry"
	pull_with "fault=drop&rst=0&after=1000000&times=1&at=${AT}"
	assert_failed_because "HTTP library failure"
	[[ -z "$(logged BLOCK_RETRY)" ]] || fail "a retry was made: $(logged BLOCK_RETRY)"
	[[ "$message" != *"attempts"* ]] || fail "the verdict counts attempts: $message"
	if command -v xrdfs >/dev/null; then
		[[ "$(counter in_blocks_failed_retries_used_up)" == 0 ]] || fail "in_blocks_failed_retries_used_up is $(counter in_blocks_failed_retries_used_up)"
	fi
}

# -- stopping -----------------------------------------------------------------------

@test "a pull that fails does not wait for a stream that is waiting to retry" {
	local began=$SECONDS

	# The first request the source gets is told to come back in 30 s; the
	# second is answered as from another version of the file, which fails
	# the pull when the next answer is compared with it.
	start_blocks
	pull_with "fault=status&code=503&retry_after=30&times=1&then=changed"
	assert_failed_because "The source file changed during the transfer"
	[[ "$(logged BLOCK_RETRY)" == *"wait_seconds=3"* ]] || fail "no stream was waiting: $(logged BLOCK_RETRY)"
	((SECONDS - began < 15)) || fail "the pull took $((SECONDS - began)) s to fail"
	assert_destination_alive
}

# -- settings -----------------------------------------------------------------------

@test "the server says at start how it retries" {
	start_blocks
	grep -q "a block that fails gets 3 tries without progress and 10 in all, the second after 2 seconds" \
		"$BATS_TEST_TMPDIR/xrootd_dst.log" || fail "the default is not as expected"
	stop_servers
	launch_source
	rm -f "$BATS_TEST_TMPDIR/xrootd_dst.log"
	# More attempts than the default cap: the cap follows.
	start_blocks "http_multi.retry 20 5"
	grep -q "a block that fails gets 20 tries without progress and 20 in all, the second after 5 seconds" \
		"$BATS_TEST_TMPDIR/xrootd_dst.log" || fail "the settings are not the ones given"
}
