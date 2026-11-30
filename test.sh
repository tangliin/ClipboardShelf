#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
stage=$(mktemp -d "${TMPDIR:-/tmp}/ClipboardShelfTests.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
check() {
    local name="$1"
    shift
    xcrun swiftc -swift-version 5 "$@" "Tests/$name.swift" -o "$stage/$name"
    "$stage/$name"
}
check CaptureCheck Sources/ClipboardCapture.swift
check PreviewCheck Sources/SearchTerms.swift Sources/ClipPreview.swift
check Store12Check Sources/SearchTerms.swift Sources/HistoryStore.swift
check WorkflowCheck Sources/SearchTerms.swift Sources/ClipPreview.swift Sources/HistoryStore.swift Sources/ClipboardCapture.swift Sources/HistoryResultView.swift Sources/HistoryPanel.swift Sources/HistoryShortcut.swift
check ShortcutCheck Sources/HistoryShortcut.swift
check AutoPasteCheck Sources/AutoPaste.swift
