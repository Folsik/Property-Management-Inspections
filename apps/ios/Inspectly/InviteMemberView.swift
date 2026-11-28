import SwiftUI

struct InviteMemberView: View {
    let organization: Organization
    let api: APIClient
    @State private var email = ""
    @State private var role = "inspector"
    @State private var sending = false
    @State private var message: String?
    var body: some View {
        Form {
            TextField("Email", text: $email)
                .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
            Picker("Role", selection: $role) {
                Text("Inspector").tag("inspector")
                if organization.role == "owner" { Text("Manager").tag("manager") }
            }
            Button("Send invitation") {
                sending = true
                Task {
                    defer { sending = false }
                    do {
                        try await api.invite(in: organization.id, email: email.trimmingCharacters(in: .whitespacesAndNewlines), role: role)
                        message = "Invitation created. Delivery depends on server email configuration."
                        email = ""
                    } catch { message = error.localizedDescription }
                }
            }.disabled(sending || !email.contains("@"))
            if let message { Text(message) }
        }.navigationTitle("Invite team member")
    }
}
