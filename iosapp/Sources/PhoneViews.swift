import MessageUI
import SwiftUI

/// A change on the phone that waits for a tap.
struct PhoneAskCard: View {
    let ask: PhoneAsk
    let answer: (Bool) -> Void
    @State private var height: CGFloat = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(ask.title, systemImage: "hand.raised.fill").font(.headline).foregroundStyle(.orange)
            ScrollView {
                lines.background(GeometryReader { g in
                    Color.clear.onAppear { height = g.size.height }.onChange(of: g.size.height) { height = $1 }
                })
            }
            .scrollIndicatorsFlash(onAppear: true).scrollBounceBehavior(.basedOnSize).frame(height: min(height, 260))
            if height > 260 { Text("Scroll to read all of it.").font(.caption).foregroundStyle(.orange) }
            HStack(spacing: 12) {
                Button { answer(false) } label: { Text("Refuse").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                Button(role: ask.deletes ? .destructive : nil) { answer(true) } label: { Text("Approve").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(ask.deletes ? .red : .accent)
            }
            .controlSize(.large)
        }
        .padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity).background(.bar)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(ask.lines.enumerated()), id: \.offset) { i, line in
                Text(line).font(i == 0 ? .body.weight(.semibold) : .subheadline)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Apple's own screen for an email or a text: only the user can send from it.
struct DraftSheet: UIViewControllerRepresentable {
    let draft: Draft
    let done: (String) -> Void

    static func canOpen(_ draft: Draft) -> Bool {
        draft.isEmail ? MFMailComposeViewController.canSendMail() : MFMessageComposeViewController.canSendText()
    }

    /// For another mail app, when Apple's Mail has no account.
    static func link(_ draft: Draft) -> URL? {
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = draft.to.joined(separator: ",")
        c.queryItems = [URLQueryItem(name: "subject", value: draft.subject), URLQueryItem(name: "body", value: draft.body)]
        return c.url
    }

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIViewController {
        if draft.isEmail {
            let c = MFMailComposeViewController()
            c.mailComposeDelegate = context.coordinator
            c.setToRecipients(draft.to)
            c.setSubject(draft.subject)
            c.setMessageBody(draft.body, isHTML: false)
            return c
        }
        let c = MFMessageComposeViewController()
        c.messageComposeDelegate = context.coordinator
        c.recipients = draft.to
        c.body = draft.body
        return c
    }

    func updateUIViewController(_: UIViewController, context: Context) {}

    final class Coordinator: NSObject, @preconcurrency MFMailComposeViewControllerDelegate, @preconcurrency MFMessageComposeViewControllerDelegate {
        let done: (String) -> Void
        init(done: @escaping (String) -> Void) { self.done = done }

        @MainActor func mailComposeController(_: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            switch result {
            case .sent: done("The user sent it.")
            case .saved: done("The user saved it as a draft and did not send it.")
            case .failed: done("Error: \(error?.localizedDescription ?? "it could not be sent").")
            default: done("The user closed it without sending.")
            }
        }

        @MainActor func messageComposeViewController(_: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            switch result {
            case .sent: done("The user sent it.")
            case .failed: done("Error: it could not be sent.")
            default: done("The user closed it without sending.")
            }
        }
    }
}

/// The switches in Settings.
struct PhoneSection: View {
    @State private var on = Set(PhoneSkill.on)
    @State private var problem: String?

    var body: some View {
        Section {
            ForEach(PhoneSkill.offered) { skill in
                Toggle(isOn: Binding(get: { on.contains(skill) }, set: { turn(skill, $0) })) { Label(skill.title, systemImage: skill.icon) }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote) }
        } header: { Text("This \(Device.name)") } footer: {
            Text("What the models in Chat may use. They read your events and reminders without asking and set timers and alarms; you approve every other change, and only you can send. What they read goes to your model server. With web search on, a model could put some of it in a search.")
        }
    }

    private func turn(_ skill: PhoneSkill, _ now: Bool) {
        problem = nil
        if now { on.insert(skill) } else { on.remove(skill) }
        skill.isOn = now
        guard now else { return }
        Task {
            let tools = PhoneTools(approve: { _ in false }, open: { _ in "" })
            guard let wrong = await tools.permission(skill) else { return }
            problem = wrong
            on.remove(skill)
            skill.isOn = false
        }
    }
}
