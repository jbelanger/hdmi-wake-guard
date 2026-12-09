BINARY := build/hdmi-wake-guard
SOURCES := Sources/StormDetector.swift Sources/RecoveryEngine.swift Sources/AppDelegate.swift Sources/main.swift
FRAMEWORKS := -framework Cocoa -framework Carbon -framework CoreGraphics -framework IOKit

.PHONY: build test install uninstall clean

build: $(BINARY)

$(BINARY): $(SOURCES)
	@mkdir -p build
	swiftc -O $(FRAMEWORKS) $(SOURCES) -o $(BINARY)

test: Sources/StormDetector.swift Tests/StormDetectorTests.swift
	@mkdir -p build
	swiftc -framework Foundation -framework IOKit Sources/StormDetector.swift Tests/StormDetectorTests.swift -o build/storm-tests
	./build/storm-tests

install: build
	./scripts/install.sh

uninstall:
	./scripts/uninstall.sh

clean:
	rm -rf build
