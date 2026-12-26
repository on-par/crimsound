PATH := $(HOME)/.blood/bin:$(PATH)
export PATH

# Joined to its command with &&: macOS's make 3.81 runs simple commands itself, without the PATH above.
need_blood = command -v blood >/dev/null || { echo "Blood not found: run make setup, which installs it in ~/.blood/bin" >&2; exit 1; }

.PHONY: setup check test modules verify build run bundle app clean

setup:
	./scripts/setup.sh

check:
	@$(need_blood) && blood check

test:
	@$(need_blood) && blood test

modules:
	@$(need_blood) && ./scripts/check-modules.sh

# What must pass before a change is done. One after another: they share the store in .blood.
verify:
	@$(need_blood) && blood check && blood test && ./scripts/check-modules.sh && blood build -o build/crimsound

build:
	@$(need_blood) && blood build -o build/crimsound

run: build
	./build/crimsound $(if $(PROJECT),"$(PROJECT)")

bundle:
	@$(need_blood) && ./scripts/bundle.sh

app: bundle
	open build/CrimSound.app

clean:
	rm -rf build
