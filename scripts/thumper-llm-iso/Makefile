# Thumper LLM server ISO (Ubuntu Server 24.04 + NVIDIA 580-server + llama.cpp CUDA sm_61)
#   make iso                      # default config.env (hostname thumper)
#   make iso CONFIG=config.thumper2.env
#   make smoke                    # optional QEMU autoinstall test (no GPU)
CONFIG ?= config.env
export CONFIG
HOST := $(shell . ./$(CONFIG) && echo $$HOSTNAME)

.PHONY: all iso fetch-iso llama model autoinstall smoke clean clean-out distclean
all: iso
fetch-iso:   ; scripts/fetch-iso.sh
llama:       ; scripts/build-llama.sh
model:       ; scripts/fetch-model.sh
autoinstall: ; scripts/gen-autoinstall.sh
iso: fetch-iso llama autoinstall
	@if . ./$(CONFIG) && [ "$$BAKE_MODEL" = 1 ]; then scripts/fetch-model.sh; fi
	scripts/remaster.sh
smoke: ; scripts/smoke-qemu.sh
# clean: per-host staging + ISOs (keeps cached Ubuntu ISO, llama build, models, credentials)
clean:
	rm -rf out/*/stage out/*/smoke out/*.iso out/*.iso.sha256
clean-out:
	rm -rf out
distclean: clean-out
	rm -rf cache
