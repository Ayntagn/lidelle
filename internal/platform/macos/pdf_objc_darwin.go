package macos

import (
	"runtime"

	"github.com/ebitengine/purego/objc"
)

var (
	pdfNewObject  = objc.RegisterName("new")
	pdfDrain      = objc.RegisterName("drain")
	pdfRelease    = objc.RegisterName("release")
	pdfUTF8String = objc.RegisterName("UTF8String")
	pdfMakeString = objc.RegisterName("stringWithUTF8String:")
)

func pdfAutoreleasePool() func() {
	runtime.LockOSThread()
	pool := objc.ID(objc.GetClass("NSAutoreleasePool")).Send(pdfNewObject)
	return func() {
		pool.Send(pdfDrain)
		runtime.UnlockOSThread()
	}
}

func pdfNSString(value string) objc.ID {
	return objc.ID(objc.GetClass("NSString")).Send(pdfMakeString, value)
}
