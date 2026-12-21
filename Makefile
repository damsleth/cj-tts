DERIVED := build
APP := $(DERIVED)/Build/Products/Debug/Speakd.app

.PHONY: gen test mac run-mac install-mac install clean

gen:
	xcodegen generate --quiet

test:
	swift test --package-path Packages/SpeakKit
	@if [ -d tests ]; then python3 -m unittest discover -s tests; fi

mac: gen
	xcodebuild -project Speakd.xcodeproj -scheme Speakd -configuration Debug \
	  -derivedDataPath $(DERIVED) -destination 'platform=macOS' build -quiet

# Matches the app by path, so a speakd daemon process never matches.
# Waits for the old instance to exit, or `open` just activates the dying one.
STOP_MAC = pkill -f 'Speakd.app/Contents/MacOS/Speakd' || true; \
	while pgrep -qf 'Speakd.app/Contents/MacOS/Speakd'; do sleep 0.1; done

# `open` drops the environment: SPEAKD_URL=… make run-mac runs the binary directly.
run-mac: mac
	@$(STOP_MAC)
	@if [ -n "$$SPEAKD_URL" ]; then $(APP)/Contents/MacOS/Speakd & else open $(APP); fi

# Launch at Login registers the app where it runs, so run it from /Applications.
install-mac: gen
	xcodebuild -project Speakd.xcodeproj -scheme Speakd -configuration Release \
	  -derivedDataPath $(DERIVED) -destination 'platform=macOS' build -quiet
	@$(STOP_MAC)
	rm -rf /Applications/Speakd.app
	cp -R $(DERIVED)/Build/Products/Release/Speakd.app /Applications/
	open /Applications/Speakd.app

# The speak and speak-reply symlinks; removes the launchd agent of older versions.
install:
	scripts/install.sh

clean:
	rm -rf $(DERIVED) Speakd.xcodeproj Packages/SpeakKit/.build
