PATH := $(HOME)/.blood/bin:$(PATH)
export PATH

# Joined to its command with &&: macOS's make 3.81 runs simple commands itself, without the PATH above.
need_blood = command -v blood >/dev/null || { echo "Blood not found: run make setup, which installs it in ~/.blood/bin" >&2; exit 1; }

# What `make compare` compares with.
BASE ?= origin/main

# Holds the answers in evals/compose/recorded to their cases. No provider, no network.
build_eval = mkdir -p build && blood build compose_eval.main -o build/compose-eval
recorded_evals = $(build_eval) && build/compose-eval recorded evals/compose

.PHONY: setup check check-c test modules test-ios-files test-heard verify verify-portable compare bench eval-compose build checker mcp test-gate test-edit-keys test-vocals test-plugins test-listener listener remote-client run bundle app mac-release ios ios-device ios-archive ios-testflight release clean

setup:
	./scripts/setup.sh

check:
	@$(need_blood) && blood check

# The C and Objective-C that blood check does not look at, in seconds. Without it, blood test compiles a file with a mistake in
# it anew for every test that needs it, which takes half an hour. What test-plugins builds has settings of its own.
check-c:
	@git ls-files --cached --others --exclude-standard 'apps/mac/ffi/*.[cm]' 'packages/engine/ffi/*.[cm]' apps/ios/host/no_host.c apps/ios/host/absent.c | grep -v /plugin_test_ | xargs -P 8 -n 4 xcrun clang -fsyntax-only -fobjc-arc

# Some tests render whole songs. On a busy Mac they take several times as long as they should, which is no failure.
export BLOOD_TEST_TIMEOUT_MS ?= 120000

test: check-c
	@$(need_blood) && blood test

modules:
	@$(need_blood) && ./scripts/check-modules.sh

# Cuts the iPhone app's saving off at every step, here on the Mac: it needs no iOS SDK.
test-ios-files:
	@./apps/ios/scripts/test-files.sh

# That talking to Compose loses no words when the recognizer starts anew.
test-heard:
	@./packages/listen/test.sh

# Who gets into the MCP server's socket, and what hostile input does to it, under the address sanitizer.
test-gate:
	@./apps/mac/scripts/test-gate.sh

# That a text in a sheet or a plugin's window gets the keys of the Edit menu, whatever the arrangement can do.
test-edit-keys:
	@./apps/mac/scripts/test-edit-keys.sh

# What the setups of local vocals and of stems leave when they are cut off, without a network.
test-vocals:
	@./apps/mac/scripts/test-vocals.sh

# That a plugin that crashes or hangs is caught before the app loads it, and that a crash of the app says whose it was.
# apps/mac/scripts/test-plugins.sh installed tries every plugin of this Mac.
test-plugins:
	@./apps/mac/scripts/test-plugins.sh

# What the app makes of the program that turns speech into text, also when that fails, without a microphone or a model.
# apps/mac/scripts/test-listener.sh real has the real one listen to a voice of this Mac.
test-listener:
	@./apps/mac/scripts/test-listener.sh

# What must pass before a change is done. One after another: they share one store.
verify: check-c
	@$(need_blood) && blood check && blood test && $(recorded_evals) && ./scripts/check-modules.sh && ./apps/ios/scripts/test-files.sh && ./packages/listen/test.sh && ./apps/mac/scripts/test-gate.sh && ./apps/mac/scripts/test-edit-keys.sh && ./apps/mac/scripts/test-vocals.sh && ./apps/mac/scripts/test-plugins.sh && ./apps/mac/scripts/test-listener.sh && ./apps/mac/scripts/build-checker.sh build/crimsound-plugin-check && ./apps/mac/scripts/build-listener.sh build/crimsound-listener && blood build daw.main -o build/crimsound && blood build remote_client.main -o build/remote-client && blood build crimsound_mcp.main -o build/crimsound-mcp

# The part of verify that needs no Mac: what GitHub runs, on Linux, for every pull request.
# It names the files of the tests: given a folder, Blood adds the apps' tests that use it, and those need the C code.
verify-portable:
	@$(need_blood) && blood check && blood test packages/*/*_tests.blood apps/compose-eval/src/*_tests.blood && $(recorded_evals) && ./scripts/check-modules.sh

# For a change that should change nothing, such as moving files: builds and starts BASE and HEAD, and compares.
compare:
	@$(need_blood) && ./scripts/compare.sh $(BASE)

# How much of real time a heavy session takes on one core and on more. Under a name of its own: an older build would open the app.
bench:
	@$(need_blood) && rm -f build/crimsound-bench && blood build daw.main -o build/crimsound-bench && ./build/crimsound-bench --bench

# How well a provider composes: see docs/compose.md. Without one, only the recorded answers are checked. ARGS is for the
# script, as in make eval-compose PROVIDER=claude ARGS="--runs 1 --cases easy,edit".
eval-compose:
	@$(need_blood) && $(if $(PROVIDER),$(build_eval) && python3 scripts/eval-compose.py $(PROVIDER) $(ARGS),$(recorded_evals))

build: checker listener
	@$(need_blood) && blood build daw.main -o build/crimsound

# The program that tries plugins for the app, which looks for it beside itself.
checker:
	@./apps/mac/scripts/build-checker.sh build/crimsound-plugin-check

# The program that turns speech into text, which the app looks for beside itself too.
listener:
	@./apps/mac/scripts/build-listener.sh build/crimsound-listener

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

# These four are for giving CrimSound to others: see docs/release.md. ARGS is for the script, as in
# make release ARGS="--mac --version 1.2.3".
# Signed with the Developer ID, notarized and stapled: build/release/CrimSound-VERSION.dmg and .zip.
mac-release:
	@./apps/mac/scripts/release.sh $(ARGS)

# The iPhone app's .ipa for the App Store, and with ios-testflight its upload.
ios-archive:
	@./apps/ios/scripts/testflight.sh --skip-upload $(ARGS)

ios-testflight:
	@./apps/ios/scripts/testflight.sh $(ARGS)

# Both, in one command that asks nothing.
release:
	@./scripts/release.sh $(ARGS)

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
