//go:build !darwin

package macos

func OpenPDF(path string) (PDFSession, error) { return nil, ErrUnsupported }
