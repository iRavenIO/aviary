import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The Changes tab: the Review page's own view over the Review page's own model, for this run.
struct RunChangesContent: View {
    let model: RunChangesTabModel?
    let onLater: () -> Void

    var body: some View {
        Group {
            if let review = model?.review {
                ReviewView(model: review, title: "", onLater: onLater, compact: true)
                    .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
            } else if let text = model?.unavailableText
                ?? (model == nil ? RunChangesTabText.notAvailable : nil)
            {
                Text(verbatim: text)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Loading the changes of this run...")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await model?.show() }
    }
}
