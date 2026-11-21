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
}

@test "every http_multi directive is accepted with good values" {
	TPC_MODE= TPC_MULTI=$'http_multi.mode blocks\nhttp_multi.max_streams 8 16\nhttp_multi.block_size 32m 10g\nhttp_multi.write_size 4m\nhttp_multi.retry 5 10' \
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

@test "a source that stops sending fails the pull with the stall message" {
	start_blocks
	local began=$SECONDS left

	TPC_MAX_TIME=60 pull_and_classify "/f/${SIZE}/t?fault=stall&after=1000000&secs=60" file_dst "$SIZE" 4
	assert_failed_because "no bytes have been received from the source"
	# tpc.timeout is 6 s in the test configuration, 12 s for the first byte.
	((SECONDS - began < 30)) || fail "the pull took $((SECONDS - began)) s to fail"
	[[ "$(logged MULTISTREAM_STALL)" == *"cause=Transfer failed because no bytes have been received"*"; stopping the streams" ]] ||
		fail "the stall line is not as expected: $(logged MULTISTREAM_STALL)"
	[[ -z "$(logged STREAM_FAIL)" ]] || fail "a stream is blamed for the stall: $(logged STREAM_FAIL)"
	left=$(stat -c %s "$(dst_file file_dst)")
	((left == 0)) || fail "the file left has $left bytes although no block was complete"
	assert_destination_alive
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
