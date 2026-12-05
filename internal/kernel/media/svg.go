package media

import (
	"bytes"
	"encoding/xml"
	"io"
	"math"
	"strconv"
	"strings"
	"unicode"

	"lidelle/internal/kernel/syntax/model"
	"lidelle/internal/kernel/text"
)

const MaxSVGBytes = 4 << 20

const maxSVGDiagnostics = 64

type SVGMode string

const (
	Native       SVGMode = "native"
	WebViewImage SVGMode = "webview-image"
	Blocked      SVGMode = "blocked"
)

type SVGLength struct {
	Value float64
	Unit  string
}

type SVGViewBox struct{ MinX, MinY, Width, Height float64 }

type SVGInspection struct {
	Safe          bool
	Mode          SVGMode
	Width, Height *SVGLength
	ViewBox       *SVGViewBox
	Warnings      []model.Diagnostic
	Diagnostics   []model.Diagnostic
}

const svgNamespace = "http://www.w3.org/2000/svg"

// InspectSVG checks the XML and whether the image is self-contained. Complex
// content requires the isolated image renderer indicated by WebViewImage.
func InspectSVG(raw []byte) SVGInspection {
	out := SVGInspection{Safe: true, Mode: Native}
	if len(raw) > MaxSVGBytes {
		out.block("svg.size", "SVG exceeds the 4 MiB limit", text.Span{Start: MaxSVGBytes, End: len(raw)})
		return out
	}
	source := bytes.TrimPrefix(raw, []byte("\xef\xbb\xbf"))
	bom := len(raw) - len(source)
	decoder := xml.NewDecoder(bytes.NewReader(source))
	seenRoot, depth := false, 0
	styleDepth := 0
	var style strings.Builder
	var styleStart int
	for {
		start := bom + int(decoder.InputOffset())
		token, err := decoder.Token()
		if err == io.EOF {
			break
		}
		span := text.Span{Start: start, End: bom + int(decoder.InputOffset())}
		if err != nil {
			out.block("svg.xml", err.Error(), span)
			break
		}
		switch node := token.(type) {
		case xml.StartElement:
			name := strings.ToLower(node.Name.Local)
			if depth == 0 {
				switch {
				case seenRoot:
					out.block("svg.root", "XML contains more than one root element", span)
				case node.Name.Local != "svg" || (node.Name.Space != "" && node.Name.Space != svgNamespace):
					out.block("svg.root", "root element must be SVG", span)
				default:
					out.readGeometry(node.Attr, span)
				}
				seenRoot = true
			}
			depth++
			if name == "script" {
				out.block("svg.script", "script element", span)
			}
			if name == "style" && styleDepth == 0 {
				styleDepth, styleStart = depth, span.End
			}
			switch {
			case name == "filter", name == "pattern", name == "foreignobject", name == "image",
				name == "textpath", name == "video", name == "canvas", name == "iframe",
				name == "set", strings.HasPrefix(name, "animate"):
				out.complex(name, span)
			}
			for _, attr := range node.Attr {
				out.inspectAttribute(attr, span)
			}
		case xml.EndElement:
			if depth == styleDepth {
				out.inspectCSS(style.String(), text.Span{Start: styleStart, End: span.Start})
				style.Reset()
				styleDepth = 0
			}
			depth--
		case xml.CharData:
			if depth == 0 && len(bytes.TrimSpace(node)) != 0 {
				out.block("svg.xml", "text outside the SVG root element", span)
			}
			if styleDepth != 0 {
				style.Write(node)
			}
		case xml.Directive:
			out.block("svg.directive", "XML directives such as DOCTYPE and ENTITY are disabled", span)
		case xml.ProcInst:
			if node.Target != "xml" {
				out.block("svg.instruction", "XML processing instruction may load external content", span)
			} else if span.Start != bom {
				out.block("svg.xml", "XML declaration must be first", span)
			}
		}
	}
	if !seenRoot && len(out.Diagnostics) == 0 {
		out.block("svg.root", "SVG root element is missing", text.Span{Start: bom, End: len(raw)})
	}
	return out
}

func (out *SVGInspection) block(code, message string, span text.Span) {
	out.Safe, out.Mode = false, Blocked
	if len(out.Diagnostics) >= maxSVGDiagnostics {
		return
	}
	out.Diagnostics = append(out.Diagnostics, model.Diagnostic{
		Code: code, Source: "svg", Message: message, Span: span, Severity: model.SeverityError,
	})
}

func (out *SVGInspection) warn(code, message string, span text.Span) {
	if len(out.Warnings) >= maxSVGDiagnostics {
		return
	}
	out.Warnings = append(out.Warnings, model.Diagnostic{
		Code: code, Source: "svg", Message: message, Span: span, Severity: model.SeverityWarning,
	})
}

func (out *SVGInspection) complex(name string, span text.Span) {
	if out.Mode == Native {
		out.Mode = WebViewImage
	}
	out.warn("svg.complex", "<"+name+"> requires SVG image rendering", span)
}

func (out *SVGInspection) readGeometry(attributes []xml.Attr, span text.Span) {
	for _, attr := range attributes {
		if attr.Name.Space != "" {
			continue
		}
		switch attr.Name.Local {
		case "width", "height":
			length := svgLength(attr.Value)
			if length == nil {
				out.warn("svg.dimension", "invalid "+attr.Name.Local+" value", span)
			} else if attr.Name.Local == "width" {
				out.Width = length
			} else {
				out.Height = length
			}
		case "viewBox":
			out.ViewBox = svgViewBox(attr.Value)
			if out.ViewBox == nil {
				out.warn("svg.viewbox", "invalid viewBox value", span)
			}
		}
	}
}

func svgLength(value string) *SVGLength {
	value = strings.TrimSpace(value)
	unit := ""
	for _, suffix := range []string{"%", "px", "pt", "pc", "rem", "em", "ex", "in", "cm", "mm", "vw", "vh", "Q"} {
		if strings.HasSuffix(value, suffix) {
			value, unit = strings.TrimSuffix(value, suffix), suffix
			break
		}
	}
	number, ok := svgNumber(value)
	if !ok || number < 0 {
		return nil
	}
	return &SVGLength{Value: number, Unit: unit}
}

func svgViewBox(value string) *SVGViewBox {
	commaParts := strings.Split(value, ",")
	var values [4]float64
	count := 0
	for _, part := range commaParts {
		fields := strings.Fields(part)
		if len(fields) == 0 {
			return nil
		}
		for _, field := range fields {
			if count == len(values) {
				return nil
			}
			number, ok := svgNumber(field)
			if !ok {
				return nil
			}
			values[count] = number
			count++
		}
	}
	if count != len(values) || values[2] < 0 || values[3] < 0 {
		return nil
	}
	return &SVGViewBox{values[0], values[1], values[2], values[3]}
}

func svgNumber(value string) (float64, bool) {
	if strings.ContainsAny(value, "_xXpP") {
		return 0, false
	}
	number, err := strconv.ParseFloat(value, 64)
	return number, err == nil && !math.IsInf(number, 0) && !math.IsNaN(number)
}

func (out *SVGInspection) inspectAttribute(attr xml.Attr, span text.Span) {
	name := strings.ToLower(attr.Name.Local)
	if attr.Name.Space == "xmlns" || name == "xmlns" {
		return
	}
	if strings.HasPrefix(name, "on") && len(name) > 2 {
		out.block("svg.event", "event attribute "+name, span)
	}
	folded := foldedURI(attr.Value)
	if strings.Contains(folded, "javascript:") {
		out.block("svg.javascript", "JavaScript URL", span)
		return
	}
	switch name {
	case "href", "src", "action", "poster", "data", "base":
		if externalSVGReference(attr.Value) {
			out.block("svg.external", "external resource in "+name, span)
		}
	case "srcset", "srcdoc":
		if folded != "" {
			out.block("svg.external", "embedded document reference in "+name, span)
		}
	case "values", "from", "to", "by":
		if strings.Contains(folded, "http://") || strings.Contains(folded, "https://") || strings.Contains(folded, "file://") {
			out.block("svg.external", "external resource in animation attribute "+name, span)
		}
	}
	if name == "style" || strings.Contains(folded, "url(") || strings.ContainsAny(attr.Value, "\\") {
		out.inspectCSS(attr.Value, span)
	}
}

func foldedURI(value string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) || unicode.IsControl(r) {
			return -1
		}
		return unicode.ToLower(r)
	}, value)
}

func externalSVGReference(reference string) bool {
	reference = foldedURI(strings.Trim(reference, " \t\r\n\"'"))
	if reference == "" || strings.HasPrefix(reference, "#") {
		return false
	}
	for _, kind := range []string{"png", "jpeg", "gif", "webp", "avif", "bmp"} {
		if strings.HasPrefix(reference, "data:image/"+kind+";base64,") {
			return false
		}
	}
	return true
}

func (out *SVGInspection) inspectCSS(value string, span text.Span) {
	value = strings.ToLower(unescapeCSS(cssWithoutComments(value)))
	folded := foldedURI(value)
	if strings.Contains(value, "@import") {
		out.block("svg.external", "CSS import may load external content", span)
	}
	if strings.Contains(folded, "javascript:") {
		out.block("svg.javascript", "JavaScript URL in CSS", span)
	}
	if strings.Contains(folded, "http://") || strings.Contains(folded, "https://") ||
		strings.Contains(folded, "file://") || strings.Contains(folded, "image-set(") {
		out.block("svg.external", "CSS refers to an external resource", span)
	}
	for {
		_, valueAfterURL, ok := strings.Cut(value, "url(")
		if !ok {
			break
		}
		reference, rest, ok := strings.Cut(valueAfterURL, ")")
		if !ok || externalSVGReference(reference) {
			out.block("svg.external", "CSS URL refers to an external resource", span)
		}
		value = rest
	}
}

func cssWithoutComments(value string) string {
	var stripped strings.Builder
	for {
		before, rest, found := strings.Cut(value, "/*")
		stripped.WriteString(before)
		if !found {
			return stripped.String()
		}
		_, value, found = strings.Cut(rest, "*/")
		if !found {
			return stripped.String()
		}
	}
}

func unescapeCSS(value string) string {
	if !strings.ContainsRune(value, '\\') {
		return value
	}
	var out strings.Builder
	for i := 0; i < len(value); {
		if value[i] != '\\' || i+1 == len(value) {
			out.WriteByte(value[i])
			i++
			continue
		}
		i++
		start := i
		for i < len(value) && i-start < 6 && strings.IndexByte("0123456789abcdefABCDEF", value[i]) >= 0 {
			i++
		}
		if i > start {
			number, _ := strconv.ParseUint(value[start:i], 16, 32)
			out.WriteRune(rune(number))
			if i < len(value) && strings.IndexByte(" \t\n\r\f", value[i]) >= 0 {
				i = skipCSSSpace(value, i)
			}
		} else if strings.IndexByte("\n\r\f", value[i]) >= 0 {
			i = skipCSSSpace(value, i)
		} else {
			out.WriteByte(value[i])
			i++
		}
	}
	return out.String()
}

func skipCSSSpace(value string, at int) int {
	if value[at] == '\r' && at+1 < len(value) && value[at+1] == '\n' {
		return at + 2
	}
	return at + 1
}
