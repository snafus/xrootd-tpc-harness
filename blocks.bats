#!/usr/bin/env bash

# The multi-stream pull in blocks (http_multi.mode blocks): its settings, its
# limits, what it logs, what it tells the client and what a failed pull
# leaves.  threads.bats has the tests of the threads themselves, and
# checksum-modes.bats those of the checksum.
#
# Skipped unless the XRootD in use has the mode.

load helper.bash

readonly SIZE=$((400 * MIB + 4321))
readonly BLOCK=$((32 * MIB))

setup() {
	local bin
	bin=$(dirname "$(command -v xrootd)")
	grep -qs http_multi "$bin"/../lib64/libXrdHttpTPC-*.so "$bin"/../lib/libXrdHttpTPC-*.so ||
		skip "this XRootD has no pull in blocks"
	cd "$BATS_TEST_TMPDIR"
	launch_source
}

teardown() {
	stop_servers
}

# start_blocks [HTTP_MULTI LINES]: a destination in blocks mode with blocks of
# exactly 32 MiB, so that the test file is 13 blocks, written 4 MiB at a time.
start_blocks() {
	TPC_MODE=blocks TPC_BLOCK_SIZE="32m 32m" TPC_WRITE_SIZE=4m TPC_MULTI=${1:-} launch_destination
}

# logged EVENT: the lines the destination logged for that event
logged() {
	grep "TPC_PullRequest: event=$1," "$BATS_TEST_TMPDIR/xrootd_dst.log"
}

destination_threads() {
	find "/proc/$(awk '{ print }' "$BATS_TEST_TMPDIR/xrootd_dst.pid")/task" -mindepth 1 -maxdepth 1 | wc -l
}

# The number of GET requests for the file that the source has answered.
source_gets() {
	source_stats | sed 's/^gets=\([0-9]*\).*/\1/'
}

# The number of answers in which the source applied a fault.
source_faults() {
	curl --silent "${SRC_URL}/_stats" | python3 -c '
import json, sys
print(sum(1 for r in json.load(sys.stdin) if r.get("fault")))'
}

# counter NAME: one counter of the set http_tpc in the summary statistics of
# the destination.  ("a" asks for all the sets.)
counter() {
	xrdfs "root://localhost:${DST_PORT}" query stats a | tr '<' '\n' |
		sed -n '/^stats id="http_tpc">/,/^\/stats>/p' | sed -n "s/^$1>//p" | head -1
}

# -- settings -----------------------------------------------------------------

@test "without http_multi directives a multi-stream pull is sequential" {
	TPC_MODE= launch_destination
	pull_and_classify "/f/${SIZE}" file_dst "$SIZE" 4
	assert_pull_succeeded
	[[ -z "$(logged MULTISTREAM_START)" ]] || fail "the pull was in blocks"
	# 26 ranges of 16 MiB, not 13 blocks of 32 MiB.
	[[ "$(source_gets)" == 26 ]] || fail "the source answered $(source_gets) requests, 26 expected"
}

@test "http_multi.mode blocks: the pull is in blocks and says so in the log" {
	start_blocks
	pull_and_classify "/f/${SIZE}" file_dst "$SIZE" 4
	assert_pull_succeeded
	[[ "$(logged MULTISTREAM_START)" == *"mode=blocks, asked=4, workers=4, blocks=13, block_size=${BLOCK}, write_size=$((4 * MIB)), file_size=${SIZE}"* ]] ||
		fail "the start line is not as expected: $(logged MULTISTREAM_START)"
	# One line for each block, each with the stream that fetched it: 13
	# different blocks, fetched by 4 different streams, in 13 requests.
	[[ "$(logged BLOCK_DONE | wc -l)" == 13 ]] || fail "$(logged BLOCK_DONE | wc -l) blocks logged, 13 expected"
	[[ "$(logged BLOCK_DONE | sed 's/.*block=\([0-9]*\)-.*/\1/' | sort -u | wc -l)" == 13 ]] ||
		fail "the blocks logged are not 13 different ones"
	[[ "$(logged BLOCK_DONE | sed 's/.*stream=\([0-9]*\),.*/\1/' | sort -u | wc -l)" == 4 ]] ||
		fail "the blocks were not fetched by 4 streams"
	[[ "$(source_gets)" == 13 ]] || fail "the source answered $(source_gets) requests, 13 expected"
	[[ "$(logged TRANSFER_SUCCESS)" =~ rate_MBps=[0-9]+\.[0-9] ]] || fail "no rate in the success line"
	[[ "$(logged TRANSFER_SUCCESS)" == *"bytes_transferred=${SIZE}, tpc_status=200; mode=blocks, workers=4, blocks=13, seconds="* ]] ||
		fail "the success line is not as expected: $(logged TRANSFER_SUCCESS)"
}

@test "the server says at start how it carries out multi-stream pulls" {
	start_blocks
	grep -q "multistream pulls are carried out in blocks: at most 100 streams a request and 128 stream threads" \
		"$BATS_TEST_TMPDIR/xrootd_dst.log" || fail "no line about the mode at start"
}

# What XRootD does when the third-party-copy handler refuses its
# configuration depends on TLS: with it the server does not start; without
# it, as here, the server goes on without the handler and COPY is not served.
# Either way no copy is made in a mode the operator did not choose.
refuses_setting() {
	local line=$1 word=$2 log="$BATS_TEST_TMPDIR/xrootd_dst.log"

	# xrootd appends to its log: start from an empty one each time.
	rm -f "$log"
	TPC_MODE= TPC_MULTI=$line launch_destination
	grep -v "=====>" "$log" | grep -q "$word" || fail "'$line': the log does not name '$word'"
	grep -q "Failed to configure the HTTP third-party-copy handler" "$log" ||
		fail "'$line': the handler was configured"
	assert_destination_alive
	pull_and_classify "/f/$((8 * MIB))" file_dst $((8 * MIB)) 1
	[[ "$outcome" != success ]] || fail "'$line': a pull succeeded"
	stop_servers
	launch_source
}

@test "a setting that cannot be honoured is named in the log, and no copy is served" {
	refuses_setting "http_multi.mode parallel" "http_multi.mode"
	refuses_setting "http_multi.write_size 100k" "http_multi.write_size"
	refuses_setting "http_multi.block_size 64m 32m" "http_multi.block_size"
	refuses_setting "http_multi.max_streams 200" "http_multi.max_streams"
	refuses_setting "http_multi.streems 4" "http_multi.streems"
	refuses_setting "http_multi.mode blocks now" "value too many"
	refuses_setting "http_multi.source_check maybe" "http_multi.source_check"
}

@test "every http_multi directive is accepted with good values" {
	TPC_MODE= TPC_MULTI=$'http_multi.mode blocks\nhttp_multi.max_streams 8 16\nhttp_multi.block_size 32m 10g\nhttp_multi.write_size 4m\nhttp_multi.source_check full\nhttp_multi.retry 5 10' \
		launch_destination
	grep -q "at most 8 streams a request and 16 stream threads in the server; blocks of $((32 * MIB)) to $((10240 * MIB)) bytes; writes of $((4 * MIB)) bytes" \
		"$BATS_TEST_TMPDIR/xrootd_dst.log" || fail "the settings are not the ones given"
	pull_and_classify "/f/${SIZE}" file_dst "$SIZE" 4
	assert_pull_succeeded
}

# Sizes around a whole number of blocks: the last block is a whole block, one
# byte, or one byte short of a block.
blocks_of_size() {
	local size=$1 blocks=$2

	start_blocks
	pull_and_classify "/f/${size}" file_dst "$size" 4
	assert_pull_succeeded
	[[ "$(logged MULTISTREAM_START)" == *", blocks=${blocks}, "* ]] ||
		fail "$size bytes: $(logged MULTISTREAM_START)"
}

@test "a file of exactly three blocks" { blocks_of_size $((3 * BLOCK)) 3; }
@test "a file of three blocks and one byte" { blocks_of_size $((3 * BLOCK + 1)) 4; }
@test "a file one byte short of three blocks" { blocks_of_size $((3 * BLOCK - 1)) 3; }

@test "a block as small as one write" {
	TPC_MODE=blocks TPC_BLOCK_SIZE="4m 4m" TPC_WRITE_SIZE=4m launch_destination
	pull_and_classify "/f/$((40 * MIB + 5))" file_dst $((40 * MIB + 5)) 4
	assert_pull_succeeded
	[[ "$(logged MULTISTREAM_START)" == *", blocks=11, block_size=$((4 * MIB)), "* ]] ||
		fail "$(logged MULTISTREAM_START)"
}

@test "a file of fewer than two blocks is pulled with one request" {
	start_blocks
	pull_and_classify "/f/$((20 * MIB))" file_dst $((20 * MIB)) 4
	assert_pull_succeeded
	[[ -z "$(logged MULTISTREAM_START)" ]] || fail "the pull was in blocks"
	[[ "$(logged STREAM_LIMIT)" == *"asked=4, granted=1, reason=file_size"* ]] ||
		fail "the log does not say why: $(logged STREAM_LIMIT)"
	[[ "$(source_gets)" == 1 ]] || fail "the source answered $(source_gets) requests, 1 expected"
}

# -- limits -------------------------------------------------------------------

@test "a request for more streams than the limit is given the limit" {
	start_blocks "http_multi.max_streams 2"
	pull_and_classify "/f/${SIZE}" file_dst "$SIZE" 8
	assert_pull_succeeded
	[[ "$(logged STREAM_LIMIT)" == *"asked=8, granted=2, reason=request_limit"* ]] ||
		fail "the log does not record the limit: $(logged STREAM_LIMIT)"
	[[ "$(logged MULTISTREAM_START)" == *"asked=8, workers=2,"* ]] || fail "$(logged MULTISTREAM_START)"
}

@test "the check of the source file is not made in sequential mode" {
	# Stated here so that a change of this is noticed: the sequential mode is
	# left as it is.
	TPC_MODE= launch_destination
	pull_and_classify "/f/${SIZE}/t?fault=changed&times=1&at=$((200 * MIB))" file_dst "$SIZE" 4
	[[ "$outcome" == success ]] || fail "the pull failed: $message"
}

@test "the limit on streams of a request also holds in sequential mode" {
	TPC_MODE= TPC_MULTI="http_multi.max_streams 2" launch_destination
	pull_and_classify "/f/${SIZE}" file_dst "$SIZE" 8
	assert_pull_succeeded
	[[ "$(logged STREAM_LIMIT)" == *"asked=8, granted=2, reason=request_limit"* ]] ||
		fail "the log does not record the limit: $(logged STREAM_LIMIT)"
	[[ -z "$(logged MULTISTREAM_START)" ]] || fail "the pull was in blocks"
	[[ "$(logged TRANSFER_SUCCESS)" == *"streams=2,"* ]] || fail "$(logged TRANSFER_SUCCESS)"
}

@test "the stream threads of the server are never more than its limit, and every pull succeeds" {
	local n pids=() before peak=0 now

	# Four threads for the server: the first pull takes them all, and those
	# that start while it runs are carried out with one request each.
	start_blocks "http_multi.max_streams 100 4"
	pull_and_classify "/f/$((8 * MIB))/warm" file_warm $((8 * MIB)) 1
	sleep 1
	before=$(destination_threads)

	for n in 1 2 3; do
		tpc_pull "/f/${SIZE}/t$n?fault=slow&rate=$((40 * MIB))" "file_$n" 4 >"pull.$n" 2>&1 &
		pids+=($!)
		sleep 1
		# While the first pull runs (about 3 s), the server reports its four
		# threads in use.
		if ((n == 1)) && command -v xrdfs >/dev/null; then
			[[ "$(counter stream_threads)" == 4 ]] || fail "stream_threads is '$(counter stream_threads)' during the first pull"
		fi
	done
	while kill -0 "${pids[@]}" 2>/dev/null; do
		now=$(destination_threads)
		((now <= peak)) || peak=$now
		sleep 0.5
	done
	wait "${pids[@]}" || true

	for n in 1 2 3; do
		[[ "$(verdict "$(<"pull.$n")")" == success:* ]] || fail "pull $n failed: $(verdict "$(<"pull.$n")")"
		[[ "$(verify_file "file_$n" "$SIZE")" == OK ]] || fail "file $n is wrong"
	done
	# Request threads of the server come on top of the baseline: one per pull.
	# (No lower bound: idle threads of the server itself come and go.)
	((before > 0 && peak > 0)) || fail "the threads of the server could not be counted"
	((peak <= before + 4 + 3)) || fail "$peak threads at the peak, $before before, limit 4"
	[[ "$(logged STREAM_LIMIT | grep -c "granted=1, reason=server_limit")" -ge 1 ]] ||
		fail "no pull was held to one stream: $(logged STREAM_LIMIT)"
	# The first of them is a warning, so that it shows at the default log level.
	grep -q "TPC_PullRequest: event=STREAM_LIMIT," "$BATS_TEST_TMPDIR/xrootd_dst.log"
	[[ "$(logged MULTISTREAM_START | wc -l)" == 1 ]] || fail "$(logged MULTISTREAM_START | wc -l) pulls were in blocks, 1 expected"

	# The threads are given back: the next pull is in blocks again.
	pull_and_classify "/f/${SIZE}/again" file_again "$SIZE" 4
	assert_pull_succeeded
	[[ "$(logged MULTISTREAM_START | wc -l)" == 2 ]] || fail "the stream threads were not given back"
	command -v xrdfs >/dev/null || return 0
	[[ "$(counter stream_threads)" == 0 ]] || fail "stream_threads is '$(counter stream_threads)' with no pull running"
	(($(counter streams_cut_by_server_limit) >= 1)) || fail "streams_cut_by_server_limit is $(counter streams_cut_by_server_limit)"
	[[ "$(counter pulls_in_blocks)" == 2 ]] || fail "pulls_in_blocks is $(counter pulls_in_blocks)"
}

@test "streams do not run more than two rounds of blocks ahead of a slow one" {
	local first later

	# The request for the first block is slow, the others are not.  With 4
	# workers no block that starts 8 blocks or more after the first may be
	# handed out, and so none can be done, before the first is.
	start_blocks
	pull_and_classify "/f/${SIZE}/t?fault=slow&rate=$((8 * MIB))&at=0" file_dst "$SIZE" 4
	assert_pull_succeeded
	first=$(logged BLOCK_DONE | grep -n "block=0-" | cut -d: -f1)
	later=$(logged BLOCK_DONE | grep -n -E "block=($((8 * BLOCK))|$((9 * BLOCK))|$((10 * BLOCK))|$((11 * BLOCK))|$((12 * BLOCK)))-" | head -1 | cut -d: -f1)
	[[ -n "$first" && -n "$later" ]] || fail "blocks missing from the log"
	((first < later)) || fail "a block beyond the window was done (line $later) before the first block (line $first)"
	# ... while the seven blocks within the window all overtook it: the first
	# block is the eighth to be done, no earlier and no later.
	((first == 8)) || fail "the first block was done as number $first, 8 expected"
	# A stream that is slow but keeps receiving is not a stalled one: its
	# block took longer than a stream may wait for the source.
	[[ -z "$(logged STREAM_STALL)" ]] || fail "a slow stream was taken for a stalled one: $(logged STREAM_STALL)"
}

# -- failures -----------------------------------------------------------------

@test "a failed pull leaves whole blocks from the start, and no hole" {
	local left

	# Two streams; the request for the block at 192 MiB breaks after 1 MB.
	start_blocks
	pull_and_classify "/f/${SIZE}/t?fault=drop&after=1000000&at=$((200 * MIB))" file_dst "$SIZE" 2
	[[ "$outcome" == failure ]] || fail "the pull did not fail: $message"

	left=$(stat -c %s "$(dst_file file_dst)")
	((left > 0 && left < SIZE)) || fail "the file left has $left bytes"
	((left % BLOCK == 0)) || fail "the file left ($left bytes) is not a whole number of blocks"
	# Every byte of what is left is the source's: no hole.  (The space the file
	# takes would show a hole too, but not on every file system.)
	[[ "$(verify_file file_dst "$left")" == OK ]] || fail "the file left is not the beginning of the source"
	[[ "$(logged MULTISTREAM_FAIL)" == *"left=${left}, file_size=${SIZE}"* ]] ||
		fail "the log does not say what is left: $(logged MULTISTREAM_FAIL)"
	# A failure without a status of the source has none in the log: 0 is not one.
	[[ "$(logged MULTISTREAM_FAIL)" != *"tpc_status="* ]] || fail "$(logged MULTISTREAM_FAIL)"
	assert_destination_alive
}

@test "a failure names the stream and the block, to the client and in the log" {
	start_blocks
	pull_and_classify "/f/${SIZE}/t?fault=status&code=503&times=1&at=$((200 * MIB))" file_dst "$SIZE" 4
	assert_failed_because "Remote side failed with status code 503"
	[[ "$message" =~ stream\ [1-4]\ of\ 4,\ block\ bytes\ $((6 * BLOCK))-$((7 * BLOCK - 1)) ]] ||
		fail "the verdict does not name the stream and the block: $message"
	[[ "$(logged STREAM_FAIL)" == *"block=$((6 * BLOCK))-$((7 * BLOCK - 1)), received=0, cause=status 503"*"; stopping the other streams" ]] ||
		fail "the failure line is not as expected: $(logged STREAM_FAIL)"
	[[ "$(logged MULTISTREAM_FAIL)" == *"tpc_status=503; Remote side failed with status code 503"*"blocks_done="*", blocks=13, written="*", left="*", file_size=${SIZE}" ]] ||
		fail "the verdict line is not as expected: $(logged MULTISTREAM_FAIL)"
	[[ "$(logged STREAM_FAIL | wc -l)" == 1 ]] || fail "the failure is logged $(logged STREAM_FAIL | wc -l) times"
}

@test "a source that stops sending on every stream fails the pull with the stall message" {
	local began=$SECONDS left

	# Every stream gets 1 MB and then nothing.  The first stream found
	# stalled fails the pull; no block was complete, so nothing is left.
	start_blocks
	TPC_MAX_TIME=60 pull_and_classify "/f/${SIZE}/t?fault=stall&after=1000000&secs=60" file_dst "$SIZE" 4
	assert_failed_because "no bytes have been received from the source"
	# tpc.timeout is 6 s in the test configuration.
	((SECONDS - began < 25)) || fail "the pull took $((SECONDS - began)) s to fail"
	[[ "$message" == *"in 6 seconds; stream "* ]] || fail "the verdict does not give the time allowed and a stream: $message"
	[[ "$(logged STREAM_FAIL)" == *", limit=6, cause=stall; nothing received from the source; stopping the other streams" ]] ||
		fail "the failure line is not as expected: $(logged STREAM_FAIL)"
	[[ -z "$(logged MULTISTREAM_STALL)" ]] || fail "the whole pull was taken for stalled: $(logged MULTISTREAM_STALL)"
	[[ "$(logged STREAM_FAIL | wc -l)" == 1 ]] || fail "the failure is logged $(logged STREAM_FAIL | wc -l) times"
	left=$(stat -c %s "$(dst_file file_dst)")
	((left == 0)) || fail "the file left has $left bytes although no block was complete"
	assert_destination_alive
}

# stalled_stream AFTER LIMIT: one request gets AFTER bytes and then nothing,
# while the answers to the others are slow enough to be still running when it
# is found: a block takes 8 s, the stalled request is in the second round of
# four, and the third round ends 24 s after the start.
stalled_stream() {
	local after=$1 limit=$2 done idle

	start_blocks
	TPC_MAX_TIME=90 pull_and_classify "/f/${SIZE}/t?fault=stall&after=${after}&secs=80&times=1&at=$((200 * MIB))&pace=$((4 * MIB))" file_dst "$SIZE" 4
	assert_failed_because "no bytes have been received from the source"
	[[ "$message" =~ in\ ${limit}\ seconds\;\ stream\ [1-4]\ of\ 4,\ block\ bytes\ $((6 * BLOCK))-$((7 * BLOCK - 1)) ]] ||
		fail "the verdict does not give the time allowed, the stream and the block: $message"
	[[ "$(logged STREAM_FAIL)" =~ block=$((6 * BLOCK))-$((7 * BLOCK - 1)),\ received=${after},\ idle_seconds=[0-9]+,\ limit=${limit},\ cause=stall ]] ||
		fail "the failure line is not as expected: $(logged STREAM_FAIL)"
	# Found within a few seconds of the time allowed, not much later.
	idle=$(logged STREAM_STALL | sed 's/.*idle_seconds=\([0-9]*\).*/\1/')
	((idle > limit && idle <= limit + 3)) || fail "the stream was found stalled after $idle s, with $limit allowed"
	# It is the check of the stream that found it, while the others moved:
	# the whole pull was not taken for stalled, and blocks were still missing.
	[[ -z "$(logged MULTISTREAM_STALL)" ]] || fail "the whole pull was taken for stalled: $(logged MULTISTREAM_STALL)"
	done=$(logged MULTISTREAM_FAIL | sed 's/.*blocks_done=\([0-9]*\).*/\1/')
	((done >= 1 && done < 12)) || fail "$done blocks were done when the pull failed: the others were not moving"
	if command -v xrdfs >/dev/null; then
		[[ "$(counter stalled_requests)" == 1 ]] || fail "stalled_requests is $(counter stalled_requests)"
		[[ "$(counter stalled_pulls)" == 0 ]] || fail "stalled_pulls is $(counter stalled_pulls)"
	fi
	assert_destination_alive
}

# tpc.timeout is "6 12" in the test configuration: 12 s for the first byte of
# a request, 6 s for more.
@test "one stream that gets no more data is found while the others move, and is named" {
	stalled_stream 1000000 6
}

@test "one stream that gets no first byte is found while the others move, and is named" {
	stalled_stream 0 12
}

# -- the source file must stay the same ---------------------------------------

# changed_source QUERY: a pull of which the answer for the block at 192 MiB
# looks as if the file had changed
changed_source() {
	start_blocks
	pull_and_classify "/f/${SIZE}/t?fault=changed&times=1&at=$((200 * MIB))&$1" file_dst "$SIZE" 4
}

@test "a source whose ETag changes part way fails the pull, which says what changed" {
	changed_source "what=etag"
	assert_failed_because "The source file changed during the transfer: its ETag was \"tpc-test-${SIZE}\" and is now \"tpc-test-${SIZE}-changed\""
	[[ "$message" =~ \(server\ tcp:[^\)]*:${SRC_PORT}\)\;\ stream\ [1-4]\ of\ 4,\ block\ bytes\ $((6 * BLOCK))- ]] ||
		fail "the verdict does not name the server, the stream and the block: $message"
	[[ "$(logged STREAM_FAIL)" == *"cause=source changed; its ETag was "* ]] ||
		fail "the failure line is not as expected: $(logged STREAM_FAIL)"
	assert_destination_alive
}

@test "a source whose size changes part way fails the pull" {
	changed_source "what=size"
	assert_failed_because "The source file changed during the transfer: its size was ${SIZE} bytes and is now $((SIZE + 1))"
}

@test "a source without ETag whose Last-Modified changes part way fails the pull" {
	changed_source "what=date&ident=date"
	assert_failed_because "The source file changed during the transfer: its Last-Modified was"
}

@test "what does not prove a change does not fail the pull" {
	# A weak ETag that differs; a Last-Modified that differs where the strong
	# ETag is the same; a source that sends neither.
	changed_source "what=etag&ident=weak"
	assert_pull_succeeded
	pull_and_classify "/f/${SIZE}/u?fault=changed&times=1&at=$((200 * MIB))&what=date" file_two "$SIZE" 4
	assert_pull_succeeded
	pull_and_classify "/f/${SIZE}/v?fault=changed&times=1&at=$((200 * MIB))&what=etag&ident=none" file_three "$SIZE" 4
	assert_pull_succeeded
	# The source did give the three changed answers.
	[[ "$(source_faults)" == 3 ]] || fail "the source applied its fault $(source_faults) times, 3 expected"
}

@test "http_multi.source_check size: validators are not compared, sizes are" {
	start_blocks "http_multi.source_check size"
	grep -q "the source file is checked for its size only" "$BATS_TEST_TMPDIR/xrootd_dst.log" ||
		fail "the server does not say how it checks the source"
	pull_and_classify "/f/${SIZE}/t?fault=changed&times=1&at=$((200 * MIB))&what=etag" file_dst "$SIZE" 4
	assert_pull_succeeded
	[[ "$(source_faults)" == 1 ]] || fail "the source applied its fault $(source_faults) times, 1 expected"
	pull_and_classify "/f/${SIZE}/u?fault=changed&times=1&at=$((200 * MIB))&what=size" file_two "$SIZE" 4
	assert_failed_because "its size was ${SIZE} bytes and is now $((SIZE + 1))"
}

# -- counters -------------------------------------------------------------------

@test "the summary statistics of the server count what the mode does" {
	command -v xrdfs >/dev/null || skip "no xrdfs"
	local name

	start_blocks "http_multi.max_streams 4"
	for name in pulls_single pulls_sequential pulls_in_blocks in_blocks_succeeded in_blocks_failed \
		in_blocks_blocks_done in_blocks_bytes stream_threads streams_cut_by_request_limit \
		streams_cut_by_server_limit stalled_requests stalled_pulls source_changed cut_backs \
		cut_back_failures thread_start_failures sequential_for_marking sequential_for_ec; do
		[[ "$(counter "$name")" == 0 ]] || fail "$name is '$(counter "$name")' before any pull"
	done

	# One pull with a single request; one in blocks that succeeds, held to 4
	# streams; one in blocks that fails on a changed source.
	pull_and_classify "/f/$((8 * MIB))/s" file_s $((8 * MIB)) 1
	assert_pull_succeeded
	pull_and_classify "/f/${SIZE}/a" file_a "$SIZE" 8
	assert_pull_succeeded
	pull_and_classify "/f/${SIZE}/b?fault=changed&times=1&at=$((200 * MIB))" file_b "$SIZE" 4
	[[ "$outcome" == failure ]] || fail "the third pull did not fail: $message"

	[[ "$(counter pulls_single)" == 1 ]] || fail "pulls_single is $(counter pulls_single)"
	[[ "$(counter pulls_sequential)" == 0 ]] || fail "pulls_sequential is $(counter pulls_sequential)"
	[[ "$(counter pulls_in_blocks)" == 2 ]] || fail "pulls_in_blocks is $(counter pulls_in_blocks)"
	[[ "$(counter in_blocks_succeeded)" == 1 ]] || fail "in_blocks_succeeded is $(counter in_blocks_succeeded)"
	[[ "$(counter in_blocks_failed)" == 1 ]] || fail "in_blocks_failed is $(counter in_blocks_failed)"
	[[ "$(counter streams_cut_by_request_limit)" == 1 ]] || fail "streams_cut_by_request_limit is $(counter streams_cut_by_request_limit)"
	[[ "$(counter source_changed)" == 1 ]] || fail "source_changed is $(counter source_changed)"
	[[ "$(counter cut_backs)" == 1 ]] || fail "cut_backs is $(counter cut_backs)"
	[[ "$(counter cut_back_failures)" == 0 ]] || fail "cut_back_failures is $(counter cut_back_failures)"
	(($(counter in_blocks_blocks_done) >= 13 && $(counter in_blocks_blocks_done) < 26)) ||
		fail "in_blocks_blocks_done is $(counter in_blocks_blocks_done)"
	(($(counter in_blocks_bytes) >= SIZE && $(counter in_blocks_bytes) < 2 * SIZE)) ||
		fail "in_blocks_bytes is $(counter in_blocks_bytes)"
}

@test "a sequential pull is counted as one" {
	command -v xrdfs >/dev/null || skip "no xrdfs"
	TPC_MODE= launch_destination
	pull_and_classify "/f/${SIZE}" file_dst "$SIZE" 4
	assert_pull_succeeded
	[[ "$(counter pulls_sequential)" == 1 ]] || fail "pulls_sequential is $(counter pulls_sequential)"
	[[ "$(counter pulls_in_blocks)" == 0 ]] || fail "pulls_in_blocks is $(counter pulls_in_blocks)"
}

@test "a failure of the local storage names the write, and tells the client" {
	[[ -n "${TPC_FULL_DIR:-}" ]] || skip "TPC_FULL_DIR is not set"
	local size=$((256 * MIB))

	export TPC_DEST_DIR=$TPC_FULL_DIR
	start_blocks
	pull_and_classify "/f/${size}/t" file_dst "$size" 4
	assert_failed_because "Error when interacting with local filesystem"
	[[ "$message" =~ (write\ of\ [0-9]+\ bytes\ at\ offset\ [0-9]+|bytes\ of\ a\ write\ at\ offset\ [0-9]+)\;\ stream\ [1-4]\ of\ 4 ]] ||
		fail "the verdict does not name the write and the stream: $message"
	[[ "$(logged STREAM_FAIL | wc -l)" == 1 ]] || fail "the failure is logged $(logged STREAM_FAIL | wc -l) times"
	assert_destination_alive
}
