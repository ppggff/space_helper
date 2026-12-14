#!/bin/bash
# Run from the package root. Only the two isolated probes lower their own limits.
set -eu
swift build -c release --product space-helper-privileged
bin=$(swift build -c release --show-bin-path)
work=$(mktemp -d /private/tmp/space-helper-events.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
if [[ -f "$bin/CSpaceHelper.o" ]]; then
    objects=("$bin"/{SpaceHelperEngine,SpaceHelperProtocol,SpaceHelperCore,CSpaceHelper}.o)
    module="$bin/../../Intermediates.noindex/GeneratedModuleMaps/CSpaceHelper.modulemap"
else
    objects=("$bin"/{SpaceHelperEngine,SpaceHelperProtocol,SpaceHelperCore,CSpaceHelper}.build/*.o)
    module="$bin/CSpaceHelper.build/module.modulemap"
fi
swiftc -package-name space_helper -I "$bin" -I "$bin/Modules" \
    -Xcc "-fmodule-map-file=$module" \
    Scripts/DailyQA/SharedEvents.swift "${objects[@]}" \
    -o "$work/check"
"$work/check" "$work" initial
"$work/check" "$work" restored
