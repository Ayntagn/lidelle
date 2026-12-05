package main

import (
	"runtime"
	"strings"

	"lidelle/locales"
)

// reportProblem copies diagnostics for the user to review and share.
func (a *app) reportProblem(title, details string) {
	var parts []string
	if title != "" {
		parts = append(parts, title)
	}
	parts = append(parts, locales.ProblemReportSystem(appVersion(), runtime.GOOS, runtime.GOARCH))
	if details != "" {
		parts = append(parts, details)
	}
	parts = append(parts, locales.ProblemReportPrompt())
	a.services.WriteClipboard(strings.Join(parts, "\n\n") + "\n")
	a.tell(note{message: locales.ProblemReportCopied()})
}

// reportFromMenu copies a report with the version and system filled in.
func (a *app) reportFromMenu() { a.reportProblem("", "") }

// dialogFailed tells that a file dialog could not open, with why, and
// offers to copy a report.
func (a *app) dialogFailed(err error) {
	reason := strings.TrimPrefix(err.Error(), "mygo: ")
	a.tell(note{message: locales.NoteDialogFailed(reason), label: locales.ReportProblem(), action: func() {
		a.reportProblem("The file dialog could not open", "Error: "+reason)
	}})
}
