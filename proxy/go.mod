module github.com/voxgig/station/proxy

go 1.22.0

// R2 (design §5.3): the proxy holds the sekreto instance and the provider
// credentials, resolving through its OWN chain by its OWN mapping (§8.3).
// Real versions, so the module resolves outside a go workspace; the
// Makefile's go.work still points each one at a sibling checkout.
require github.com/voxgig/sekreto/go v0.0.0-20260916220330-32b83acba90a

// The optional capture file (design §8.5, D-2026-12-16-1). SQLite built to
// WebAssembly runs apart from the memory that holds the credentials, needs
// no C toolchain, and builds wherever go install does. Its write-ahead log
// under an exclusive lock needs wazero 1.9, which sets the go version above.
require github.com/ncruces/go-sqlite3 v0.23.3

require (
	github.com/ncruces/julianday v1.0.0 // indirect
	github.com/tetratelabs/wazero v1.9.0 // indirect
	github.com/voxgig/plugin/go v0.0.0-20260901203214-91f294b7a228 // indirect
	golang.org/x/sys v0.30.0 // indirect
)
