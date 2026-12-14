PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
BINARY = ramsqueeze
RELEASE_BIN = .build/release/$(BINARY)

.PHONY: build release test install uninstall clean

build:
	swift build

release:
	swift build -c release

test:
	swift test

install: release
	install -d "$(BINDIR)"
	install -m 755 "$(RELEASE_BIN)" "$(BINDIR)/$(BINARY)"
	@echo "Installed $(BINDIR)/$(BINARY)"

uninstall:
	rm -f "$(BINDIR)/$(BINARY)"

clean:
	swift package clean
	rm -rf .build
