package macos

import (
	"container/list"
	"context"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
)

var loadPDFKit = sync.OnceValue(func() error {
	_, err := purego.Dlopen("/System/Library/Frameworks/PDFKit.framework/PDFKit", purego.RTLD_NOW|purego.RTLD_LOCAL)
	return err
})

var pdfSelectors = struct {
	fileURL, alloc, initURL, pageCount, encrypted, locked, pageAt, unlock objc.SEL
	find, selectPoints, string, pages, count, at, index, lines, bounds    objc.SEL
}{
	fileURL: objc.RegisterName("fileURLWithPath:"), alloc: objc.RegisterName("alloc"),
	initURL: objc.RegisterName("initWithURL:"), pageCount: objc.RegisterName("pageCount"),
	encrypted: objc.RegisterName("isEncrypted"), locked: objc.RegisterName("isLocked"),
	pageAt: objc.RegisterName("pageAtIndex:"), unlock: objc.RegisterName("unlockWithPassword:"),
	find: objc.RegisterName("findString:withOptions:"), selectPoints: objc.RegisterName("selectionFromPoint:toPoint:"),
	string: objc.RegisterName("string"), pages: objc.RegisterName("pages"),
	count: objc.RegisterName("count"), at: objc.RegisterName("objectAtIndex:"),
	index: objc.RegisterName("indexForPage:"), lines: objc.RegisterName("selectionsByLine"),
	bounds: objc.RegisterName("boundsForPage:"),
}

type darwinPDFSession struct {
	document  objc.ID
	gate      chan struct{}
	done      chan struct{}
	closeOnce sync.Once

	cacheMu    sync.Mutex
	lru        list.List
	bitmaps    map[bitmapKey]*list.Element
	cacheBytes int
}

var _ PDFSession = (*darwinPDFSession)(nil)

func OpenPDF(path string) (PDFSession, error) {
	if path == "" || !utf8.ValidString(path) || strings.ContainsRune(path, 0) {
		return nil, fmt.Errorf("PDF path must be nonempty UTF-8")
	}
	path, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	file, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if !file.Mode().IsRegular() {
		return nil, fmt.Errorf("open PDF %q: expected a regular file", path)
	}
	if err := loadPDFKit(); err != nil {
		return nil, fmt.Errorf("load PDFKit: %w", err)
	}
	defer pdfAutoreleasePool()()
	url := objc.ID(objc.GetClass("NSURL")).Send(pdfSelectors.fileURL, pdfNSString(path))
	document := objc.ID(objc.GetClass("PDFDocument")).Send(pdfSelectors.alloc).Send(pdfSelectors.initURL, url)
	if document == 0 {
		return nil, fmt.Errorf("open PDF %q: PDFKit could not read the document", path)
	}
	return &darwinPDFSession{
		document: document,
		gate:     make(chan struct{}, 1),
		done:     make(chan struct{}),
		bitmaps:  make(map[bitmapKey]*list.Element),
	}, nil
}

func withPDF[T any](ctx context.Context, s *darwinPDFSession, fn func() (T, error)) (T, error) {
	var zero T
	select {
	case s.gate <- struct{}{}:
		defer func() { <-s.gate }()
	case <-s.done:
		return zero, ErrClosed
	case <-ctx.Done():
		return zero, ctx.Err()
	}
	select {
	case <-s.done:
		return zero, ErrClosed
	default:
	}
	if err := ctx.Err(); err != nil {
		return zero, err
	}
	defer pdfAutoreleasePool()()
	result, err := fn()
	if err := ctx.Err(); err != nil {
		return zero, err
	}
	return result, err
}

func (s *darwinPDFSession) Info(ctx context.Context) (PDFInfo, error) {
	return withPDF(ctx, s, func() (PDFInfo, error) {
		return PDFInfo{
			PageCount: s.pageCount(),
			Encrypted: objc.Send[bool](s.document, pdfSelectors.encrypted),
			Locked:    s.isLocked(),
		}, nil
	})
}

func (s *darwinPDFSession) pageCount() int {
	return int(objc.Send[uintptr](s.document, pdfSelectors.pageCount))
}

func (s *darwinPDFSession) isLocked() bool {
	return objc.Send[bool](s.document, pdfSelectors.locked)
}

func (s *darwinPDFSession) page(index int) (objc.ID, error) {
	if s.isLocked() {
		return 0, ErrLocked
	}
	if index < 0 || index >= s.pageCount() {
		return 0, ErrPage
	}
	page := s.document.Send(pdfSelectors.pageAt, uintptr(index))
	if page == 0 {
		return 0, ErrPage
	}
	return page, nil
}

func (s *darwinPDFSession) Find(ctx context.Context, query string) ([]PDFHit, error) {
	return withPDF(ctx, s, func() ([]PDFHit, error) {
		if s.isLocked() {
			return nil, ErrLocked
		}
		if query == "" {
			return nil, nil
		}
		if !utf8.ValidString(query) || strings.ContainsRune(query, 0) {
			return nil, fmt.Errorf("invalid PDF search query")
		}
		results := s.document.Send(pdfSelectors.find, pdfNSString(query), uintptr(0))
		count := objc.Send[uintptr](results, pdfSelectors.count)
		hits := make([]PDFHit, 0, count)
		for index := uintptr(0); index < count; index++ {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			deferPool := pdfAutoreleasePool()
			hit := s.selection(results.Send(pdfSelectors.at, index))
			deferPool()
			hits = append(hits, hit)
		}
		return hits, nil
	})
}

func (s *darwinPDFSession) Select(ctx context.Context, index int, from, to PDFPoint) (PDFSelection, error) {
	return withPDF(ctx, s, func() (PDFSelection, error) {
		page, err := s.page(index)
		if err != nil {
			return PDFSelection{}, err
		}
		for _, value := range []float64{from.X, from.Y, to.X, to.Y} {
			if math.IsInf(value, 0) || math.IsNaN(value) {
				return PDFSelection{}, fmt.Errorf("PDF selection coordinates must be finite")
			}
		}
		return s.selection(page.Send(pdfSelectors.selectPoints, from, to)), nil
	})
}

func (s *darwinPDFSession) selection(native objc.ID) PDFSelection {
	if native == 0 {
		return PDFSelection{}
	}
	selected := PDFSelection{Text: objc.Send[string](native.Send(pdfSelectors.string), pdfUTF8String)}
	pages := native.Send(pdfSelectors.pages)
	lines := native.Send(pdfSelectors.lines)
	pageCount := s.pageCount()
	pagesInSelection := objc.Send[uintptr](pages, pdfSelectors.count)
	linesInSelection := objc.Send[uintptr](lines, pdfSelectors.count)
	for index := uintptr(0); index < pagesInSelection; index++ {
		page := pages.Send(pdfSelectors.at, index)
		pageIndex := int(objc.Send[uintptr](s.document, pdfSelectors.index, page))
		if pageIndex < 0 || pageIndex >= pageCount {
			continue
		}
		part := PDFPageSelection{Page: pageIndex}
		for line := uintptr(0); line < linesInSelection; line++ {
			bounds := objc.Send[PDFRect](lines.Send(pdfSelectors.at, line), pdfSelectors.bounds, page)
			if bounds.Width > 0 && bounds.Height > 0 {
				part.Rects = append(part.Rects, bounds)
			}
		}
		if len(part.Rects) == 0 {
			bounds := objc.Send[PDFRect](native, pdfSelectors.bounds, page)
			if bounds.Width > 0 && bounds.Height > 0 {
				part.Rects = append(part.Rects, bounds)
			}
		}
		selected.Pages = append(selected.Pages, part)
	}
	return selected
}

func (s *darwinPDFSession) Unlock(ctx context.Context, password string) error {
	_, err := withPDF(ctx, s, func() (struct{}, error) {
		if s.isLocked() {
			if !utf8.ValidString(password) || strings.ContainsRune(password, 0) ||
				!objc.Send[bool](s.document, pdfSelectors.unlock, pdfNSString(password)) || s.isLocked() {
				return struct{}{}, ErrPassword
			}
		}
		return struct{}{}, nil
	})
	return err
}

func (s *darwinPDFSession) Close() error {
	s.closeOnce.Do(func() {
		close(s.done)
		s.clearBitmaps()
		s.gate <- struct{}{}
		defer func() { <-s.gate }()
		defer pdfAutoreleasePool()()
		s.document.Send(pdfRelease)
		s.document = 0
	})
	return nil
}
