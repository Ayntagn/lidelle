package main

import (
	"bytes"
	"image"
	"image/jpeg"
	"testing"
)

func TestImageIOThumbnailRespectsEXIFRotation(t *testing.T) {
	var encoded bytes.Buffer
	if err := jpeg.Encode(&encoded, image.NewRGBA(image.Rect(0, 0, 80, 40)), nil); err != nil {
		t.Fatal(err)
	}
	// Orientation 6 rotates a landscape JPEG into portrait.
	exif := []byte{
		0xff, 0xe1, 0x00, 0x22, 'E', 'x', 'i', 'f', 0, 0,
		'I', 'I', 42, 0, 8, 0, 0, 0, 1, 0,
		0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0,
		0, 0, 0, 0,
	}
	raw := bytes.Join([][]byte{encoded.Bytes()[:2], exif, encoded.Bytes()[2:]}, nil)
	bm, w, h, err := decodeImageDataFor(raw, rasterTarget{width: 12, height: 30})
	if err != nil || w != 40 || h != 80 {
		t.Fatalf("oriented image: %d×%d, %v", w, h, err)
	}
	if bw, bh := bm.Size(); bw <= 0 || bw > 24 || bh <= bw || bh > 60 {
		t.Fatalf("portrait thumbnail = %d×%d", bw, bh)
	}
}
