#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    echo "Usage: $0 targeted <suite-name|build>... | module <storage|mcp|safari|capture> | full" >&2
    exit 2
}

case "${1:-}" in
    targeted)
        shift
        [ "$#" -gt 0 ] || usage
        suites=("$@")
        ;;
    module)
        [ "$#" -eq 2 ] || usage
        case "$2" in
            storage) suites=(SQLiteMigrationFixtureTest UnifiedPostingMigrationTest UnifiedPostingMergeTest UnifiedPostingRepositoryTest ScoreMigrationV5Test ApplicationSchemaV2FixtureTest CareerContextFixtureTest mcp) ;;
            mcp) suites=(ApplicationSchemaV2FixtureTest InboxReadServiceFixtureTest InboxApplicationHistoryMatchTest MCPLoggingFixtureTest CareerContextFixtureTest mcp) ;;
            safari) suites=(NativeJobInboxIPCCompatibilityTest extraction-test.js inspection-test.js page-state-test.js popup-initialization-test.js popup-messaging-test.js mcp) ;;
            capture) suites=(MirroringImageStitchingFixtureTest MCPLoggingFixtureTest) ;;
            *) usage ;;
        esac
        ;;
    full)
        [ "$#" -eq 1 ] || usage
        suites=(build)
        for test in Tests/*.swift; do
            suites+=("$(basename "$test" .swift)")
        done
        for test in JobPipelineSafariExtension/Tests/*-test.js; do
            suites+=("$(basename "$test")")
        done
        suites+=(mcp)
        ;;
    *) usage ;;
esac

fixture="$PWD/Tests/Fixtures/ApplicationSchemaV2Project"
needs_build=false
for suite in "${suites[@]}"; do
    case "$suite" in
        build) needs_build=true ;;
        mcp) ;;
        */*|.*) usage ;;
        *-test.js)
            [ -f "JobPipelineSafariExtension/Tests/$suite" ] || usage
            ;;
        *)
            [ -f "Tests/$suite.swift" ] || usage
            needs_build=true
            ;;
    esac
    case "$suite" in
        ApplicationSchemaV2FixtureTest|CareerContextFixtureTest|SQLiteMigrationFixtureTest|UnifiedPostingRepositoryTest)
            for file in applications events; do
                if [ ! -f "$fixture/data/$file.jsonl" ]; then
                    echo "Missing synthetic fixture: $fixture/data/$file.jsonl" >&2
                    exit 2
                fi
            done
            ;;
    esac
done

scratch=$(mktemp -d /tmp/JobPipeline-regression.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
if "$needs_build"; then
    derived=${JOBPIPELINE_DERIVED_DATA_PATH:-/tmp/JobPipeline-PublicPreview-DerivedData}
    xcodebuild -project JobPipeline.xcodeproj -scheme JobPipeline -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO build
    products="$derived/Build/Products/Debug"
    arch=$(uname -m)
    sdk=$(xcrun --sdk macosx --show-sdk-path)
    version=$(xcrun --sdk macosx --show-sdk-version)
    objects_file="$derived/Build/Intermediates.noindex/JobPipeline.build/Debug/JobPipeline.build/Objects-normal/$arch/JobPipeline.LinkFileList"
    grdb_module="$derived/SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"
    # Link the existing build's service/model objects. Never run the App entry point.
    objects=()
    while IFS= read -r object; do
        case "${object##*/}" in
            MyApp.o|*View.o|SafariJobLink.o) ;;
            *) objects+=("$object") ;;
        esac
    done < "$objects_file"
fi

for suite in "${suites[@]}"; do
    case "$suite" in
        build) ;;
        mcp) (cd Integrations/JobPipelineMCP && npm test) ;;
        *-test.js) node "JobPipelineSafariExtension/Tests/$suite" ;;
        *)
            {
                printf '@testable import JobPipeline\n'
                cat "Tests/$suite.swift"
            } > "$scratch/$suite.swift"
            xcrun swiftc -parse-as-library -default-isolation MainActor \
                -target "$arch-apple-macos$version" -sdk "$sdk" \
                -module-cache-path "$derived/ModuleCache.noindex" \
                -I "$products" -Xcc "-fmodule-map-file=$grdb_module" \
                "$scratch/$suite.swift" "${objects[@]}" -lsqlite3 -o "$scratch/$suite"
            case "$suite" in
                ApplicationSchemaV2FixtureTest|SQLiteMigrationFixtureTest|UnifiedPostingRepositoryTest)
                    "$scratch/$suite" "$fixture" ;;
                *) "$scratch/$suite" ;;
            esac
            ;;
    esac
done
