PATH := $(HOME)/.blood/bin:$(PATH)
export PATH

# Joined to its command with &&: macOS's make 3.81 runs simple commands itself, without the PATH above.
need_blood = command -v blood >/dev/null || { echo "Blood not found: run make setup, which installs it in ~/.blood/bin" >&2; exit 1; }

# What `make compare` compares with.
BASE ?= origin/main

.PHONY: setup check test modules test-ios-files verify verify-portable compare build mcp test-gate remote-client run bundle app ios ios-device clean

setup:
	./scripts/setup.sh

check:
	@$(need_blood) && blood check

test:
	@$(need_blood) && blood test

modules:
	@$(need_blood) && ./scripts/check-modules.sh

# Cuts the iPhone app's saving off at every step, here on the Mac: it needs no iOS SDK.
test-ios-files:
	@./apps/ios/scripts/test-files.sh

# Who gets into the MCP server's socket, and what hostile input does to it, under the address sanitizer.
test-gate:
	@./apps/mac/scripts/test-gate.sh

# What must pass before a change is done. One after another: they share the store in .blood.
verify:
	@$(need_blood) && blood check && blood test && ./scripts/check-modules.sh && ./apps/ios/scripts/test-files.sh && ./apps/mac/scripts/test-gate.sh && blood build daw.main -o build/crimsound && blood build remote_client.main -o build/remote-client && blood build crimsound_mcp.main -o build/crimsound-mcp

# The part of verify that needs no Mac: what GitHub runs, on Linux, for every pull request.
# It names the files of the tests: given a folder, Blood adds the apps' tests that use it, and those need the C code.
verify-portable:
	@$(need_blood) && blood check && blood test packages/*/*_tests.blood && ./scripts/check-modules.sh

# For a change that should change nothing, such as moving files: builds and starts BASE and HEAD, and compares.
compare:
	@$(need_blood) && ./scripts/compare.sh $(BASE)

build:
	@$(need_blood) && blood build daw.main -o build/crimsound

# The helper that AI programs start to reach the app: see docs/mcp.md. The app looks for it beside itself.
mcp:
	@$(need_blood) && blood build crimsound_mcp.main -o build/crimsound-mcp

# A remote control for the terminal, to test the app's: see docs/remote.md.
remote-client:
	@$(need_blood) && blood build remote_client.main -o build/remote-client

run: build
	./build/crimsound $(if $(PROJECT),"$(PROJECT)")

bundle:
	@$(need_blood) && ./apps/mac/scripts/bundle.sh

app: bundle
	open build/CrimSound.app

xcode_ios = $(need_blood) && xcodebuild -quiet -project apps/ios/CrimSound.xcodeproj -scheme CrimSound -configuration Release -derivedDataPath build/ios

# The iPhone app, for the simulator: build/ios/Build/Products/Release-iphonesimulator/CrimSound.app. These two need Xcode with
# the iOS SDK, so `make verify` leaves them out.
ios:
	@$(xcode_ios) -destination 'generic/platform=iOS Simulator' build

# That it builds for an iPhone too. It is not signed: to put it on yours, use Xcode, as the README says.
ios-device:
	@$(xcode_ios) -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build

clean:
	rm -rf build
