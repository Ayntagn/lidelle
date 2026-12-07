package search

import (
	"regexp"
	"regexp/syntax"
)

// RequiredLiteral picks an ASCII literal every match of re must contain.
// The zero value leaves all input for the regexp. A regexp with an exact
// leading literal already has its own fast check.
func RequiredLiteral(re *regexp.Regexp) Literal {
	if prefix, _ := re.LiteralPrefix(); prefix != "" {
		return Literal{}
	}
	tree, err := syntax.Parse(re.String(), syntax.Perl)
	if err != nil {
		return Literal{}
	}
	if literal := longestRequiredLiteral(tree); literal != nil {
		p, _ := CompileLiteral(string(literal.Rune), literal.Flags&syntax.FoldCase == 0, false)
		return p
	}
	return Literal{}
}

func longestRequiredLiteral(re *syntax.Regexp) *syntax.Regexp {
	switch re.Op {
	case syntax.OpLiteral:
		if len(re.Rune) >= 4 && isASCIIText([]byte(string(re.Rune))) {
			return re
		}
	case syntax.OpCapture, syntax.OpPlus:
		return longestRequiredLiteral(re.Sub[0])
	case syntax.OpRepeat:
		if re.Min > 0 {
			return longestRequiredLiteral(re.Sub[0])
		}
	case syntax.OpConcat:
		var longest *syntax.Regexp
		for _, sub := range re.Sub {
			if lit := longestRequiredLiteral(sub); lit != nil && (longest == nil || len(lit.Rune) > len(longest.Rune)) {
				longest = lit
			}
		}
		return longest
	}
	return nil
}

// MayMatch reports whether the input contains the literal, without checking
// word boundaries. An empty Literal imposes no restriction.
func (p Literal) MayMatch(data []byte) bool {
	if len(p.query) == 0 {
		return true
	}
	start, _ := p.index(data, p.needsUnicodeFold(data, false))
	return start >= 0
}
