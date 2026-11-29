# Builds "Bazuca Bright.app" (one universal binary for Apple silicon and Intel, macOS 12+), installs it in
# /Applications and starts it at login. `make zip` makes Bazuca-Bright.zip for a GitHub release instead.
# The bundle is put together in a new folder and moved into place: rewriting the binary in place makes the
# kernel kill the next launch (cached signature no longer matches, OS_REASON_CODESIGNING).
# Personal settings go in local.mk (not in git), for example:
#   SIGN = Apple Development          sign with your certificate (Xcode › Settings › Apple Accounts); with the
#                                     default ad-hoc signature macOS asks for the permissions again after every build
#   OTHER = user@other-mac.local      `make other` copies the installed app to that Mac and restarts it there
NAME = bright
ID = com.bazucasoft.bright
EXE = Bazuca Bright
APP = /Applications/Bazuca Bright.app
TMP = $(NAME).app.tmp
ZIP = Bazuca-Bright.zip
SIGN = -
SWIFTC = swiftc -O -swift-version 5
-include local.mk
# `install` (re)registers the login item: from inside the app on macOS 13+ when signed with a certificate,
# otherwise ~/Library/LaunchAgents.
RESTART = "$(APP)/Contents/MacOS/$(EXE)" install

install: bundle
	rm -rf "$(APP)" && mv $(TMP) "$(APP)"
	$(RESTART)

# The app for a GitHub release, always ad-hoc signed: $(ZIP)
zip:
	$(MAKE) bundle SIGN=-
	rm -rf zip.tmp && mkdir zip.tmp && mv $(TMP) "zip.tmp/$(EXE).app"
	ditto -c -k --keepParent "zip.tmp/$(EXE).app" $(ZIP)
	rm -rf zip.tmp

# actool resolves relative paths against the folder it first ran in, hence $(CURDIR).
bundle:
	rm -rf $(TMP) && mkdir -p $(TMP)/Contents/MacOS $(TMP)/Contents/Resources $(TMP)/Contents/Library/LaunchAgents
	$(SWIFTC) -target arm64-apple-macos12.0 -o $(TMP)/arm64 *.swift
	$(SWIFTC) -target x86_64-apple-macos12.0 -o $(TMP)/x86_64 *.swift
	lipo -create -output "$(TMP)/Contents/MacOS/$(EXE)" $(TMP)/arm64 $(TMP)/x86_64
	rm $(TMP)/arm64 $(TMP)/x86_64
	strip -x "$(TMP)/Contents/MacOS/$(EXE)"
	cp Info.plist $(TMP)/Contents/
	cp LICENSE $(TMP)/Contents/Resources/
	xcrun actool $(CURDIR)/$(NAME).icon --compile $(CURDIR)/$(TMP)/Contents/Resources --platform macosx --minimum-deployment-target 12.0 \
		--app-icon $(NAME) --output-partial-info-plist $(CURDIR)/$(TMP)/icon.plist >/dev/null && rm $(TMP)/icon.plist
	cp launchd.plist $(TMP)/Contents/Library/LaunchAgents/$(ID).plist
	codesign -s "$(SIGN)" -f $(TMP)

other:
	@[ -n "$(OTHER)" ] || { echo "Set OTHER = user@host in local.mk"; exit 1; }
	ssh $(OTHER) 'rm -rf /Applications/$(TMP)'
	scp -rq "$(APP)" $(OTHER):/Applications/$(TMP)
	ssh $(OTHER) 'rm -rf "$(APP)" && mv /Applications/$(TMP) "$(APP)" && { $(RESTART); }'

clean:
	rm -rf $(TMP) zip.tmp $(ZIP)

# Publishes v$(VERSION) on GitHub with $(ZIP) (needs gh with push access): change CFBundleShortVersionString in
# Info.plist and commit first. The notes list the commits since the previous release.
VERSION = $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
release:
	@[ -z "$$(git status --porcelain)" ] || { echo "Commit your changes first."; exit 1; }
	@! gh release view v$(VERSION) >/dev/null 2>&1 || { echo "v$(VERSION) exists: change CFBundleShortVersionString in Info.plist."; exit 1; }
	git push -q
	$(MAKE) zip
	git fetch -q --tags
	N=$$(mktemp) && PREV=$$(git describe --tags --abbrev=0 2>/dev/null || true) && \
		{ git log --format='- %s' $${PREV:+$$PREV..}HEAD; printf '\nInstall and requirements: see the README.\n'; } > $$N && \
		gh release create v$(VERSION) $(ZIP) --title "$(EXE) $(VERSION)" --notes-file $$N; rm -f $$N
	rm -f $(ZIP)

.PHONY: install release zip bundle other clean
