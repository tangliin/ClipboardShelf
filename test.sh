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
panel_sources=(Sources/{SettingsLayout,PasteQueue,ClipContent,SearchTerms,ClipPreview,HistoryStore,ClipboardCapture,HistoryResultView,HistoryThumbnails,HistoryPanel,HistoryShortcut}.swift)
check WorkflowCheck "${panel_sources[@]}"
check Settings16Check "${panel_sources[@]}"
check RecencyCheck "${panel_sources[@]}"
check ThumbnailCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/HistoryStore.swift Sources/HistoryResultView.swift Sources/HistoryThumbnails.swift
check MediaCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/ClipboardCapture.swift Sources/HistoryStore.swift
check ShortcutCheck Sources/HistoryShortcut.swift
check AutoPasteCheck Sources/AutoPaste.swift
check QueueCheck Sources/ClipContent.swift Sources/PasteQueue.swift Sources/ClipboardCapture.swift
check StorageOCRCheck Sources/ClipContent.swift Sources/SearchTerms.swift Sources/HistoryStore.swift Sources/ImageTextIndex.swift
