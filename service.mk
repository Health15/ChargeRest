# Build rules for the root service (chargerestd). This file is published together with the
# service source so anyone can rebuild the binary and compare it with a release.
# Keep the flags and the file order identical: they determine the exact bytes of the binary.

SWIFTC  ?= xcrun swiftc
CLANG   ?= xcrun clang
TARGET  := arm64-apple-macos14.0
BUILD   := build

SWIFT_FLAGS := -O -target $(TARGET) -swift-version 5 -import-objc-header src/Common/SMCBridge.h
CFLAGS      := -O2 -target $(TARGET) -Wall -Wextra

SERVICE_SWIFT := src/Common/Constants.swift src/Common/Models.swift src/Common/Stores.swift \
                 src/Common/SMC.swift src/Common/ChargeHardware.swift src/Common/Battery.swift \
                 src/Common/Policy.swift
PURE_SWIFT    := src/Common/Constants.swift src/Common/Models.swift src/Common/Policy.swift
SMC_OBJ       := $(BUILD)/smc.o
SERVICE_FRAMEWORKS := -framework IOKit -framework Foundation

INSTALLED_DAEMON := /Library/Application Support/ChargeRest/chargerestd

.PHONY: daemon test verify

$(BUILD):
	mkdir -p $(BUILD)

$(SMC_OBJ): src/Common/smc.c src/Common/smc.h | $(BUILD)
	$(CLANG) $(CFLAGS) -c $< -o $@

daemon: $(BUILD)/chargerestd
$(BUILD)/chargerestd: $(SERVICE_SWIFT) src/Daemon/main.swift $(SMC_OBJ)
	@echo "🔨 chargerestd"
	$(SWIFTC) $(SWIFT_FLAGS) $(SERVICE_SWIFT) src/Daemon/main.swift $(SMC_OBJ) $(SERVICE_FRAMEWORKS) -o $@
	codesign --force --sign - --identifier com.chargerest.daemon $@

# Charging policy tests, including replays of real overnight charging logs.
test: | $(BUILD)
	$(SWIFTC) -Onone -target $(TARGET) -swift-version 5 -parse-as-library $(PURE_SWIFT) tests/PolicyTests.swift -o $(BUILD)/policy-tests
	$(BUILD)/policy-tests

# Compares the code of a freshly built service with another copy, ignoring code signatures:
#   make verify                                                  the installed service
#   make verify BIN=ChargeRest.app/Contents/Helpers/chargerestd  the one inside a release
verify: daemon
	@./scripts/verify-daemon.sh "$(BUILD)/chargerestd" "$${BIN:-$(INSTALLED_DAEMON)}"
