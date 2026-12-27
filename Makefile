# Bailey: Xcode 负责构建与测试，Make 只提供统一入口。
.DEFAULT_GOAL := help
.NOTPARALLEL:

PROJECT := Bailey.xcodeproj
SCHEME := Bailey
CONFIGURATION ?= Debug
DESTINATION := platform=macOS,arch=arm64
DERIVED_DATA := .build/DerivedData
DEV_DERIVED_DATA := .build/DerivedData-Dev
DEV_FLAGS := BAILEY_BUNDLE_SUFFIX=.dev 'BAILEY_APP_NAME=Bailey Dev' \
	BAILEY_DOCUMENT_HANDLER_RANK=None 'BAILEY_FINDER_SERVICE_NAME=Add Folder to Bailey Dev'
SOURCE_PACKAGES := .build/SourcePackages
APP_BUNDLE = Bailey.app
APP = $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/$(APP_BUNDLE)
RELEASE_APP := $(DERIVED_DATA)/Build/Products/Release/Bailey.app
RELEASE_DSYM := $(RELEASE_APP).dSYM
ARCHIVE := .build/releases/bailey-$(VERSION)-macos-arm64.zip
DSYM_ARCHIVE := .build/releases/bailey-$(VERSION)-macos-arm64.dSYM.zip

# 按 Package.resolved 固定版本；与 Xcode 的工程、scheme、测试目标共用。
XCODEBUILD = xcodebuild -project $(PROJECT) -scheme $(SCHEME) \
	-configuration $(CONFIGURATION) -destination '$(DESTINATION)' \
	-derivedDataPath $(DERIVED_DATA) -clonedSourcePackagesDirPath $(SOURCE_PACKAGES) \
	-skipPackageUpdates -disableAutomaticPackageResolution
TEST_COVERAGE ?= NO
NO_COVERAGE_FLAGS := ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO
VERIFY_NO_COVERAGE = segments="$$(xcrun size -m "$$executable")"; \
	if printf '%s\n' "$$segments" | grep -Eq '^Segment __LLVM_COV:|^[[:space:]]+Section __llvm_prf_'; then \
		echo 'Release 仍包含测试覆盖率插桩' >&2; exit 1; \
	fi
# Only suites verified with separate native XCTest workers may run in parallel.
PARALLEL_HOST_CLASSES := GitBrowsingRecoveryTests GitCommitActionTests GitCommitPolicyTests \
	GitWorktreeCommitActionTests GitBatchCommitActionTests GitSquashCommitActionTests \
	GitGraphReferenceGroupTests GitGraphSelectionTests GitHostedRemoteURLTests GitRemoteBranchActionTests \
	GitRepositoryFixtureTests GitSmartCommitTests GitStashActionTests GitTagActionTests \
	GitUncommittedActionTests GitWorkspaceActionTests ShortcutSearchTests SourceLineProjectionTests TunnelStoreTests \
	GitConcurrentProjectTests GitDiffHunkTests GitNativeDialogTests GitScrollFocusTests GitGraphWorktreePresentationTests \
	HighlightQueryCacheTests MarkdownNavigationTests NativeCodeClipViewTests NativeGlyphPainterTests \
	SSHHostConfigurationTests RasterRegionDecoderTests TextEditDeltaTests \
	GitBranchActionTests GitRemotePublicationTests GitBranchArchiveTests \
	GitStatusProjectionTests GitStatusDiscardTests GitHistoryPagingTests GitStatusRecoveryTests \
	GitWorktreeHistoryTests GitWorktreeMutationTests GitGraphHistoryOrderTests GitStatusTransportTests \
	FileTreeProjectionTests FileTreeSelectionTests FileTreeTransferTests FileTreeFinderImportTests FileTreeCacheTests \
	FileTreeWatcherLifetimeTests FileTreeSymlinkEventTests FileTreeNativeEventTests FileTreeEventRecoveryTests FileTreeIndexEventTests \
	DiffEngineCorrectnessTests CommitGraphTopologyTests TextCoordinateCorrectnessTests ProjectFileIndexModelTests
PARALLEL_HOST_SELECTORS := $(addprefix BaileyTests/,$(PARALLEL_HOST_CLASSES))
PARALLEL_HOST_PATTERNS := $(foreach T,$(PARALLEL_HOST_SELECTORS),$(T) $(T)/%)
PARALLEL_SELECTION = $(filter $(PARALLEL_HOST_PATTERNS),$(ONLY_TESTING))
SERIAL_SELECTION = $(filter-out $(PARALLEL_HOST_PATTERNS),$(ONLY_TESTING))
PARALLEL_SELECTED_CLASSES = $(sort $(foreach T,$(PARALLEL_SELECTION),$(word 2,$(subst /, ,$(T)))))
TEST_ACTION = $(if $(filter 1,$(REUSE_TEST_BUILD)),test-without-building,test)
TEST_BUNDLE = BaileyTests
TEST_HOST = Bailey Dev.app
TEST_XCODEBUILD = $(if $(strip $(TEST_RUN_FILE)),xcodebuild -xctestrun '$(abspath $(TEST_RUN_FILE))' -destination '$(DESTINATION)',$(XCODEBUILD) $(SIGNING_FLAGS) $(VERSION_FLAGS) $(DEV_FLAGS))
# 校验本次实际 XCTest 结果；不为选择器再启动一次 Xcode。
TEST_RUN_SETUP = mkdir -p '$(abspath $(DERIVED_DATA))/Logs/Test'; \
	case '$(TEST_WORKERS)' in ''|*[!0-9]*) echo 'TEST_WORKERS must be a positive integer' >&2; exit 2;; esac; \
	test '$(TEST_WORKERS)' -ge 1 || { echo 'TEST_WORKERS must be a positive integer' >&2; exit 2; }; \
	if [ -n '$(strip $(TEST_RUN_FILE))' ]; then \
		test '$(REUSE_TEST_BUILD)' = 1 || { echo 'TEST_RUN_FILE requires REUSE_TEST_BUILD=1' >&2; exit 2; }; \
		python3 -c 'import plistlib,sys; r=plistlib.load(open(sys.argv[1],"rb")); t=[t for c in r["TestConfigurations"] for t in c["TestTargets"]]; sys.exit(0 if len(t)==1 and t[0]["BlueprintName"]==sys.argv[2] and t[0]["TestHostPath"]==sys.argv[3] else "XCTest run file does not match the requested target/configuration")' '$(abspath $(TEST_RUN_FILE))' '$(TEST_BUNDLE)' '__TESTROOT__/$(CONFIGURATION)/$(TEST_HOST)'; \
	fi; \
	run_xctest() { \
		selected="$$1"; excluded="$$2"; action="$$3"; workers="$$4"; set --; \
		for item in $$selected; do set -- "$$@" "-only-testing:$$item"; done; \
		for item in $$excluded; do set -- "$$@" "-skip-testing:$$item"; done; \
		if [ "$$workers" -gt 1 ]; then set -- "$$@" -parallel-testing-enabled YES -parallel-testing-worker-count "$$workers"; \
		else set -- "$$@" -parallel-testing-enabled NO; fi; \
		result='$(abspath $(DERIVED_DATA))/Logs/Test/Test-$(SCHEME)-'$$(uuidgen)'.xcresult'; \
		$(TEST_XCODEBUILD) "$$@" -enableCodeCoverage $(TEST_COVERAGE) -resultBundlePath "$$result" "$$action"; \
		python3 scripts/validate-xctest-results.py "$$result" "$$selected" "$$excluded"; \
	}
# Bailey Dev shares its bundle identity and XCTest session across checkouts.
DEV_OPERATION_LOCK = set -eu; mkdir -p '$(CURDIR)/.build'; \
	lock="$$(getconf DARWIN_USER_TEMP_DIR)chiimagnus.bailey.dev-test.lock"; \
	exec 9>"$$lock"; \
	/usr/bin/lockf -s -t 0 9 || { \
		echo '无法取得当前用户的 Bailey Dev 构建／测试锁；请等待已有操作结束。' >&2; exit 2; \
	}; trap 'exit 130' INT; trap 'exit 143' TERM
comma := ,
VERSION_FLAGS = $(if $(strip $(VERSION)),MARKETING_VERSION=$(VERSION)) \
	$(if $(strip $(BUILD_NUMBER)),CURRENT_PROJECT_VERSION=$(BUILD_NUMBER))

ifeq ($(SIGNING),adhoc)
SIGNING_FLAGS = CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual
else ifeq ($(SIGNING),release)
SIGNING_FLAGS = 'CODE_SIGN_IDENTITY=$(SIGNING_IDENTITY)' 'DEVELOPMENT_TEAM=$(SIGNING_TEAM)' \
	CODE_SIGN_STYLE=Manual $(if $(strip $(SIGNING_KEYCHAIN)),'OTHER_CODE_SIGN_FLAGS=--keychain "$(SIGNING_KEYCHAIN)"')
else
SIGNING_FLAGS =
endif

.PHONY: help doctor build build\:dev build\:release build\:test build\:ui test test\:ui package clean

help:
	@printf '%s\n' \
		'Bailey · Xcode 原生构建与测试' \
		'  make build                              正式 Bailey Debug 构建并验签' \
		'  make build:dev                          独立 Bailey Dev 构建并验签' \
		'  make test                               使用 Bailey Dev 运行完整宿主 XCTest' \
		'  make test:类名1,类名2,...              运行一个或多个宿主 XCTest 类' \
		'  make build:test                         只编译宿主 XCTest，生成原生 xctestrun' \
		'  make build:ui                           只编译独立 UI Test（不启动 App）' \
		'  make test:ui                            使用 Bailey Dev 执行完整 App UI Test' \
		'  make test SIGNING=adhoc                 临时签名运行宿主 XCTest（隔离环境）' \
		'  make build:release                      Release 构建并验签' \
		'  make build:release SIGNING=adhoc        无开发证书时验证 Release 构建' \
		'  make test ONLY_TESTING="BaileyTests/类名1 BaileyTests/类名2"  运行多个 XCTest 类' \
		'  make test REUSE_TEST_BUILD=1            仅复跑同一已构建的测试产物（源码与配置未变）' \
		'  make test TEST_WORKERS=8                调整已验证隔离的宿主类并行数（默认按性能核心数，最多 8）' \
		'  make test TEST_WORKERS=1                完全串行，用于独立性能测量' \
		'  make test REUSE_TEST_BUILD=1 TEST_RUN_FILE=...  直接使用刚生成的原生 xctestrun' \
		'  make test TEST_COVERAGE=YES             显式采集代码覆盖率' \
		'  make package VERSION=X.Y.Z BUILD_NUMBER=N  制作并验证 App 与 dSYM ZIP' \
		'  make clean                              Xcode 清理构建产物' \
		'  make doctor                             检查 Xcode 工具链'

doctor:
	@command -v xcodebuild >/dev/null
	@test -d '$(PROJECT)'
	@xcodebuild -version

build:
	$(XCODEBUILD) $(SIGNING_FLAGS) $(VERSION_FLAGS) $(BUILD_FLAGS) build
	codesign --verify --deep --strict '$(APP)'

build\:dev build\:test build\:ui test test\:ui: DERIVED_DATA = $(DEV_DERIVED_DATA)

build\:dev: APP_BUNDLE = Bailey Dev.app
build\:dev: BUILD_FLAGS = $(if $(filter Release,$(CONFIGURATION)),$(NO_COVERAGE_FLAGS))
build\:dev:
	@$(DEV_OPERATION_LOCK); \
	$(XCODEBUILD) $(SIGNING_FLAGS) $(VERSION_FLAGS) $(DEV_FLAGS) $(BUILD_FLAGS) build; \
	codesign --verify --deep --strict '$(APP)'; \
	test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' '$(APP)/Contents/Info.plist')" = chiimagnus.bailey.dev; \
	if [ '$(CONFIGURATION)' = Release ]; then \
		executable='$(APP)/Contents/MacOS/bailey'; $(VERIFY_NO_COVERAGE); \
	fi

build\:release: CONFIGURATION = Release
build\:release: BUILD_FLAGS = $(NO_COVERAGE_FLAGS)
build\:release: build
	@set -eu; \
		app='$(RELEASE_APP)'; executable="$$app/Contents/MacOS/bailey"; \
		fonts="$$app/Contents/Resources/swiftui-math_SwiftUIMath.bundle/Contents/Resources/mathFonts.bundle"; \
		test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$$app/Contents/Info.plist")" = chiimagnus.bailey; \
		$(VERIFY_NO_COVERAGE); \
		test -f "$$fonts/latinmodern-math.otf" && test -f "$$fonts/latinmodern-math.plist"; \
		temp=$$(mktemp -d '.build/.release-sign.XXXXXX'); \
		trap 'rm -f "$$temp"/cert-*; rmdir "$$temp"' EXIT; \
		if codesign -dv "$$app" 2>&1 | grep -q '^Signature=adhoc$$'; then \
			identity=-; \
		else \
			codesign -d --extract-certificates="$$temp/cert-" "$$app"; \
			identity=$$(shasum -a 1 "$$temp/cert-0" | awk '{print toupper($$1)}'); \
		fi; \
		find "$$fonts" -type f \( -name '*.otf' -o -name '*.plist' \) \
			! -name 'latinmodern-math.otf' ! -name 'latinmodern-math.plist' -delete; \
		rm -f "$$fonts/math_table_to_plist.py"; \
		codesign --force --sign "$$identity" $(if $(strip $(SIGNING_KEYCHAIN)),--keychain '$(SIGNING_KEYCHAIN)') \
			--preserve-metadata=entitlements,requirements,flags,identifier "$$app"; \
		codesign --verify --deep --strict "$$app"; \
		printf '已精简并验签 Release：'; du -sh "$$app"

build\:test: DEV_FLAGS += $(if $(filter Release,$(CONFIGURATION)),ENABLE_TESTABILITY=YES)
build\:ui: SCHEME = Bailey-UI
build\:test build\:ui:
	@$(DEV_OPERATION_LOCK); \
	$(XCODEBUILD) $(SIGNING_FLAGS) $(VERSION_FLAGS) $(DEV_FLAGS) -enableCodeCoverage $(TEST_COVERAGE) build-for-testing

test\:ui: TEST_WORKERS ?= 1
test\:ui: SCHEME = Bailey-UI
test\:ui: TEST_BUNDLE = BaileyUITests
test\:ui: TEST_HOST = BaileyUITests-Runner.app
test\:ui:
	@$(DEV_OPERATION_LOCK); \
	export TEST_RUNNER_DEVELOPER_DIR="$$(xcode-select -p)"; \
	test '$(TEST_WORKERS)' = 1 || { echo 'BaileyUITests require an exclusive desktop' >&2; exit 2; }; \
	$(TEST_RUN_SETUP); run_xctest '$(strip $(ONLY_TESTING))' '' '$(TEST_ACTION)' 1

test: TEST_WORKERS ?= $(if $(filter YES,$(TEST_COVERAGE)),1,$(shell /usr/sbin/sysctl -n hw.perflevel0.physicalcpu | awk '{print ($$1 < 8 ? $$1 : 8)}'))
test: APP_BUNDLE = Bailey Dev.app
test: DEV_FLAGS += $(if $(filter Release,$(CONFIGURATION)),ENABLE_TESTABILITY=YES)
test:
	@$(DEV_OPERATION_LOCK); \
	scratch="$$(mktemp -d '$(abspath .build)/test-host.XXXXXXXX')"; \
	trap 'rm -rf "$$scratch"' EXIT; \
	if [ -z "$${TEST_RUNNER_HOME+x}$${TEST_RUNNER_CFFIXED_USER_HOME+x}" ]; then \
		export TEST_RUNNER_HOME="$$scratch" TEST_RUNNER_CFFIXED_USER_HOME="$$scratch"; \
	else \
		test -n "$${TEST_RUNNER_HOME:-}" && test "$$TEST_RUNNER_HOME" = "$${TEST_RUNNER_CFFIXED_USER_HOME:-}" \
			&& test -d "$$TEST_RUNNER_HOME" \
			&& test "$$(cd "$$TEST_RUNNER_HOME" && pwd -P)" != "$$(cd "$$HOME" && pwd -P)" \
			|| { echo '宿主测试的 HOME 和 CFFIXED_USER_HOME 必须指向同一个独立测试目录。' >&2; exit 2; }; \
	fi; \
	export TEST_RUNNER_BAILEY_SOURCE_PACKAGES="$(abspath $(SOURCE_PACKAGES))"; \
	export TEST_RUNNER_DEVELOPER_DIR="$$(xcode-select -p)"; \
	if [ -z "$${TEST_RUNNER_PATH+x}" ] && [ -z "$${TEST_RUNNER_ZDOTDIR+x}" ]; then \
		export TEST_RUNNER_PATH="$$TEST_RUNNER_DEVELOPER_DIR/usr/bin:$$PATH"; \
		printf '%s\n' 'export PATH="$$DEVELOPER_DIR/usr/bin:$$PATH"' > "$$scratch/.zprofile"; \
		export TEST_RUNNER_ZDOTDIR="$$scratch"; \
		export TEST_RUNNER_BAILEY_TEST_SHELL_PROFILE=1; \
	fi; \
	$(TEST_RUN_SETUP); \
	if [ '$(TEST_WORKERS)' -eq 1 ]; then \
		run_xctest '$(strip $(ONLY_TESTING))' '' '$(TEST_ACTION)' 1; \
	elif [ -z '$(strip $(ONLY_TESTING))' ] || [ '$(strip $(ONLY_TESTING))' = BaileyTests ]; then \
		run_xctest '' '$(PARALLEL_HOST_SELECTORS)' '$(TEST_ACTION)' 1; \
		run_xctest '$(PARALLEL_HOST_SELECTORS)' '' test-without-building '$(TEST_WORKERS)'; \
	else \
		test -z '$(filter BaileyTests,$(ONLY_TESTING))' || { echo 'Use the whole target alone or list individual tests' >&2; exit 2; }; \
		if [ '$(words $(PARALLEL_SELECTED_CLASSES))' -lt 2 ]; then \
			run_xctest '$(strip $(ONLY_TESTING))' '' '$(TEST_ACTION)' 1; \
		else \
			if [ -n '$(strip $(SERIAL_SELECTION))' ]; then run_xctest '$(strip $(SERIAL_SELECTION))' '' '$(TEST_ACTION)' 1; fi; \
			run_xctest '$(strip $(PARALLEL_SELECTION))' '' '$(if $(strip $(SERIAL_SELECTION)),test-without-building,$(TEST_ACTION))' '$(TEST_WORKERS)'; \
		fi; \
	fi; \
	if [ '$(SIGNING)' = adhoc ]; then \
		for bundle in '$(APP)' '$(APP)/Contents/PlugIns/BaileyTests.xctest'; do \
			codesign --verify --deep --strict "$$bundle"; \
			codesign -dvvv "$$bundle" 2>&1 | grep -Fx 'Signature=adhoc' >/dev/null; \
		done; \
	fi

test\:%:
	@test -n "$(strip $(subst $(comma), ,$*))" || { echo '请指定 XCTest 类名' >&2; exit 2; }
	@$(MAKE) --no-print-directory test ONLY_TESTING="$(addprefix BaileyTests/,$(subst $(comma), ,$*))"

package:
	@python3 -c 'import re,sys; v,n,identity,team=sys.argv[1:]; assert re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)",v), "版本必须为 X.Y.Z"; assert re.fullmatch(r"[1-9][0-9]*",n), "构建号无效"; assert re.fullmatch(r"[A-F0-9]{40}",identity), "签名 SHA-1 无效"; assert re.fullmatch(r"[A-Z0-9]{10}",team), "Team ID 无效"' '$(VERSION)' '$(BUILD_NUMBER)' '$(SIGNING_IDENTITY)' '$(SIGNING_TEAM)'
	@security find-identity -v -p codesigning $(if $(strip $(SIGNING_KEYCHAIN)),'$(SIGNING_KEYCHAIN)') | grep -F '$(SIGNING_IDENTITY) "Apple Development:' >/dev/null || { echo '没有有效的 Apple Development 签名身份' >&2; exit 1; }
	@test ! -e '$(ARCHIVE)' || { echo '发布包已存在，拒绝覆盖：$(ARCHIVE)' >&2; exit 1; }
	@test ! -e '$(DSYM_ARCHIVE)' || { echo '符号包已存在，拒绝覆盖：$(DSYM_ARCHIVE)' >&2; exit 1; }
	@$(MAKE) --no-print-directory 'build:release' SIGNING=release VERSION='$(VERSION)' BUILD_NUMBER='$(BUILD_NUMBER)'
	@mkdir -p .build/releases
	@set -eu; temp=$$(mktemp -d .build/releases/.verify.XXXXXX); trap 'rm -rf "$$temp"' EXIT; \
		app='$(RELEASE_APP)'; \
		ditto -c -k --sequesterRsrc --keepParent "$$app" "$$temp/package.zip"; \
		ditto -x -k "$$temp/package.zip" "$$temp/unpacked"; \
		for bundle in "$$app" "$$temp/unpacked/Bailey.app"; do \
			info="$$bundle/Contents/Info.plist"; \
			codesign --verify --deep --strict "$$bundle"; \
			codesign -d --extract-certificates="$$temp/cert-" "$$bundle"; \
			fingerprint=$$(shasum -a 1 "$$temp/cert-0" | awk '{print toupper($$1)}'); \
			test "$$fingerprint" = '$(SIGNING_IDENTITY)'; \
			openssl x509 -inform DER -in "$$temp/cert-0" -checkend 0 -noout; \
			test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$$info")" = chiimagnus.bailey; \
			test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$$info")" = Bailey; \
			test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$$info")" = bailey; \
			test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$$info")" = '$(VERSION)'; \
			test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$$info")" = '$(BUILD_NUMBER)'; \
			lipo "$$bundle/Contents/MacOS/bailey" -verify_arch arm64; \
			signature=$$(codesign -dv --verbose=4 "$$bundle" 2>&1); \
			printf '%s\n' "$$signature" | grep -Fx 'TeamIdentifier=$(SIGNING_TEAM)' >/dev/null; \
			printf '%s\n' "$$signature" | grep '^Authority=Apple Development:' >/dev/null; \
		done; \
		uuid=$$(xcrun dwarfdump --uuid "$$temp/unpacked/Bailey.app/Contents/MacOS/bailey" | awk '{print $$2}'); \
		test -n "$$uuid" && test "$$uuid" = "$$(xcrun dwarfdump --uuid '$(RELEASE_DSYM)' | awk '{print $$2}')"; \
		ditto -c -k --keepParent '$(RELEASE_DSYM)' "$$temp/symbols.zip"; \
		ditto -x -k "$$temp/symbols.zip" "$$temp/symbols"; \
		test "$$uuid" = "$$(xcrun dwarfdump --uuid "$$temp/symbols/Bailey.app.dSYM" | awk '{print $$2}')"; \
		mv "$$temp/package.zip" '$(ARCHIVE)'; \
		mv "$$temp/symbols.zip" '$(DSYM_ARCHIVE)'; \
		printf '已验证发布包：%s\n已验证符号包：%s\n' '$(ARCHIVE)' '$(DSYM_ARCHIVE)'

clean:
	$(XCODEBUILD) clean
