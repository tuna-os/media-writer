module github.com/tuna-os/media-writer/helper

go 1.27.4

// The tacklebox pin MUST equal ../iso-builder/native/go.mod's
// (TestTackleboxPinMatchesNative). The engine shipped beside the helper is
// built from this exact pin by `go run ./cmd/build-engine` (see README.md).
// safedrives lives in ../iso-builder/safedrives, shared with the native/ app.
require (
	github.com/tuna-os/iso-builder/safedrives v0.0.0-20261124153751-ac498c3fe74a
	github.com/tuna-os/tacklebox v0.2.1-0.20261205072050-6c77538bc970
	golang.org/x/sys v0.50.0
	howett.net/plist v1.0.1
)

replace github.com/tuna-os/iso-builder/safedrives => ../iso-builder/safedrives
