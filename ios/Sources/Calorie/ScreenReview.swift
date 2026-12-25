import Foundation
import PersonalSyncKit
import SwiftUI
import UIKit

struct ScreenRequest: Decodable, Equatable, Sendable {
    let requestId: String
    let expiresAt: Int64
    var expiry: Date { Date(timeIntervalSince1970: Double(expiresAt) / 1000) }
    var valid: Bool {
        requestId.utf8.count == 64 && requestId.allSatisfy { $0.isASCII && $0.isHexDigit } &&
            expiry.timeIntervalSinceNow > 0 && expiry.timeIntervalSinceNow <= 150
    }

    #if DEBUG
    static func demo(_ arguments: [String]) -> ScreenRequest? {
        guard arguments.contains("--screen-review-demo") else { return nil }
        return ScreenRequest(requestId: String(repeating: "9f2c3e", count: 10) + "abcd",
                             expiresAt: Int64(Date().addingTimeInterval(120).timeIntervalSince1970 * 1000))
    }
    #endif

    static func decodeStatus(_ data: Data) throws -> (HostedJournalAuthority, ScreenRequest?) {
        struct Envelope: Decodable { let screenRequest: ScreenRequest? }
        let authority = try JSONDecoder().decode(HostedJournalAuthority.self, from: data)
        let pending = try? JSONDecoder().decode(Envelope.self, from: data).screenRequest
        guard authority.isValid else { throw HostedJournalError.invalidResponse }
        return (authority, authority.state == .active && authority.nativeAllowed && authority.mcpAllowed &&
            pending?.valid == true ? pending : nil)
    }

    func answer(_ jpeg: Data?) throws -> Data {
        guard valid, (jpeg?.count ?? 0) <= 240_000 else { throw HostedJournalError.invalidPayload }
        return try JSONSerialization.data(withJSONObject: [
            "requestId": requestId, "confirm": true, "jpeg": jpeg.map { $0.base64EncodedString() as Any } ?? NSNull()
        ])
    }

    @MainActor static func capture(_ window: UIWindow) -> Data? {
        guard let scene = window.windowScene, scene.activationState == .foregroundActive,
              window.isKeyWindow, !window.isHidden, window.windowLevel == .normal,
              !window.bounds.isEmpty, window.rootViewController != nil else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(2, 1920 / max(window.bounds.width, window.bounds.height))
        format.opaque = true
        var rendered = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            rendered = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard rendered else { return nil }
        window.endEditing(true)
        for scale: CGFloat in [1, 0.70, 0.48] {
            let size = CGSize(width: image.size.width * format.scale * scale, height: image.size.height * format.scale * scale)
            guard let candidate = scale == 1 ? image : image.preparingThumbnail(of: size) else { continue }
            for quality: CGFloat in [0.88, 0.68, 0.48] {
                if let data = candidate.jpegData(compressionQuality: quality), data.count <= 240_000 { return data }
            }
        }
        return nil
    }
}

// Keep approval UI out of the captured app window, including when a sheet is open.
struct ScreenReviewHost: UIViewRepresentable {
    let request: ScreenRequest
    let model: AppModel
    @Environment(\.colorScheme) private var scheme

    final class Anchor: UIView {
        var panel: Panel?
        var attach: ((UIWindow) -> Panel?)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            panel?.isHidden = true
            panel = window.flatMap { attach?($0) }
        }
    }

    final class Panel: UIWindow {
        var reviewing = false
        var bottom = false
        override var canBecomeKey: Bool { false }
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            let start = bottom ? bounds.height - safeAreaInsets.bottom - 64 : safeAreaInsets.top
            return reviewing || (point.y >= start && point.y <= start + 64)
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.attach = { source in
            guard let scene = source.windowScene else { return nil }
            let panel = Panel(windowScene: scene)
            let content = ScreenReview(request: request, model: model, capture: { [weak source] in
                guard let source else { return nil }
                return ScreenRequest.capture(source)
            }, review: { [weak panel] in panel?.reviewing = $0 }, dock: { [weak panel] in panel?.bottom = $0 }, close: { [weak panel] in panel?.isHidden = true })
            let controller = UIHostingController(rootView: content)
            controller.view.backgroundColor = .clear
            panel.overrideUserInterfaceStyle = (model.preferredColorScheme ?? scheme) == .dark ? .dark : .light
            panel.windowLevel = .normal + 1
            panel.rootViewController = controller
            panel.isHidden = false
            return panel
        }
        return anchor
    }

    func updateUIView(_ view: Anchor, context: Context) {
        view.panel?.overrideUserInterfaceStyle = (model.preferredColorScheme ?? scheme) == .dark ? .dark : .light
    }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.panel?.isHidden = true
        view.panel = nil
        view.attach = nil
    }
}

private struct ScreenReview: View {
    let request: ScreenRequest
    let model: AppModel
    let capture: () -> Data?
    let review: (Bool) -> Void
    let dock: (Bool) -> Void
    let close: () -> Void
    @State private var bottom = false
    @State private var preview: Data?
    @State private var busy = false
    @State private var failed = false

    private func respond(_ data: Data?) {
        guard !busy, !model.answeringScreen else { return }
        busy = true
        if data == nil { close() }
        Task {
            do { try await model.answerScreen(request, jpeg: data); close() }
            catch {
                if data == nil { dismissLocally() }
                else { failed = true; busy = false }
            }
        }
    }

    private func dismissLocally() {
        model.dismissScreen(request)
        close()
    }

    var body: some View {
        VStack(spacing: 12) {
            if let preview, let image = UIImage(data: preview) {
                Text("Share this screen?").font(.title2.bold())
                Text("Request " + request.requestId.prefix(6) + " · The connected AI will see everything in this image, including any private details.")
                    .font(.subheadline).multilineTextAlignment(.center)
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 14)).frame(maxHeight: .infinity)
                if failed { Text("Couldn’t confirm delivery. Check the request in chat.").font(.footnote) }
                Button(busy || model.answeringScreen ? "Sharing…" : "Share once") { respond(preview) }
                    .buttonStyle(.borderedProminent).tint(CaloriePalette.moss)
                    .foregroundStyle(CaloriePalette.onMoss).controlSize(.large)
                HStack(spacing: 36) {
                    if request.valid {
                        Button("Retake") { self.preview = nil; failed = false; review(false) }
                    }
                    Button(failed ? "Close" : "Decline") {
                        if failed { dismissLocally() } else { respond(nil) }
                    }
                }.frame(minHeight: 44)
            } else {
                if bottom { Spacer() }
                HStack(spacing: 8) {
                    Button {
                        bottom.toggle()
                        dock(bottom)
                    } label: {
                        Image(systemName: bottom ? "arrow.up.to.line" : "arrow.down.to.line")
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("Move screen request")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.answeringScreen ? "Sharing…" : failed ? "Preview unavailable" : "AI screen request").font(.subheadline.bold())
                        Text(request.requestId.prefix(6)).font(.caption.monospaced())
                            .foregroundStyle(CaloriePalette.mossStrong)
                    }
                    Spacer(minLength: 0)
                    Button("Preview") {
                        guard request.valid, let data = capture() else { failed = true; return }
                        failed = false
                        review(true)
                        preview = data
                    }.font(.subheadline.bold()).buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule).foregroundStyle(CaloriePalette.onMoss)
                    Button { respond(nil) } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("Decline")
                }
                .padding(.horizontal, 6).frame(height: 64)
                .background(CaloriePalette.surface.ignoresSafeArea(edges: bottom ? .bottom : .top))
                .overlay(alignment: .bottom) { Divider() }
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
                if !bottom { Spacer() }
            }
        }
        .padding(.horizontal, preview == nil ? 0 : 14).padding(.top, preview == nil ? 0 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { if preview != nil { CaloriePalette.paper.ignoresSafeArea() } }
        .foregroundStyle(CaloriePalette.leaf).tint(CaloriePalette.mossStrong)
        .disabled(busy || model.answeringScreen)
        .ignoresSafeArea(.keyboard)
        .task {
            try? await Task.sleep(for: .seconds(max(0, request.expiry.timeIntervalSinceNow)))
            if !Task.isCancelled && !busy { dismissLocally() }
        }
    }
}
