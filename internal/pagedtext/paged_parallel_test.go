package pagedtext

import (
	"bytes"
	"testing"
)

func TestParallelIndexKeepsCRLFAndUTF8IntactAtBatchBoundaries(t *testing.T) {
	data := bytes.Repeat([]byte("x"), 2*parallelBatchBytes+16)
	copy(data[parallelBatchBytes-1:], "\r\n")
	copy(data[2*parallelBatchBytes-2:], "😺")
	copy(data[len(data)-4:], "\r\n\r\n")
	index := sourceIndex{reader: bytes.NewReader(data), end: int64(len(data))}
	buffer, release := parallelIndexBuffer()
	if release != nil {
		defer release()
	}
	var got textMetrics
	for batch := range 3 {
		scan, err := index.scanBatch(batch, buffer)
		if err != nil {
			t.Fatal(err)
		}
		for _, summary := range scan.summaries[:scan.count] {
			got = got.add(summary.full())
		}
	}
	want := measureUntil(data, metricBytes, int64(len(data)))
	if got != want {
		t.Fatalf("parallel metrics %+v, want scalar %+v", got, want)
	}
}
