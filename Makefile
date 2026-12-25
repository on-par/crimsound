PATH := $(HOME)/.blood/bin:$(PATH)
export PATH

# Joined to its command with &&: macOS's make 3.81 runs simple commands itself, without the PATH above.
need_blood = command -v blood >/dev/null || { echo "Blood not found: run make setup, which installs it in ~/.blood/bin" >&2; exit 1; }

.PHONY: setup check build run bundle app clean

setup:
	./scripts/setup.sh

check:
	@$(need_blood) && blood check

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
