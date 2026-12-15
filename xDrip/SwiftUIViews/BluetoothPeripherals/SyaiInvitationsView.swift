import Foundation
import SwiftUI

enum SyaiSharing {
    enum Kind: Int { case link = 0, doctor = 1 }
    enum Scope: String, CaseIterable {
        case glucoseData, tir, graph, summary, logbook, glucoseReport

        var title: LocalizedStringKey {
            switch self {
            case .glucoseData: return "Glucose readings"
            case .tir: return "Time in range"
            case .graph: return "Graph"
            case .summary: return "Summary"
            case .logbook: return "Logbook"
            case .glucoseReport: return "Glucose report"
            }
        }
    }

    enum Failure: Error {
        case account, response, server(String)

        var message: LocalizedStringKey {
            switch self {
            case .account: return "Account changed. Reopen sharing invitations."
            case .response: return "Unexpected reply from Syai. Refresh the list before trying again."
            case .server("User_NotExist"): return "Syai could not find this account."
            case .server("LINK_INVITE_ALREADY_EXIST"): return "This invitation already exists."
            case .server("LINK_INVITE_ALREADY_MAX"): return "Invitation limit reached."
            default: return "Could not confirm the result. Check your Syai sign-in and refresh the list before trying again."
            }
        }
    }

    enum Contact {
        case email(String)
        case phone(String, String)

        var fields: [String: String] {
            switch self {
            case .email(let email): return ["toMail": email]
            case .phone(let prefix, let number): return ["toPhonePrefix": prefix, "toPhone": number]
            }
        }

        var label: String {
            switch self {
            case .email(let email): return email
            case .phone(let prefix, let number): return prefix + " " + number
            }
        }
    }

    struct Doctor {
        let identity: String
        let practiceId: Int?

        init(_ value: Any) throws {
            guard let data = value as? [String: Any] else { throw Failure.response }
            let details = ["fullName", "email", "phonePrefix", "phone"].compactMap { data[$0] as? String }
            identity = details.filter { !$0.isEmpty }.joined(separator: " ")
            guard !identity.isEmpty else { throw Failure.response }
            practiceId = data["practiceId"] as? Int
            if let id = data["practiceId"], !(id is NSNull), practiceId == nil { throw Failure.response }
        }
    }

    struct Entry {
        let name: String
        let details: String
        let inviteId: Int?
        let state: String

        var manageableId: Int? {
            guard state == "CONFIRM" || state == "NOT_CONFIRM",
                  let inviteId, inviteId > 0 else { return nil }
            return inviteId
        }

        static func permissions(_ value: Any) throws -> Set<Scope> {
            guard let data = value as? [String: Any],
                  let dto = data["dataSharingDTO"] as? [String: Bool],
                  Scope.allCases.allSatisfy({ dto[$0.rawValue] != nil }) else { throw Failure.response }
            return Set(Scope.allCases.filter { dto[$0.rawValue] == true })
        }

        static func status(_ code: String) -> String {
            switch code {
            case "CONFIRM": return NSLocalizedString("SyaiInvitationConfirmed", value: "Confirmed", comment: "Syai invitation status")
            case "NOT_CONFIRM": return NSLocalizedString("SyaiInvitationPending", value: "Awaiting confirmation", comment: "Syai invitation status")
            case "REJECT": return NSLocalizedString("SyaiInvitationRejected", value: "Declined", comment: "Syai invitation status")
            case "EXPIRED": return NSLocalizedString("SyaiInvitationExpired", value: "Expired", comment: "Syai invitation status")
            default: return code
            }
        }

        static func list(_ value: Any) throws -> [Entry] {
            guard let rows = value as? [[String: Any]] else { throw Failure.response }
            return try rows.map { row in
                func text(_ key: String) -> String { row[key] as? String ?? "" }
                let phone = [text("toPhonePrefix"), text("toPhone")].filter { !$0.isEmpty }.joined(separator: " ")
                var labels = [text("remark"), text("doctorName"), text("userName"), text("email"), phone, text("account")]
                    .filter { !$0.isEmpty && $0 != "--" }
                guard let name = labels.first else { throw Failure.response }
                labels = labels.filter { $0 != name }
                labels.append(status(text("state")))
                return Entry(name: name, details: labels.filter { !$0.isEmpty }.joined(separator: " · "),
                             inviteId: row["inviteId"] as? Int, state: text("state"))
            }
        }
    }

    enum Request {
        case detail(Int)
        case disconnect(Int)
        case update(Int, Set<Scope>)
        case list(Kind)
        case verify(Contact)
        case invite(Contact, String, Kind, Set<Scope>, Doctor?)

        private static func dto(_ scopes: Set<Scope>) -> [String: Bool] {
            Dictionary(uniqueKeysWithValues: Scope.allCases.map { ($0.rawValue, scopes.contains($0)) })
        }

        var call: (method: String, path: String, fields: [String: Any]) {
            switch self {
            case .detail(let id):
                return ("GET", "link/query/tagInviteInfo", ["inviteId": id])
            case .disconnect(let id):
                return ("POST", "link/delete/linkConnect", ["inviteId": id])
            case .update(let id, let scopes):
                return ("PUT", "link/update/home/dataAuth", ["inviteId": id, "dataSharingDTO": Self.dto(scopes)])
            case .list(let kind):
                return ("GET", "link/query/tagInvite/v2", ["inviteType": kind.rawValue])
            case .verify(let contact):
                return ("GET", "link/verifyBeforeInviteDoctor", contact.fields)
            case let .invite(contact, remark, kind, scopes, doctor):
                var body: [String: Any] = contact.fields
                body["inviteType"] = kind.rawValue
                body["verifyingExistence"] = true
                if !remark.isEmpty { body["toRemark"] = remark }
                if kind == .doctor {
                    body["practiceId"] = doctor?.practiceId
                    body["dataSharingDTO"] = [String: Bool]()
                } else {
                    body["dataSharingDTO"] = Self.dto(scopes)
                }
                return ("POST", "link/invite", body)
            }
        }
    }
}

struct SyaiInvitationsView: View {
    let account: String
    @Environment(\.dismiss) private var dismiss
    @State private var kind = SyaiSharing.Kind.link
    @State private var entries: [SyaiSharing.Entry]?
    @State private var phone = false
    @State private var prefix = ""
    @State private var address = ""
    @State private var remark = ""
    @State private var scopes: Set<SyaiSharing.Scope> = [.glucoseData]
    @State private var busy = false
    @State private var notice: LocalizedStringKey?
    @State private var pending: Pending?
    @State private var success: LocalizedStringKey?
    @State private var editingId: Int?
    @State private var original: Set<SyaiSharing.Scope> = []
    @State private var edited: Set<SyaiSharing.Scope> = []

    private struct Pending: Identifiable {
        let id = UUID()
        let request: SyaiSharing.Request
        let recipient: String
        var isPending = false
    }

    private var contact: SyaiSharing.Contact? {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if phone {
            guard !value.isEmpty, value.allSatisfy(\.isNumber),
                  code.range(of: #"^\+?[0-9]{1,4}$"#, options: .regularExpression) != nil else { return nil }
            return .phone(code, value)
        }
        guard value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil else { return nil }
        return .email(value)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Service", selection: $kind) {
                    Text("Syai Link").tag(SyaiSharing.Kind.link)
                    Text("Syai Doctor").tag(SyaiSharing.Kind.doctor)
                }.pickerStyle(.segmented)
                if busy { ProgressView() }
                if let success { Label(success, systemImage: "checkmark.circle") }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                Section("Existing invitations") {
                    if let entries {
                        if entries.isEmpty { Text("No invitations").foregroundStyle(.secondary) }
                        ForEach(entries.indices, id: \.self) { index in
                            invitationRow(entries[index])
                        }
                    }
                    Button("Refresh") { success = nil; reload() }
                }
                Section("New invitation") {
                    Picker("Contact", selection: $phone) {
                        Text("Email").tag(false)
                        Text("Phone").tag(true)
                    }
                    if phone { TextField("Country code", text: $prefix).keyboardType(.phonePad) }
                    TextField(phone ? "Phone number" : "Email address", text: $address)
                        .keyboardType(phone ? .numberPad : .emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Remark (optional)", text: $remark)
                }
                if kind == .link {
                    Section("Share with this person") {
                        ForEach(SyaiSharing.Scope.allCases, id: \.self) { scope in
                            Toggle(scope.title, isOn: Binding(get: { scopes.contains(scope) }, set: { enabled in
                                if enabled { scopes.insert(scope) } else { scopes.remove(scope) }
                            }))
                        }
                    }
                }
                Button(kind == .doctor ? "Verify doctor" : "Review invitation") { review() }
                    .disabled(contact == nil || (kind == .link && scopes.isEmpty))
            }
            .disabled(busy)
            .navigationTitle("Sharing invitations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(busy) }
            .interactiveDismissDisabled(busy)
            .onAppear { if entries == nil && !busy { reload() } }
            .onChange(of: kind) { _ in
                address = ""
                remark = ""
                success = nil
                reload()
            }
            .onChange(of: phone) { _ in address = "" }
            .alert(item: $pending) { item in
                confirmation(item)
            }
        }
    }

    private func confirmation(_ item: Pending) -> Alert {
        let title: LocalizedStringKey
        let action: Alert.Button
        switch item.request {
        case .disconnect:
            title = item.isPending ? "Cancel invitation?" : "Stop sharing glucose data?"
            action = .destructive(Text(item.isPending ? "Cancel invitation" : "Stop sharing")) {
                apply(item.request, message: item.isPending ? "Invitation cancelled" : "Sharing stopped")
            }
        case .update:
            title = "Save sharing changes?"
            action = .default(Text("Save changes")) { apply(item.request, message: "Sharing updated") }
        default:
            title = "Share glucose data?"
            action = .default(Text("Send invitation")) { send(item.request) }
        }
        return Alert(title: Text(title), message: Text(item.recipient), primaryButton: action, secondaryButton: .cancel())
    }

    @ViewBuilder
    private func invitationRow(_ entry: SyaiSharing.Entry) -> some View {
        let label = VStack(alignment: .leading) {
            Text(entry.name)
            Text(entry.details).font(.caption).foregroundStyle(.secondary)
        }.privacySensitive()
        if let id = entry.manageableId {
            let waiting = entry.state == "NOT_CONFIRM"
            let recipient = entry.name + "\n" + entry.details
            DisclosureGroup {
                if kind == .link {
                    if editingId == id {
                        ForEach(SyaiSharing.Scope.allCases, id: \.self) { scope in
                            Toggle(scope.title, isOn: Binding(get: { edited.contains(scope) }, set: { enabled in
                                if enabled { edited.insert(scope) } else { edited.remove(scope) }
                            }))
                        }
                        Button("Save changes") {
                            pending = Pending(request: .update(id, edited), recipient: recipient)
                        }.disabled(edited == original || edited.isEmpty)
                        Button("Discard changes") { editingId = nil }
                    } else {
                        Button("Edit sharing") {
                            success = nil
                            run(.detail(id), parse: SyaiSharing.Entry.permissions) { permissions in
                                original = permissions
                                edited = permissions
                                editingId = id
                            }
                        }.disabled(editingId != nil)
                    }
                }
                Button(waiting ? "Cancel invitation" : "Stop sharing", role: .destructive) {
                    pending = Pending(request: .disconnect(id), recipient: recipient, isPending: waiting)
                }
            } label: { label }
            .buttonStyle(.borderless)
        } else {
            label
        }
    }

    private func apply(_ request: SyaiSharing.Request, message: LocalizedStringKey) {
        success = nil
        run(request, parse: { _ in () }) { _ in
            success = message
            reload()
        }
    }

    private func run<T>(_ request: SyaiSharing.Request, parse: @escaping (Any) throws -> T,
                        completion: @escaping (T) -> Void) {
        busy = true
        notice = nil
        let owner = account
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try parse(OttaiSyaiClient.invitationRequest(request, account: owner)) }
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success(let value): completion(value)
                case .failure(let error): notice = (error as? SyaiSharing.Failure ?? .response).message
                }
            }
        }
    }

    private func reload() {
        editingId = nil
        entries = nil
        run(.list(kind), parse: SyaiSharing.Entry.list) { entries = $0 }
    }

    private func review() {
        guard let contact else { return }
        success = nil
        let note = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .doctor {
            run(.verify(contact), parse: SyaiSharing.Doctor.init) { doctor in
                pending = Pending(request: .invite(contact, note, .doctor, [], doctor),
                                  recipient: "Syai Doctor\n" + contact.label + "\n" + doctor.identity)
            }
        } else {
            pending = Pending(request: .invite(contact, note, .link, scopes, nil),
                              recipient: "Syai Link\n" + contact.label)
        }
    }

    private func send(_ request: SyaiSharing.Request) {
        run(request, parse: { _ in () }) { _ in
            success = "Invitation sent"
            address = ""
            remark = ""
            scopes = [.glucoseData]
            reload()
        }
    }
}
