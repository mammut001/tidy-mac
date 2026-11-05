import SwiftUI
import Quartz
import AppKit

/// 使用系统 QLPreviewView 展示预览，不自行实现 PDF 阅读器。
///
/// 注意：预览只读，不修改文件；预览失败时由调用方给出提示。
struct QuickLookPreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .compact) ?? QLPreviewView()
        view.autostarts = true
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        let current = nsView.previewItem as? URL
        if current != url {
            nsView.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
        nsView.previewItem = nil
        nsView.close()
    }
}
