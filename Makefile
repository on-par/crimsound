PATH := $(HOME)/.blood/bin:$(PATH)
export PATH

# Joined to its command with &&: macOS's make 3.81 runs simple commands itself, without the PATH above.
need_blood = command -v blood >/dev/null || { echo "Blood not found: it is expected at ~/.blood/bin" >&2; exit 1; }

.PHONY: check build run bundle app clean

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
