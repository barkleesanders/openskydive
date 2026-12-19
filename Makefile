# cua-stream — build + sign.
# Signing: TCC keys Screen-Recording/Accessibility grants on the code-signing
# requirement. A certificate signature with an explicit --identifier gives
# `identifier + team` — stable across rebuilds (`make sign-check` proves it).
# SIGN_ID defaults to "-" (ad-hoc): it runs, but grants must be re-given after each
# rebuild. For stable grants: make install SIGN_ID="Developer ID Application: You (TEAMID)".
SIGN_ID  ?= -
SCRATCH  ?= $(HOME)/.local/share/cua-stream-build
APP      := build/CUAStream.app
REL      := $(SCRATCH)/release
INSTALL_APP ?= $(HOME)/Applications/CUAStream.app
INSTALL_BIN ?= $(HOME)/.local/bin/cuastream

.PHONY: all build test app sign sign-check install clean

all: sign

build:
	swift build -c release --scratch-path "$(SCRATCH)"

test:
	swift test --scratch-path "$(SCRATCH)"

app: build
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Helpers"
	cp Resources/Info.plist "$(APP)/Contents/Info.plist"
	cp "$(REL)/CUAStreamDaemon" "$(APP)/Contents/MacOS/CUAStream"
	cp "$(REL)/cuastream" "$(APP)/Contents/Helpers/cuastream"
	cp compat/cua "$(APP)/Contents/Helpers/cua-compat"
	chmod 755 "$(APP)/Contents/Helpers/cua-compat"

sign: app
	codesign --force --timestamp=none -s "$(SIGN_ID)" --identifier io.github.openskydive.cuastream.compat "$(APP)/Contents/Helpers/cua-compat"
	codesign --force --options runtime --timestamp=none -s "$(SIGN_ID)" --identifier io.github.openskydive.cuastream.cli "$(APP)/Contents/Helpers/cuastream"
	codesign --force --options runtime --timestamp=none -s "$(SIGN_ID)" --identifier io.github.openskydive.cuastream "$(APP)"
	codesign --verify --deep --strict "$(APP)"
	@codesign -d -r- "$(APP)" 2>&1 | grep designated
	@codesign -d -r- "$(APP)/Contents/Helpers/cuastream" 2>&1 | grep designated

# sign-check: prove the designated requirement survives a rebuild + re-sign.
sign-check:
	@codesign -d -r- "$(APP)" 2>&1 | grep designated > /tmp/cuastream-req-before.txt
	@$(MAKE) --no-print-directory sign >/dev/null
	@codesign -d -r- "$(APP)" 2>&1 | grep designated > /tmp/cuastream-req-after.txt
	@diff /tmp/cuastream-req-before.txt /tmp/cuastream-req-after.txt && echo "sign-check: designated requirement IDENTICAL across rebuild+resign:" && cat /tmp/cuastream-req-after.txt

install: sign
	mkdir -p "$(dir $(INSTALL_APP))" "$(dir $(INSTALL_BIN))"
	rm -rf "$(INSTALL_APP)"
	ditto "$(APP)" "$(INSTALL_APP)"
	ln -sf "$(INSTALL_APP)/Contents/Helpers/cuastream" "$(INSTALL_BIN)"
	@echo "installed $(INSTALL_APP); CLI -> $(INSTALL_BIN)"

clean:
	rm -rf build "$(SCRATCH)"
