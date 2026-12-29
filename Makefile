# One build entry point. Run make help for supported targets.
.DEFAULT_GOAL := all

ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
CARGO ?= cargo
GRADLE ?= ./gradlew
ANDROID_TASKS ?= :app:assembleFossDebug :app:assembleFossRelease
XCODEBUILD ?= xcodebuild
POD ?= pod
IOS_CONFIGURATION ?= Release
IOS_DESTINATION ?= generic/platform=iOS Simulator
IOS_CODE_SIGNING_ALLOWED ?= NO
IOS_DERIVED_DATA ?= $(ROOT)/build/ios
DOCKER ?= docker
NIO_BACKEND_IMAGE ?= nio-swap-history-backend:local

.PHONY: all rust android ios iOS docker help

all: rust android ios docker

rust:
	$(CARGO) build --locked --release --manifest-path "$(ROOT)/backend/Cargo.toml"

android:
	cd "$(ROOT)/android" && $(GRADLE) $(ANDROID_TASKS)

# Use a shared application scheme so clean clones work without opening Xcode.
# Install locked CocoaPods only if needed; never silently update Podfile.lock.
ios:
	@if [ "$$(uname -s)" != Darwin ]; then echo "iOS builds require macOS and Xcode" >&2; exit 1; fi
	@cd "$(ROOT)" && if ! cmp -s Podfile.lock Pods/Manifest.lock; then $(POD) install --deployment; fi
	cd "$(ROOT)" && $(XCODEBUILD) -workspace NIOPowerSwapAssist.xcworkspace \
		-scheme NIOPowerSwapAssist -configuration "$(IOS_CONFIGURATION)" \
		-destination "$(IOS_DESTINATION)" -derivedDataPath "$(IOS_DERIVED_DATA)" \
		CODE_SIGNING_ALLOWED=$(IOS_CODE_SIGNING_ALLOWED) build

iOS: ios

# Image builds never need deployment credentials or a running PostgreSQL.
docker:
	$(DOCKER) build --tag "$(NIO_BACKEND_IMAGE)" "$(ROOT)/backend"

help:
	@printf '%s\n' \
		'make all       Build Rust, Android, iOS and Docker (default; macOS)' \
		'make rust      Build locked Rust release binary' \
		'make android   Build FOSS debug and release APKs' \
		'make ios|iOS   Build unsigned Release iOS app for a simulator by default' \
		'make docker    Build the backend container image without deployment credentials' \
		'./deploy.sh    Build and start backend + PostgreSQL, then wait for health'
