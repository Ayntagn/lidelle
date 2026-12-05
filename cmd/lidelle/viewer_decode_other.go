//go:build !darwin

package main

import (
	"errors"

	"github.com/egoist/mygo/ui"
)

func decodeNativeRaster([]byte, int, int, rasterTarget, bool) (*ui.Bitmap, int, int, error) {
	return nil, 0, 0, errors.ErrUnsupported
}
