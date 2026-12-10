BINARY := build/hdmi-wake-guard
APP_BUNDLE := build/HDMI Wake Guard.app
SOURCES := Sources/StormDetector.swift Sources/RecoveryEngine.swift Sources/AppDelegate.swift Sources/main.swift
FRAMEWORKS := -framework Cocoa -framework Carbon -framework CoreGraphics -framework IOKit -framework ServiceManagement

.PHONY: build app release test install uninstall clean

build: $(BINARY)

$(BINARY): $(SOURCES)
	@mkdir -p build
	swiftc -O $(FRAMEWORKS) $(SOURCES) -o $(BINARY)

app:
	./scripts/build-app.sh

release:
	./scripts/package-release.sh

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
