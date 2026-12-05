// Command icongen makes the development, embedded and website icons from
// resources/icon.png, the 1024×1024 release icon:
//
//	go run ./tools/icongen
//
// Pass -welcome to update only the welcome artwork.
package main

import (
	"bytes"
	"flag"
	"image"
	"image/png"
	"log"
	"os"

	xdraw "golang.org/x/image/draw"
)

func main() {
	welcome := flag.Bool("welcome", false, "regenerate only the welcome artwork")
	flag.Parse()

	data, err := os.ReadFile("resources/icon.png")
	if err != nil {
		log.Fatal(err)
	}
	art, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		log.Fatal(err)
	}
	if size := art.Bounds().Size(); size != image.Pt(1024, 1024) {
		log.Fatalf("resources/icon.png has size %v, want 1024×1024", size)
	}

	// Keep enough pixels for Retina and zoom without resizing the full
	// icon when the welcome window opens.
	thumbnail := resize(art, 256)
	write("cmd/lidelle/welcome-logo.png", thumbnail)
	if *welcome {
		return
	}

	if err := os.WriteFile("resources/icon-dev.png", data, 0o644); err != nil {
		log.Fatal(err)
	}
	write("cmd/lidelle/appicon-default.png", thumbnail)
	write("cmd/lidelle/appicon-amber.png", resize(art, 512))
	write("website/public/assets/icon.png", thumbnail)
}

func resize(art image.Image, side int) image.Image {
	thumbnail := image.NewNRGBA(image.Rect(0, 0, side, side))
	xdraw.CatmullRom.Scale(thumbnail, thumbnail.Bounds(), art, art.Bounds(), xdraw.Src, nil)
	return thumbnail
}

func write(path string, img image.Image) {
	out, err := os.Create(path)
	if err != nil {
		log.Fatal(err)
	}
	encodeErr := png.Encode(out, img)
	closeErr := out.Close()
	if encodeErr != nil {
		log.Fatal(encodeErr)
	}
	if closeErr != nil {
		log.Fatal(closeErr)
	}
}
