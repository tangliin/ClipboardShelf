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
check CaptureCheck Sources/ClipContent.swift Sources/ClipboardCapture.swift
check PreviewCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/ClipPreview.swift
check Store12Check Sources/ClipContent.swift Sources/SearchTerms.swift Sources/HistoryStore.swift
check WorkflowCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/ClipPreview.swift Sources/HistoryStore.swift Sources/ClipboardCapture.swift Sources/HistoryResultView.swift Sources/HistoryThumbnails.swift Sources/HistoryPanel.swift Sources/HistoryShortcut.swift
check ThumbnailCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/HistoryStore.swift Sources/HistoryResultView.swift Sources/HistoryThumbnails.swift
check MediaCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/ClipboardCapture.swift Sources/HistoryStore.swift
check ShortcutCheck Sources/HistoryShortcut.swift
check AutoPasteCheck Sources/AutoPaste.swift
