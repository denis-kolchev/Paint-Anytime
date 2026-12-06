import CoreTransferable
import SwiftUI
import UIKit

/// One file for the system share sheet, opened from the drawing's Share menu.
///
/// `ShareLink` inside a `Menu` breaks on iPad: the share sheet is a popover anchored
/// to the menu row, which is gone once the menu closes, so an empty popover appears
/// that cannot be used. The menu sets a request instead, and `activityShare(_:)`
/// presents the share sheet from a view that stays on screen.
struct PhoneShareRequest: Identifiable {
    let id = UUID()
    fileprivate let makeController: () -> UIActivityViewController

    /// A file already on disk, shared as is.
    static func file(_ url: URL) -> PhoneShareRequest {
        PhoneShareRequest {
            UIActivityViewController(activityItems: [url], applicationActivities: nil)
        }
    }

    /// A file built only once the share sheet asks for it.
    static func exported<Item: Transferable & Sendable>(_ item: Item, title: String) -> PhoneShareRequest {
        PhoneShareRequest {
            let provider = NSItemProvider()
            provider.register(item)
            let configuration = UIActivityItemsConfiguration(itemProviders: [provider])
            configuration.metadataProvider = { key in
                key == .title ? title : nil
            }
            return UIActivityViewController(activityItemsConfiguration: configuration)
        }
    }
}

extension View {
    /// Presents the system share sheet for `request`, then sets it back to nil.
    /// On iPad the sheet is a popover centered over this view, with no arrow.
    func activityShare(_ request: Binding<PhoneShareRequest?>) -> some View {
        background(ActivitySharePresenter(request: request))
    }
}

private struct ActivitySharePresenter: UIViewRepresentable {
    @Binding var request: PhoneShareRequest?

    final class Coordinator {
        var presentedID: UUID?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ anchor: UIView, context: Context) {
        guard let request, context.coordinator.presentedID != request.id else { return }
        context.coordinator.presentedID = request.id
        let binding = $request
        // Not during a view update, and after the menu has started to close.
        DispatchQueue.main.async {
            present(request, from: anchor, clearing: binding)
        }
    }

    private func present(_ request: PhoneShareRequest, from anchor: UIView, clearing binding: Binding<PhoneShareRequest?>) {
        let finish = {
            if binding.wrappedValue?.id == request.id { binding.wrappedValue = nil }
        }
        var presenter = anchor.window?.rootViewController
        while let next = presenter?.presentedViewController, !next.isBeingDismissed {
            presenter = next
        }
        guard let presenter else {
            finish()
            return
        }
        let controller = request.makeController()
        controller.completionWithItemsHandler = { _, _, _, _ in finish() }
        if let popover = controller.popoverPresentationController {
            popover.sourceView = anchor
            popover.sourceRect = CGRect(x: anchor.bounds.midX, y: anchor.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        presenter.present(controller, animated: true)
    }
}
