import SwiftUI
import UIKit

struct LoginView: View {
    @EnvironmentObject private var model: AppModel
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var useToken = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        VStack(spacing: 12) {
                            Image("Logo")
                                .resizable().scaledToFit().frame(width: 84, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                            Text("ipa-source").font(.title.bold())
                            Text("Deine App-Quelle, signieren und sideloaden – vom iPhone aus.")
                                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .listRowBackground(Color.clear)

                    Section {
                        TextField("https://ipa.example.de", text: $server)
                            .keyboardType(.URL).textContentType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    } header: { Text("Server") }

                    Section {
                        Picker("Anmeldung", selection: $useToken) {
                            Text("Benutzer").tag(false)
                            Text("API-Token").tag(true)
                        }
                        .pickerStyle(.segmented)
                        if useToken {
                            SecureField("API-Token", text: $token)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        } else {
                            TextField("Benutzername", text: $username)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            SecureField("Passwort", text: $password).textContentType(.password)
                        }
                    } footer: {
                        Text(useToken ? "Token mit Scope „full“ aus den Einstellungen des Web-Admins."
                                      : "Die App legt dafür ein eigenes API-Token an. Das Passwort wird nicht gespeichert.")
                    }

                    if let error {
                        Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                    }

                    Section {
                        Button {
                            Task { await login() }
                        } label: {
                            HStack {
                                Spacer()
                                if busy { ProgressView() } else { Text("Verbinden").font(.headline) }
                                Spacer()
                            }
                        }
                        .disabled(busy || server.isEmpty || (useToken ? token.isEmpty : (username.isEmpty || password.isEmpty)))
                    }
                }
                .glassRows()
            }
            .glassForm()
            .navigationTitle("Anmelden")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if server.isEmpty, let c = model.credentials { server = c.server; username = c.username ?? "" }
            }
        }
    }

    private func login() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            if useToken { try await model.signIn(server: server, token: token) }
            else { try await model.signIn(server: server, username: username, password: password) }
            password = ""
            _ = await Notifier.requestPermission()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
