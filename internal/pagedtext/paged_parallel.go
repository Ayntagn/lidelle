package pagedtext

import (
	"context"
	"runtime"
	"sync"
	"sync/atomic"
	"unicode/utf8"
)

const indexBatchBytes = 256 << 10

// Larger reads amortize the positioned read and version checks on large
// files. Serial seeks still use 256 KiB so a first viewport stays cheap.
const parallelBatchBytes = 1 << 20
const blocksPerBatch = parallelBatchBytes / pageBlockBytes

type parallelIndexBuffer [parallelBatchBytes + 2*utf8.UTFMax]byte

type indexBatch struct {
	summaries [blocksPerBatch]blockMetrics
	count     int
}

type indexBuild struct {
	notify  chan struct{}
	batches map[int]indexBatch
	next    int
	window  chan struct{}
}

// Parallel scans are reserved for large files. The first batches are
// published in source order so a seek can finish before the full build.
func (i *sourceIndex) startParallel(ctx context.Context, release func()) bool {
	size := i.end - i.start
	if size < 64<<20 || runtime.GOMAXPROCS(0) < 2 {
		return false
	}
	count := int((size + parallelBatchBytes - 1) / parallelBatchBytes)
	concurrency := min(runtime.GOMAXPROCS(0), 8)
	build := &indexBuild{batches: make(map[int]indexBatch, 2*concurrency), window: make(chan struct{}, 2*concurrency)}
	i.building = build
	go func() {
		defer release()
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()
		var workers sync.WaitGroup
		var next atomic.Int64
		for range concurrency {
			workers.Go(func() {
				// A worker reuses its buffer through the build and drops it
				// when the index is complete.
				buffer := new(parallelIndexBuffer)
				for {
					select {
					case build.window <- struct{}{}:
					case <-ctx.Done():
						return
					}
					batch := int(next.Add(1) - 1)
					if batch >= count {
						<-build.window
						return
					}
					result, err := i.scanBatch(batch, buffer[:])
					if err != nil {
						cancel()
						return
					}
					i.publishBatch(build, batch, result)
				}
			})
		}
		workers.Wait()
		i.mu.Lock()
		i.building = nil
		wakeBuildWaiter(build)
		i.mu.Unlock()
	}()
	return true
}

func (i *sourceIndex) scanBatch(batch int, buffer []byte) (indexBatch, error) {
	begin := i.start + int64(batch)*parallelBatchBytes
	end := min(begin+parallelBatchBytes, i.end)
	readStart := max(i.start, begin-utf8.UTFMax)
	data := buffer[:min(end+utf8.UTFMax, i.end)-readStart]
	if err := readAt(i.reader, data, readStart); err != nil {
		return indexBatch{}, err
	}
	start := boundaryIn(data, int(begin-readStart))
	var result indexBatch
	for pos := begin; pos < end; {
		pos = min(pos+pageBlockBytes, end)
		boundary := boundaryIn(data, int(pos-readStart))
		if boundary <= start {
			return indexBatch{}, ErrInvalidUTF8
		}
		metrics := measure(data[start:boundary])
		result.summaries[result.count] = blockMetrics{
			bytes: uint16(metrics.bytes), utf8: uint16(metrics.utf8),
			utf16: uint16(metrics.utf16), lines: uint16(metrics.lines),
		}
		result.count++
		start = boundary
	}
	return result, nil
}

func (i *sourceIndex) publishBatch(build *indexBuild, batch int, result indexBatch) {
	i.mu.Lock()
	defer i.mu.Unlock()
	build.batches[batch] = result
	for result, ready := build.batches[build.next]; ready; result, ready = build.batches[build.next] {
		for _, metric := range result.summaries[:result.count] {
			i.record(metric)
		}
		delete(build.batches, build.next)
		build.next++
		<-build.window
		wakeBuildWaiter(build)
	}
}

func wakeBuildWaiter(build *indexBuild) {
	if build.notify != nil {
		close(build.notify)
		build.notify = nil
	}
}
